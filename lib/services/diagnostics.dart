import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'logger.dart';

class Diagnostics {
  Diagnostics(this.log);

  final AppLogger log;
  static const _channel = MethodChannel('bloxawys/diagnostics');
  static final _appVersion = RegExp(r'^\d+\.\d+\.\d+(?:\+\d+)?$');
  static final _webViewVersion = RegExp(r'^\d+\.\d+\.\d+\.\d+$');

  static Future<Map<String, String>> _nativeInfo() async {
    if (!Platform.isWindows) return {};
    try {
      return await _channel.invokeMapMethod<String, String>('environment') ??
          {};
    } on PlatformException {
      return {};
    } on MissingPluginException {
      return {};
    }
  }

  static Future<String> appVersion() async {
    final version = (await _nativeInfo())['appVersion'];
    return version != null && _appVersion.hasMatch(version)
        ? version
        : 'unknown';
  }

  static Future<String?> _webView() async {
    if (!Platform.isWindows) return null;
    try {
      final version = await WebViewEnvironment.getAvailableVersion();
      return version != null && _webViewVersion.hasMatch(version)
          ? version
          : null;
    } catch (_) {
      return null;
    }
  }

  static Future<Map<String, Object?>> _environment() async {
    final native = await _nativeInfo();
    final version = native['appVersion'];
    final architecture = native['architecture'];
    // Keep version/build numbers only. Never export arbitrary OS text.
    final windows = Platform.isWindows
        ? RegExp(r'\b\d+\.\d+(?:\.\d+)?\b')
              .firstMatch(Platform.operatingSystemVersion)
              ?.group(0)
        : null;
    final build = Platform.isWindows
        ? RegExp(
            r'\bBuild\s+(\d+)\b',
            caseSensitive: false,
          ).firstMatch(Platform.operatingSystemVersion)?.group(1)
        : null;
    return {
      'appVersion': version != null && _appVersion.hasMatch(version)
          ? version
          : 'unknown',
      'os': Platform.operatingSystem,
      'windowsVersion': windows,
      'windowsBuild': build,
      'systemArchitecture': const {'x64', 'arm64', 'x86'}.contains(architecture)
          ? architecture
          : null,
      'processAbi': Abi.current().toString(),
      'webView2Version': await _webView(),
    };
  }

  Future<void> openLogDirectory() async {
    final directory = await log.openDirectory();
    await Process.start(_systemProgram('explorer.exe'), [
      directory.path,
    ], mode: ProcessStartMode.detached);
  }

  Future<void> revealReport(File file) async {
    await Process.start(_systemProgram('explorer.exe'), [
      '/select,',
      file.path,
    ], mode: ProcessStartMode.detached);
  }

  /// Export to Downloads, or to a caller-supplied directory (used by tests).
  Future<File> export({Directory? destination}) async {
    final entries = await log.snapshot();
    final now = DateTime.now().toUtc();
    final metadata = {
      'schemaVersion': 1,
      ...await _environment(),
      'createdAt': now.toIso8601String(),
    };
    final target = destination ?? await getDownloadsDirectory();
    if (target == null) {
      throw const FileSystemException('Downloads unavailable');
    }
    await target.create(recursive: true);
    final bytes = await Isolate.run(() => _encodeReport(metadata, entries));
    final stamp = now.toIso8601String().replaceAll(RegExp(r'[^0-9]'), '');
    final archiveId = AppLogger.newOperation().substring(0, 8);
    final archive = File(
      p.join(target.path, 'BloxAwys-diagnostics-$stamp-$archiveId.zip'),
    );
    final staging = await target.createTemp('bloxawys_diagnostics_');
    try {
      final pendingArchive = await File(p.join(staging.path, 'report.zip'))
          .writeAsBytes(bytes, flush: true);
      await pendingArchive.rename(archive.path);
      log.record(LogLevel.info, LogComponent.diagnostics, LogEvent.exported);
      return archive;
    } finally {
      try {
        final pending = File(p.join(staging.path, 'report.zip'));
        if (await pending.exists()) await pending.delete();
        await staging.delete();
      } catch (error) {
        log.record(
          LogLevel.warning,
          LogComponent.diagnostics,
          LogEvent.failed,
          {'exception': DiagnosticSanitizer.exceptionKind(error)},
        );
      }
    }
  }

  static List<int> _encodeReport(
    Map<String, Object?> metadata,
    List<Map<String, Object>> entries,
  ) {
    final report = const JsonEncoder.withIndent('  ').convert({
      ...metadata,
      'recentErrors': entries.reversed
          .where(
            (entry) => entry['level'] == 'ERROR' || entry['level'] == 'WARNING',
          )
          .take(25)
          .toList(),
    });
    final archive = Archive();
    for (final entry in {
      'report.json': report,
      'bloxawys.jsonl': entries.map(jsonEncode).join('\n'),
    }.entries) {
      final bytes = utf8.encode(entry.value);
      archive.addFile(ArchiveFile(entry.key, bytes.length, bytes));
    }
    return ZipEncoder().encode(archive) ??
        (throw StateError('ZIP export failed'));
  }

  static String _systemProgram(String name) =>
      p.join(Platform.environment['SystemRoot'] ?? r'C:\Windows', name);
}
