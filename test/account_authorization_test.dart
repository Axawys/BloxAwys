import 'dart:async';
import 'dart:io';

import 'package:bloxawys/app_controller.dart';
import 'package:bloxawys/models/account.dart';
import 'package:bloxawys/models/macro.dart';
import 'package:bloxawys/models/settings.dart';
import 'package:bloxawys/services/account_store.dart';
import 'package:bloxawys/services/logger.dart';
import 'package:bloxawys/services/macro_store.dart';
import 'package:bloxawys/services/multi_instance.dart';
import 'package:bloxawys/services/roblox_api.dart';
import 'package:bloxawys/services/roblox_launcher.dart';
import 'package:bloxawys/services/settings_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _AccountStore extends AccountStore {
  _AccountStore(List<Account> accounts) : saved = List.of(accounts);

  List<Account> saved;
  Future<void> Function()? beforeSave;

  @override
  Future<List<Account>> load() async => saved;

  @override
  Future<void> save(List<Account> accounts) async {
    await beforeSave?.call();
    saved = List.of(accounts);
  }
}

class _Launcher extends RobloxLauncher {
  final tickets = <String>[];

  @override
  Future<int> launch({required String ticket, int? placeId}) async {
    tickets.add(ticket);
    return tickets.length;
  }
}

class _SettingsStore extends SettingsStore {
  @override
  Future<AppSettings> load() async => const AppSettings();
}

class _MacroStore extends MacroStore {
  @override
  Future<List<Macro>> load() async => [];
}

class _MultiInstance extends MultiInstance {
  @override
  MultiInstanceStatus enable() => MultiInstanceStatus.enabled;
}

Account _account(int id, String cookie) => Account(
  userId: id,
  username: 'test-user-$id',
  displayName: 'Test user $id',
  cookie: cookie,
);

http.Response _ticket(String name, {String? rotation}) => http.Response(
  '',
  200,
  headers: {
    'rbx-authentication-ticket': name,
    if (rotation != null) 'set-cookie': '.ROBLOSECURITY=$rotation; Secure',
  },
);

