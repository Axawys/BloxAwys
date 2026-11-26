import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:bloxawys/models/settings.dart';
import 'package:bloxawys/services/diagnostics.dart';
import 'package:bloxawys/services/logger.dart';
import 'package:bloxawys/services/roblox_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late Directory dir;
  late AppLogger log;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('bloxawys-diagnostics-test-');
    dir = Directory(p.join(temp.path, 'logs'));
    log = AppLogger(directory: () async => dir);
  });

  tearDown(() async {
    await temp.delete(recursive: true);
  });

  test('rolling files are bounded and readable by a new logger', () async {
    final small = AppLogger(
      directory: () async => dir,
      maxFileBytes: 420,
      fileCount: 3,
    );
    for (var i = 0; i < 18; i++) {
      small.record(LogLevel.info, LogComponent.robloxApi, LogEvent.request, {
        'durationMs': i,
        'operation': AppLogger.newOperation(),
      });
    }
    expect(await small.size(), lessThanOrEqualTo(1260));
    final files = await dir.list().where((item) => item is File).toList();
    expect(files, hasLength(3));
    for (final file in files.cast<File>()) {
      expect(await file.length(), lessThanOrEqualTo(420));
    }
    final nextRun = AppLogger(
      directory: () async => dir,
      maxFileBytes: 420,
      fileCount: 3,
    );
    final records = await nextRun.snapshot();
    expect(records.length, lessThan(18));
    expect(records.last['durationMs'], 17);
    expect(records.first['time'], matches(r'T\d\d:\d\d:\d\d\.\d{3}Z$'));
    await nextRun.clear();
    expect(await nextRun.size(), 0);
  });

  test(
    'logger swallows a file-system exception and resumes on the next write',
    () async {
      final blocker = File(dir.path);
      await blocker.writeAsString('placeholder');
      log.record(LogLevel.error, LogComponent.app, LogEvent.failed);
      await expectLater(log.size(), throwsA(isA<FileSystemException>()));
      expect(log.writeFailed, isTrue);
      await blocker.delete();
      log.record(LogLevel.info, LogComponent.app, LogEvent.ready);
      expect((await log.snapshot()).single['event'], 'ready');
      expect(log.writeFailed, isFalse);
    },
  );

  test('debug is opt-in and settings are backward compatible', () async {
    expect(AppSettings.fromJson({}).extendedLogging, isFalse);
    final settings = const AppSettings().copyWith(extendedLogging: true);
    final restored = AppSettings.fromJson(settings.toJson());
    log.record(LogLevel.debug, LogComponent.app, LogEvent.started);
    log.extended = restored.extendedLogging;
    log.record(LogLevel.debug, LogComponent.app, LogEvent.ready);
    expect((await log.snapshot()).single['level'], 'DEBUG');
  });

  test('logs and exported ZIP exclude secrets from responses, exceptions and unknown fields', () async {
    const secrets = [
      'private-session-cookie',
      'private-new-cookie',
      'private-CSRF-token',
      'private-ticket',
      'private-challenge',
      'private-metadata',
      'private-password',
      'private-authorization',
      'private-person@example.invalid',
      'private-windows-path',
      'private-html-page',
      'private-profile-id',
    ];
    final api = RobloxApi(
      MockClient(
        (request) async => http.Response(
          jsonEncode({
            'errors': [
              {'code': 12, 'message': ' Token Validation Failed '},
              {'code': 13, 'message': secrets.join(' ')},
            ],
          }),
          403,
          headers: {
            'content-type': 'application/json; extra=${secrets[0]}',
            'x-csrf-token': secrets[2],
            'rbx-authentication-ticket': secrets[3],
            'rblx-challenge-id': secrets[4],
            'rblx-challenge-type': secrets[4],
            'rblx-challenge-metadata': secrets[5],
            'set-cookie': '.ROBLOSECURITY=${secrets[1]}; Secure',
            'authorization': secrets[7],
          },
        ),
      ),
      log,
    );
    await expectLater(
      api.getAuthTicket(secrets.first, accountId: 817293465),
      throwsA(isA<RobloxApiException>()),
    );
    final htmlApi = RobloxApi(
      MockClient(
        (_) async => http.Response('<html>${secrets[10]}</html>', 403),
      ),
      log,
    );
    await expectLater(
      htmlApi.getAuthTicket(secrets.first),
      throwsA(isA<RobloxApiException>()),
    );
    final networkApi = RobloxApi(
      MockClient((_) async {
        throw http.ClientException(
          secrets.join(' '),
          Uri.https('example.invalid', secrets[9]),
        );
      }),
      log,
    );
    await expectLater(
      networkApi.getAuthTicket(secrets.first),
      throwsA(isA<RobloxApiException>()),
    );

    log.record(LogLevel.error, LogComponent.launcher, LogEvent.failed, {
      'exception': secrets[9],
      'password': secrets[6],
      'account': secrets[11],
      'commandLine': 'roblox-player:1+gameinfo:${secrets[3]}',
      'errorMessages': [secrets[8]],
    });
    await log.size();
    final file = File(p.join(dir.path, 'bloxawys.jsonl'));
    final content = await file.readAsString();
    for (final secret in [
      ...secrets,
      '817293465',
      '.ROBLOSECURITY=',
      'roblox-player:',
    ]) {
      expect(content, isNot(contains(secret)));
    }
    expect(content, contains('"errorCodes":[12,13]'));
    expect(content, contains('"errorMessages":["Token Validation Failed"]'));
    expect(content, contains('"challengeType":"unknown"'));
    expect(content, contains('"hasTicket":true'));
    expect(content, contains('"bodyFormat":"html"'));
    expect(content, contains('"exception":"ClientException"'));
    const channel = MethodChannel('bloxawys/diagnostics');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => {
        'appVersion': '1.2.3+4',
        'architecture': 'x64',
        'extra': secrets[8],
      },
    );
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    // A stale/modified record on disk must be sanitized again before export.
    await file.writeAsString(
      '${jsonEncode({
        'time': '2026-11-26T10:00:00.000Z',
        'component': 'login',
        'level': 'WARNING',
        'event': 'failed',
        'account': secrets[11],
        'rblx-challenge-metadata': secrets[5],
        'errorMessages': [secrets[8]],
      })}\n',
      mode: FileMode.append,
    );
    final output = Directory(p.join(temp.path, "ZIP report ' with spaces"));
    final archive = await Diagnostics(log).export(destination: output);
    await log.size();
    expect(archive.path, endsWith('.zip'));
    final decoded = ZipDecoder().decodeBytes(
      await archive.readAsBytes(),
      verify: true,
    );
    expect(
      decoded.files.map((file) => file.name),
      unorderedEquals(['report.json', 'bloxawys.jsonl']),
    );
    final report = utf8.decode(
      decoded.findFile('report.json')!.content as List<int>,
    );
    final archivedLog = utf8.decode(
      decoded.findFile('bloxawys.jsonl')!.content as List<int>,
    );
    for (final secret in secrets) {
      expect(report, isNot(contains(secret)));
      expect(archivedLog, isNot(contains(secret)));
    }
    final metadata = jsonDecode(report) as Map;
    expect(metadata, containsPair('os', Platform.operatingSystem));
    if (Platform.isWindows) {
      expect(metadata, containsPair('appVersion', '1.2.3+4'));
      expect(metadata['windowsVersion'], isNotNull);
      expect(metadata['windowsBuild'], isNotNull);
      expect(metadata, containsPair('systemArchitecture', 'x64'));
    }
    expect(metadata['createdAt'], isNotNull);
    expect(metadata['recentErrors'], isNotEmpty);
    expect(archivedLog, contains('"event":"requestFailed"'));
  });
}
