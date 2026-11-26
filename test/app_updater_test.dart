import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bloxawys/app_controller.dart';
import 'package:bloxawys/services/app_updater.dart';
import 'package:bloxawys/services/logger.dart';
import 'package:bloxawys/services/roblox_api.dart';
import 'package:bloxawys/ui/settings_page.dart';
import 'package:bloxawys/ui/theme.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _assetUrl =
    'https://github.com/Axawys/BloxAwys/releases/download/v2.10.0/bloxawys-setup.exe';
const _cdnUrl = 'https://release-assets.githubusercontent.com/installer';
final _installerBytes = utf8.encode('synthetic installer content');
final _digest = 'sha256:${sha256.convert(_installerBytes)}';

http.Response _release({
  String? hash,
  String assetUrl = _assetUrl,
  int? size,
}) => http.Response(
  jsonEncode({
    'tag_name': 'v2.10.0',
    'assets': [
      {
        'name': 'bloxawys-setup.exe',
        'size': size ?? _installerBytes.length,
        'digest': hash ?? _digest,
        'browser_download_url': assetUrl,
      },
    ],
  }),
  200,
);

void main() {
  testWidgets(
    'settings replaces the check button with install and colors the versions',
    (tester) async {
      const channel = MethodChannel('bloxawys/diagnostics');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        channel,
        (_) async => {'appVersion': '2.9.0+1'},
      );
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final response = Completer<http.Response>();
      final updater = AppUpdater(
        newClient: () => MockClient((_) => response.future),
        launchInstaller: (_) async =>
            fail('Checking must not launch the installer'),
      );
      final log = AppLogger(
        directory: () async =>
            throw const FileSystemException('Not used by this test'),
      );
      final controller = AppController(
        logger: log,
        api: RobloxApi(
          MockClient((_) async => fail('Unexpected Roblox request')),
          log,
        ),
      );
      addTearDown(controller.dispose);
      final theme = buildTheme(Brightness.light);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: SettingsPage(controller: controller, updater: updater),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Проверить обновления'));
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      response.complete(_release(size: 11500000));
      await tester.pumpAndSettle();
      expect(find.text('Проверить обновления'), findsNothing);
      expect(find.text('Установить обновление (11,5 МБ)'), findsOneWidget);
      expect(
        tester.widget<Text>(find.text('2.9.0+1')).style!.color,
        theme.colorScheme.error,
      );
      expect(
        tester.widget<Text>(find.text('2.10.0')).style!.color,
        theme.extension<AppColors>()!.success,
      );
    },
    skip: !Platform.isWindows,
  );

  test(
    'check compares version numbers and only fetches release metadata',
    () async {
      final updater = AppUpdater(
        newClient: () => MockClient((request) async {
          expect(request.url.host, 'api.github.com');
          expect(request.url.path, '/repos/Axawys/BloxAwys/releases/latest');
          return _release();
        }),
        launchInstaller: (_) async =>
            fail('Check must never launch an installer'),
      );

      final update = await updater.check('2.9.0+50');
      expect(update?.version, '2.10.0');
      expect(update?.size, _installerBytes.length);
      expect(await updater.check('2.10.0+1'), isNull);
      expect(await updater.check('2.11.0'), isNull);
    },
  );

  test('check rejects an unexpected installer URL or missing digest', () async {
    for (final response in [
      _release(hash: ''),
      _release(
        assetUrl: 'https://github.com/other/repo/releases/download/v2.10.0/bloxawys-setup.exe',
      ),
    ]) {
      final updater = AppUpdater(
        newClient: () => MockClient((_) async => response),
      );
      await expectLater(
        updater.check('2.9.0'),
        throwsA(isA<AppUpdateException>()),
      );
    }
  });

  test('installer launches only after explicit install and successful SHA-256 verification', () async {
    final temp = await Directory.systemTemp.createTemp('bloxawys-update-test-');
    addTearDown(() => temp.delete(recursive: true));
    final requested = <String>[];
    final progress = <double>[];
    var launches = 0;
    final updater = AppUpdater(
      temporaryDirectory: temp,
      newClient: () => MockClient((request) async {
        final url = request.url;
        requested.add(url.toString());
        expect(request.followRedirects, isFalse);
        if (url.host == 'api.github.com') return _release();
        if (url.toString() == _assetUrl) {
          return http.Response('', 302, headers: {'location': _cdnUrl});
        }
        expect(url.toString(), _cdnUrl);
        return http.Response.bytes(_installerBytes, 200);
      }),
      launchInstaller: (file) async {
        launches++;
        expect(file.path, endsWith('bloxawys-setup.exe'));
        expect(await file.readAsBytes(), orderedEquals(_installerBytes));
      },
    );

    final update = (await updater.check('2.9.0'))!;
    expect(requested, hasLength(1));
    expect(launches, 0);
    await updater.install(update, onProgress: progress.add);
    expect(requested.skip(1), [_assetUrl, _cdnUrl]);
    expect(progress.last, 1.0);
    expect(launches, 1);
  });

  test('corrupt, truncated and redirected installers never launch and are cleaned up', () async {
    final temp = await Directory.systemTemp.createTemp('bloxawys-update-test-');
    addTearDown(() => temp.delete(recursive: true));
    for (final download in [
      http.Response.bytes(List.filled(_installerBytes.length, 1), 200),
      http.Response.bytes(_installerBytes.sublist(1), 200),
      http.Response(
        '',
        302,
        headers: {'location': 'https://example.invalid/file.exe'},
      ),
    ]) {
      final updater = AppUpdater(
        temporaryDirectory: temp,
        newClient: () => MockClient((request) async {
          if (request.url.host == 'api.github.com') return _release();
          expect(request.url.toString(), _assetUrl);
          return download;
        }),
        launchInstaller: (_) async =>
            fail('Bad installer must never be launched'),
      );
      final update = (await updater.check('2.9.0'))!;
      await expectLater(
        updater.install(update, onProgress: (_) {}),
        throwsA(isA<AppUpdateException>()),
      );
      expect(await temp.list().toList(), isEmpty);
    }
  });
}