void main() {
  late Directory dir;
  late AppLogger log;
  late _Launcher launcher;
  late _AccountStore store;
  late AppController controller;

  Future<void> init(List<Account> accounts, MockClientHandler requests) async {
    store = _AccountStore(accounts);
    launcher = _Launcher();
    controller = AppController(
      store: store,
      launcher: launcher,
      logger: log,
      settingsStore: _SettingsStore(),
      macroStore: _MacroStore(),
      instances: _MultiInstance(),
      api: RobloxApi(
        MockClient(
          (request) async => request.url.host == 'thumbnails.roblox.com'
              ? http.Response('{"data":[]}', 200)
              : requests(request),
        ),
        log,
      ),
    );
    addTearDown(controller.dispose);
    await controller.init();
    expect(controller.loaded, isTrue);
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('bloxawys-accounts-test-');
    log = AppLogger(directory: () async => dir);
  });

  tearDown(() async {
    await log.size();
    await dir.delete(recursive: true);
  });

  test('parallel launches isolate CSRF and serialize cookie writes', () async {
    final a = _account(1, 'a-old');
    final b = _account(2, 'b-old');
    final aSaveStarted = Completer<void>();
    final bResponse = Completer<void>();
    final unlock = Completer<void>();
    var writes = 0;
    await init([a, b], (request) async {
      switch (request.headers['cookie']) {
        case '.ROBLOSECURITY=a-old':
          expect(request.headers['x-csrf-token'], isNull);
          return http.Response(
            '',
            403,
            headers: {
              'x-csrf-token': 'csrf-a',
              'set-cookie': '.ROBLOSECURITY=a-new; Secure',
            },
          );
        case '.ROBLOSECURITY=a-new':
          expect(store.saved.first.cookie, 'a-new');
          expect(request.headers['x-csrf-token'], 'csrf-a');
          return _ticket('ticket-a');
        case '.ROBLOSECURITY=b-old':
          await aSaveStarted.future;
          expect(request.headers['x-csrf-token'], isNull);
          bResponse.complete();
          return _ticket('ticket-b', rotation: 'b-new');
        default:
          fail('Unexpected request cookie');
      }
    });
    store.beforeSave = () async {
      if (++writes == 1) {
        aSaveStarted.complete();
        await unlock.future;
      }
    };
    final bothLaunches = Future.wait([
      controller.launch(a),
      controller.launch(b),
    ]);
    await bResponse.future;
    await Future<void>.delayed(Duration.zero);
    expect(writes, 1);
    unlock.complete();
    await bothLaunches;
    expect(writes, 2);
    expect(store.saved.map((account) => account.cookie), ['a-new', 'b-new']);
    expect(controller.accounts, orderedEquals(store.saved));
    expect(launcher.tickets, unorderedEquals(['ticket-a', 'ticket-b']));

    final records = (await log.snapshot()).where(
      (record) => record['endpoint'] == ApiEndpoint.authenticationTicket.url,
    );
    final aRecords = records.where(
      (record) => record['account'] == log.accountAlias(a.userId),
    );
    expect(aRecords.map((record) => record['attempt']), [1, 2]);
    expect(records.map((record) => record['operation']).toSet(), hasLength(2));
  });

  test(
    'main account succeeds and two secondary accounts retain independent 403s',
    () async {
      final mainAccount = _account(1, 'main-cookie');
      final secondary = [
        _account(2, 'second-cookie'),
        _account(3, 'third-cookie'),
      ];
      final requests = <String?>[];
      await init([mainAccount, ...secondary], (request) async {
        final cookie = request.headers['cookie'];
        requests.add(cookie);
        expect(request.headers['x-csrf-token'], isNull);
        return cookie == '.ROBLOSECURITY=main-cookie'
            ? _ticket('main-ticket')
            : http.Response(
                '{"errors":[{"code":0,"message":"Forbidden"}]}',
                403,
              );
      });
      await Future.wait([
        controller.launch(mainAccount),
        for (final account in secondary)
          expectLater(
            controller.launch(account),
            throwsA(
              isA<RobloxApiException>()
                  .having(
                    (error) => error.category,
                    'category',
                    RobloxFailure.forbidden,
                  )
                  .having((error) => error.statusCode, 'HTTP status', 403),
            ),
          ),
      ]);
      expect(requests.toSet(), hasLength(3));
      expect(requests, hasLength(3));
      expect(launcher.tickets, ['main-ticket']);
      expect(controller.isRunning(mainAccount), isTrue);
      expect(controller.accounts.every((item) => !item.needsRelogin), isTrue);
      final records = (await log.snapshot()).where(
        (record) => record['endpoint'] == ApiEndpoint.authenticationTicket.url,
      );
      expect(
        records.map((record) => record['httpStatus']),
        unorderedEquals([200, 403, 403]),
      );
      expect(records.map((record) => record['account']).toSet(), hasLength(3));
    },
  );

  test('late rotation cannot overwrite a new login even when the original cookie is identical', () async {
    final account = _account(1, 'old');
    final pending = Completer<http.Response>();
    final started = Completer<void>();
    var ticketRequests = 0;
    await init([account], (request) async {
      if (request.method == 'GET') {
        return http.Response(
          '{"id":1,"name":"mock","displayName":"mock"}',
          200,
        );
      }
      ticketRequests++;
      started.complete();
      return pending.future;
    });
    final launch = expectLater(
      controller.launch(account),
      throwsA(isA<AccountSessionChangedException>()),
    );
    await started.future;
    await controller.addFromCookie(account.cookie);
    pending.complete(
      http.Response(
        '',
        403,
        headers: {
          'x-csrf-token': 'old-csrf',
          'set-cookie': '.ROBLOSECURITY=late-rotation',
        },
      ),
    );
    await launch;
    expect(store.saved.single.username, 'mock');
    expect(store.saved.single.cookie, 'old');
    expect(launcher.tickets, isEmpty);
    expect(ticketRequests, 1);
  });

  test('late success cannot launch a removed account', () async {
    final account = _account(1, 'old');
    final pending = Completer<http.Response>();
    await init([account], (_) => pending.future);
    final launch = expectLater(
      controller.launch(account),
      throwsA(isA<AccountSessionChangedException>()),
    );
    await controller.remove(account);
    pending.complete(_ticket('late', rotation: 'late-rotation'));
    await launch;
    expect(store.saved, isEmpty);
    expect(launcher.tickets, isEmpty);
  });

  test(
    'an account removed during the initial request is not retried',
    () async {
      final account = _account(1, 'old');
      final pending = Completer<http.Response>();
      var calls = 0;
      await init([account], (_) {
        calls++;
        return pending.future;
      });
      final launch = expectLater(
        controller.launch(account),
        throwsA(isA<AccountSessionChangedException>()),
      );
      await controller.remove(account);
      pending.complete(
        http.Response('', 403, headers: {'x-csrf-token': 'mock-csrf'}),
      );
      await launch;
      expect(calls, 1);
      expect(launcher.tickets, isEmpty);
    },
  );

  test(
    'failed secure write is recoverable and leaves other accounts intact',
    () async {
      final a = _account(1, 'a-old');
      final b = _account(2, 'b-old');
      await init([a, b], (request) async {
        expect(request.headers['cookie'], '.ROBLOSECURITY=a-old');
        return http.Response(
          '',
          403,
          headers: {
            'x-csrf-token': 'csrf-a',
            'set-cookie': '.ROBLOSECURITY=a-new',
          },
        );
      });
      store.beforeSave = () async {
        throw const FileSystemException('private-storage-path');
      };
      await expectLater(
        controller.launch(a),
        throwsA(isA<AccountStorageException>()),
      );
      expect(controller.accounts.map((item) => item.cookie), [
        'a-old',
        'b-old',
      ]);
      expect(launcher.tickets, isEmpty);
      store.beforeSave = null;
      await controller.remove(a);
      expect(store.saved.map((item) => item.cookie), ['b-old']);
    },
  );
}
