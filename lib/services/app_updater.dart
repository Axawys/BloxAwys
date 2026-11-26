import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

class AppUpdateException implements Exception {
  const AppUpdateException(this.message);
  final String message;
}

class AppUpdate {
  const AppUpdate._(this.version, this.size, this._url, this._digest);

  final String version;
  final int size;
  final Uri _url;
  final String _digest;
}

class AppUpdater {
  AppUpdater({
    http.Client Function()? newClient,
    Future<void> Function(File)? launchInstaller,
    this._temporaryDirectory,
  }) : _newClient = newClient ?? http.Client.new,
       _launchInstaller = launchInstaller ?? _openInstaller;

  static final _releases = Uri.https(
    'api.github.com',
    '/repos/Axawys/BloxAwys/releases/latest',
  );
  static const _assetName = 'bloxawys-setup.exe';
  static const _timeout = Duration(seconds: 20);
  static const _maxDownloadSize = 512 * 1024 * 1024;
  static final _sha256 = RegExp(r'^sha256:[0-9a-f]{64}$');
  static final _version = RegExp(r'^v?(\d+)\.(\d+)\.(\d+)(?:\+(\d+))?$');
  static const _channel = MethodChannel('bloxawys/updater');

  final http.Client Function() _newClient;
  final Future<void> Function(File) _launchInstaller;
  final Directory? _temporaryDirectory;

  Future<AppUpdate?> check(String installedVersion) async {
    final installed = _versionParts(installedVersion);
    final client = _newClient();
    try {
      final request = http.Request('GET', _releases)
        ..followRedirects = false
        ..headers.addAll({
          'Accept': 'application/vnd.github+json',
          'User-Agent': 'BloxAwys',
        });
      final response = await client
          .send(request)
          .then(http.Response.fromStream)
          .timeout(_timeout);
      if (response.statusCode == 403 || response.statusCode == 429) {
        throw const AppUpdateException(
          'GitHub временно ограничил запросы. Попробуйте позже.',
        );
      }
      if (response.statusCode != 200) {
        throw const AppUpdateException(
          'Не удалось получить последний релиз с GitHub.',
        );
      }
      final release = jsonDecode(utf8.decode(response.bodyBytes));
      if (release is! Map || release['tag_name'] is! String) {
        throw const AppUpdateException(
          'GitHub вернул неизвестный формат релиза.',
        );
      }
      if (release['draft'] == true || release['prerelease'] == true) {
        return null;
      }
      final tag = release['tag_name'] as String;
      final latest = _versionParts(tag);
      var order = 0;
      for (var i = 0; i < installed.length; i++) {
        order = latest[i].compareTo(installed[i]);
        if (order != 0) break;
      }
      if (order <= 0) return null;

      final expectedUrl = Uri(
        scheme: 'https',
        host: 'github.com',
        pathSegments: [
          'Axawys',
          'BloxAwys',
          'releases',
          'download',
          tag,
          _assetName,
        ],
      );
      final assets = release['assets'];
      if (assets is List) {
        for (final asset in assets.whereType<Map>()) {
          if (asset['name'] != _assetName) continue;
          final size = asset['size'];
          final digest = asset['digest'];
          if (asset['browser_download_url'] == expectedUrl.toString() &&
              size is int &&
              size > 0 &&
              size <= _maxDownloadSize &&
              digest is String &&
              _sha256.hasMatch(digest)) {
            return AppUpdate._(
              tag.startsWith('v') ? tag.substring(1) : tag,
              size,
              expectedUrl,
              digest.substring('sha256:'.length),
            );
          }
          throw const AppUpdateException(
            'У установщика в релизе некорректные параметры или отсутствует SHA-256.',
          );
        }
      }
      throw const AppUpdateException(
        'В новом релизе отсутствует bloxawys-setup.exe.',
      );
    } on FormatException {
      throw const AppUpdateException(
        'GitHub вернул неизвестный формат релиза.',
      );
    } finally {
      client.close();
    }
  }

  Future<void> install(
    AppUpdate update, {
    required void Function(double progress) onProgress,
  }) async {
    final temp = await (_temporaryDirectory ?? Directory.systemTemp).createTemp(
      'bloxawys_update_',
    );
    final client = _newClient();
    var launched = false;
    try {
      final part = File(p.join(temp.path, '$_assetName.part'));
      final response = await _download(client, update._url);
      if (response.statusCode != 200) {
        throw const AppUpdateException(
          'Не удалось скачать установщик с GitHub.',
        );
      }
      final file = await part.open(mode: FileMode.write);
      var downloaded = 0;
      try {
        await for (final chunk in response.stream.timeout(_timeout)) {
          downloaded += chunk.length;
          if (downloaded > update.size) throw _invalidInstaller;
          await file.writeFrom(chunk);
          onProgress(downloaded / update.size);
        }
      } finally {
        await file.close();
      }
      if (downloaded != update.size ||
          (await sha256.bind(part.openRead()).first).toString() !=
              update._digest) {
        throw _invalidInstaller;
      }
      await _launchInstaller(await part.rename(p.join(temp.path, _assetName)));
      launched = true;
    } finally {
      client.close();
      if (!launched) {
        // Only files created in this invocation's temporary directory.
        try {
          for (final name in ['$_assetName.part', _assetName]) {
            final file = File(p.join(temp.path, name));
            if (await file.exists()) await file.delete();
          }
          await temp.delete();
        } on FileSystemException {
          // Preserve the original failure if cleanup is blocked.
        }
      }
    }
  }

  static const _invalidInstaller = AppUpdateException(
    'Скачанный файл не совпадает с установщиком из релиза. Запустите загрузку ещё раз.',
  );

  Future<http.StreamedResponse> _download(http.Client client, Uri url) async {
    for (var redirects = 0; redirects <= 4; redirects++) {
      final request = http.Request('GET', url)..followRedirects = false;
      final response = await client.send(request).timeout(_timeout);
      if (!const {301, 302, 303, 307, 308}.contains(response.statusCode)) {
        return response;
      }
      final location = response.headers['location'];
      final next = location == null
          ? null
          : url.resolveUri(Uri.parse(location));
      if (next == null ||
          next.scheme != 'https' ||
          next.userInfo.isNotEmpty ||
          next.port != 443 ||
          !const {
            'release-assets.githubusercontent.com',
            'objects.githubusercontent.com',
          }.contains(next.host)) {
        throw const AppUpdateException(
          'GitHub вернул неизвестный адрес установщика.',
        );
      }
      await response.stream.drain<void>().timeout(_timeout);
      url = next;
    }
    throw const AppUpdateException(
      'GitHub вернул слишком много перенаправлений.',
    );
  }

  static List<int> _versionParts(String value) {
    final match = _version.firstMatch(value);
    final parts = [
      for (var i = 1; i <= 4; i++) int.tryParse(match?.group(i) ?? '0'),
    ];
    if (match == null || parts.contains(null)) {
      throw const AppUpdateException(
        'Не удалось определить номер версии BloxAwys.',
      );
    }
    return parts.cast<int>();
  }

  static Future<void> _openInstaller(File installer) async {
    if (Platform.isWindows) {
      // Preserve the Internet zone on NTFS for normal Windows security prompts.
      try {
        await File('${installer.path}:Zone.Identifier')
            .writeAsString('[ZoneTransfer]\r\nZoneId=3\r\n');
      } on FileSystemException {
        // The configured temporary volume may not support alternate streams.
      }
    }
    await _channel.invokeMethod<void>('launchInstaller', installer.path);
  }
}
