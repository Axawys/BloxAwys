import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bloxawys/services/logger.dart';
import 'package:bloxawys/services/roblox_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _ticket = {'rbx-authentication-ticket': 'mock-ticket'};
const _csrf = {'x-csrf-token': 'mock-csrf'};

Matcher failure(RobloxFailure category, [int? status]) =>
    isA<RobloxApiException>()
        .having((error) => error.category, 'category', category)
        .having((error) => error.statusCode, 'HTTP status', status);

void main() {
  late Directory dir;
  late AppLogger log;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('bloxawys-api-test-');
    log = AppLogger(directory: () async => dir);
  });

  tearDown(() async {
    await log.size();
    await dir.delete(recursive: true);
  });

  test('ticket on the first request and successful cookie rotation', () async {
    final api = RobloxApi(
      MockClient((request) async {
        expect(request.method, 'POST');
        expect(request.url.host, 'auth.roblox.com');
        expect(request.url.path, '/v1/authentication-ticket');
        expect(request.headers['cookie'], '.ROBLOSECURITY=original-cookie');
        expect(request.headers['x-csrf-token'], isNull);
        expect(request.followRedirects, isFalse);
        return http.Response(
          '',
          200,
          headers: {
            ..._ticket,
            'set-cookie':
                'another=not-session; Expires=Wed, 21 Oct 2037 07:28:00 GMT, '
                '.ROBLOSECURITY=rotated-cookie; Path=/; Secure; HttpOnly',
          },
        );
      }),
      log,
    );
    final rotations = <String>[];
    final ticket = await api.getAuthTicket(
      'original-cookie',
      accountId: 123,
      onCookieRotated: (cookie) async => rotations.add(cookie),
    );
    expect(ticket.ticket, 'mock-ticket');
    expect(ticket.rotatedCookie, 'rotated-cookie');
    expect(rotations, ['rotated-cookie']);
    final record = (await log.snapshot()).single;
    expect(record, containsPair('hasTicket', true));
    expect(record, containsPair('cookieRotated', true));
  });

  test(
    '403 sends CSRF and rotation is saved before the successful retry',
    () async {
      var calls = 0;
      final rotations = <String>[];
      final api = RobloxApi(
        MockClient((request) async {
          if (++calls == 1) {
            expect(request.headers['cookie'], '.ROBLOSECURITY=initial');
            return http.Response(
              '{}',
              403,
              headers: {
                ..._csrf,
                'set-cookie': '.ROBLOSECURITY=intermediate; Secure',
              },
            );
          }
          expect(calls, 2);
          expect(rotations, ['intermediate']);
          expect(request.headers['cookie'], '.ROBLOSECURITY=intermediate');
          expect(request.headers['x-csrf-token'], 'mock-csrf');
          return http.Response('', 200, headers: _ticket);
        }),
        log,
      );
      final ticket = await api.getAuthTicket(
        'initial',
        accountId: 555,
        onCookieRotated: (cookie) async => rotations.add(cookie),
      );
      expect(ticket.rotatedCookie, 'intermediate');
      final records = await log.snapshot();
      expect(records.map((item) => item['attempt']), [1, 2]);
      expect(records.map((item) => item['operation']).toSet(), hasLength(1));
      expect(records.map((item) => item['account']).toSet(), hasLength(1));
      expect(records.first, containsPair('hasCsrf', true));
    },
  );

  test(
    'a rotation on a terminal failure is forwarded and expiry is ignored',
    () async {
      final cookies = <String>[];
      final responses = [
        http.Response(
          '',
          403,
          headers: {'set-cookie': '.ROBLOSECURITY=new; Path=/'},
        ),
        http.Response(
          '',
          401,
          headers: {'set-cookie': '.ROBLOSECURITY=deleted; Max-Age=0'},
        ),
      ];
      final api = RobloxApi(
        MockClient((_) async => responses.removeAt(0)),
        log,
      );
      Future<AuthTicket> request() => api.getAuthTicket(
        'old',
        onCookieRotated: (value) async => cookies.add(value),
      );
      await expectLater(
        request(),
        throwsA(failure(RobloxFailure.forbidden, 403)),
      );
      await expectLater(
        request(),
        throwsA(failure(RobloxFailure.invalidSession, 401)),
      );
      expect(cookies, ['new']);
    },
  );

  final cases = <(String, int, String, Map<String, String>, RobloxFailure)>[
    ('403 without CSRF', 403, '', {}, RobloxFailure.forbidden),
    ('blank CSRF', 403, '', {'x-csrf-token': ' '}, RobloxFailure.forbidden),
    ('expired session', 401, '', {}, RobloxFailure.invalidSession),
    ('server error', 500, '{}', {}, RobloxFailure.server),
    ('unavailable server', 503, '<html>proxy</html>', {}, RobloxFailure.server),
    (
      'security challenge with CSRF',
      403,
      '',
      {
        ..._csrf,
        'rblx-challenge-id': 'mock-challenge',
        'rblx-challenge-type': 'captcha',
        'rblx-challenge-metadata': 'mock-metadata',
      },
      RobloxFailure.securityChallenge,
    ),
    (
      'security challenge in the body',
      403,
      '{"errors":[{"code":0,"message":"Challenge is required to authorize the request"}]}',
      _csrf,
      RobloxFailure.securityChallenge,
    ),
    ('no ticket', 200, '{}', {}, RobloxFailure.missingTicket),
    (
      'malformed JSON',
      200,
      '{"x":',
      {'content-type': 'application/json'},
      RobloxFailure.invalidResponse,
    ),
    (
      'HTML instead of JSON',
      200,
      '<html>proxy</html>',
      {'content-type': 'text/html'},
      RobloxFailure.invalidResponse,
    ),
    (
      'HTML on HTTP 403',
      403,
      '<html>proxy</html>',
      {'content-type': 'text/html'},
      RobloxFailure.forbidden,
    ),
    ('unknown API error', 400, '{}', {}, RobloxFailure.unknown),
    (
      'redirect is not followed',
      302,
      '',
      {'location': 'https://example.invalid'},
      RobloxFailure.unknown,
    ),
  ];
  for (final (name, status, body, headers, category) in cases) {
    test(name, () async {
      var calls = 0;
      final api = RobloxApi(
        MockClient((_) async {
          calls++;
          return http.Response(body, status, headers: headers);
        }),
        log,
      );
      await expectLater(
        api.getAuthTicket('fake-cookie'),
        throwsA(failure(category, status)),
      );
      expect(calls, 1);
      final record = (await log.snapshot()).single;
      expect(record['category'], category.name);
      if (body.startsWith('<')) expect(record['bodyFormat'], 'html');
      if (category == RobloxFailure.securityChallenge &&
          headers.containsKey('rblx-challenge-id')) {
        expect(record, containsPair('hasChallengeId', true));
        expect(record, containsPair('hasChallengeMetadata', true));
        expect(record, containsPair('challengeType', 'captcha'));
      }
    });
  }

  for (final second in [
    http.Response('', 403, headers: _csrf),
    http.Response(
      '{"errors":[{"code":0,"message":"Token Validation Failed"}]}',
      403,
    ),
  ]) {
    test(
      'CSRF is rejected on second attempt (header ${second.headers.isNotEmpty})',
      () async {
        var calls = 0;
        final api = RobloxApi(
          MockClient(
            (_) async =>
                ++calls == 1 ? http.Response('', 403, headers: _csrf) : second,
          ),
          log,
        );
        await expectLater(
          api.getAuthTicket('fake-cookie'),
          throwsA(failure(RobloxFailure.csrfRejected, 403)),
        );
        expect(calls, 2);
      },
    );
  }

  test(
    '429 parses seconds and HTTP-date without automatically retrying',
    () async {
      final date = HttpDate.format(
        DateTime.now().toUtc().add(const Duration(minutes: 2)),
      );
      final values = ['75', date, 'invalid'];
      var calls = 0;
      final api = RobloxApi(
        MockClient(
          (_) async =>
              http.Response('', 429, headers: {'retry-after': values[calls++]}),
        ),
        log,
      );
      for (final duration in [
        const Duration(seconds: 75),
        isA<Duration>().having(
          (value) => value.inSeconds,
          'seconds',
          inInclusiveRange(115, 120),
        ),
        isNull,
      ]) {
        await expectLater(
          api.getAuthTicket('fake-cookie'),
          throwsA(
            isA<RobloxApiException>()
                .having(
                  (error) => error.category,
                  'category',
                  RobloxFailure.rateLimited,
                )
                .having((error) => error.retryAfter, 'retryAfter', duration),
          ),
        );
      }
      expect(calls, 3);
    },
  );

  test('timeout and network exceptions record types only', () async {
    final response = Completer<http.Response>();
    final timeoutApi = RobloxApi(
      MockClient((_) => response.future),
      log,
      const Duration(milliseconds: 20),
    );
    await expectLater(
      timeoutApi.getAuthTicket('fake-cookie'),
      throwsA(failure(RobloxFailure.timeout)),
    );
    response.complete(http.Response('', 200, headers: _ticket));
    final networkApi = RobloxApi(
      MockClient((_) async {
        throw const SocketException('network-exception-secret');
      }),
      log,
    );
    await expectLater(
      networkApi.getAuthTicket('fake-cookie'),
      throwsA(failure(RobloxFailure.network)),
    );
    final records = await log.snapshot();
    expect(records.map((record) => record['exception']), [
      'TimeoutException',
      'SocketException',
    ]);
    expect(jsonEncode(records), isNot(contains('network-exception-secret')));
  });

  test(
    'authenticated user validates the schema and handles rotation',
    () async {
      final api = RobloxApi(
        MockClient((request) async {
          expect(request.method, 'GET');
          expect(request.url.path, '/v1/users/authenticated');
          return http.Response(
            '{"id":101,"name":"private-name","displayName":"private-display-name"}',
            200,
            headers: {'set-cookie': '.ROBLOSECURITY=replacement; Secure'},
          );
        }),
        log,
      );
      final user = await api.getAuthenticatedUser('private-cookie');
      expect(user.id, 101);
      expect(user.rotatedCookie, 'replacement');
      expect(jsonEncode(await log.snapshot()), isNot(contains('private-')));
      final malformed = RobloxApi(
        MockClient((_) async => http.Response('{"id":"bad"}', 200)),
        log,
      );
      await expectLater(
        malformed.getAuthenticatedUser('private-cookie'),
        throwsA(failure(RobloxFailure.invalidResponse, 200)),
      );
    },
  );
}
