import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'logger.dart';
import 'roblox_api_error.dart';

export 'roblox_api_error.dart';

class RobloxUser {
  RobloxUser({
    required this.id,
    required this.name,
    required this.displayName,
    this.rotatedCookie,
  });
  final int id;
  final String name;
  final String displayName;
  final String? rotatedCookie;
}

class AuthTicket {
  AuthTicket(this.ticket, this.rotatedCookie);
  final String ticket;
  final String? rotatedCookie;
}

class RobloxApi {
  RobloxApi([
    http.Client? client,
    AppLogger? logger,
    Duration requestTimeout = const Duration(seconds: 20),
  ]) : _client = client ?? http.Client(),
       _log = logger ?? AppLogger.instance,
       _timeout = requestTimeout;

  final http.Client _client;
  final AppLogger _log;
  final Duration _timeout;

  static const _userAgent = 'BloxAwys/0.1';

  Map<String, String> _headers(String cookie, {String? csrf}) => {
    'Cookie': '.ROBLOSECURITY=$cookie',
    'User-Agent': _userAgent,
    'Referer': 'https://www.roblox.com/',
    'Origin': 'https://www.roblox.com',
    'Content-Type': 'application/json',
    'X-CSRF-TOKEN': ?csrf,
  };

  Future<RobloxUser> getAuthenticatedUser(
    String cookie, {
    String? operation,
  }) async {
    final request = _AuthRequest(
      ApiEndpoint.authenticatedUser,
      operation ?? AppLogger.newOperation(),
      1,
      null,
    );
    final response = await _send(request, cookie);
    final body = _ResponseBody(response);
    final rotated = _rotatedCookie(response, cookie);
    final json = body.json;
    final id = json?['id'];
    final name = json?['name'];
    final displayName = json?['displayName'];
    final valid = id is int && name is String && displayName is String;
    final category =
        _statusFailure(response, body) ??
        (valid ? null : RobloxFailure.invalidResponse);
    _recordResponse(
      request,
      response,
      body,
      rotated,
      category,
      accountAlias: response.statusCode == 200 && valid
          ? _log.accountAlias(id)
          : null,
    );
    if (category != null) throw _error(category, request, response);
    return RobloxUser(
      id: id as int,
      name: name as String,
      displayName: displayName as String,
      rotatedCookie: rotated,
    );
  }

  /// Ссылки на аватары (headshot) для списка пользователей.
  Future<Map<int, String>> getHeadshots(List<int> userIds) async {
    if (userIds.isEmpty) return {};
    final uri = Uri.https(
      'thumbnails.roblox.com',
      '/v1/users/avatar-headshot',
      {
        'userIds': userIds.join(','),
        'size': '150x150',
        'format': 'Png',
        'isCircular': 'false',
      },
    );
    final res = await _client
        .get(uri, headers: {'User-Agent': _userAgent})
        .timeout(_timeout);
    if (res.statusCode != 200) return {};
    final data = (jsonDecode(res.body) as Map<String, dynamic>)['data'] as List;
    return {
      for (final item in data.cast<Map<String, dynamic>>())
        if (item['state'] == 'Completed' && item['imageUrl'] != null)
          item['targetId'] as int: item['imageUrl'] as String,
    };
  }

  /// Только один повтор, когда Roblox явно вернул CSRF-токен.
  /// Ротация применяется до следующего запроса и перед возвратом ошибки.
  Future<AuthTicket> getAuthTicket(
    String cookie, {
    int? accountId,
    String? operation,
    Future<void> Function(String cookie)? onCookieRotated,
    void Function()? beforeRetry,
  }) async {
    final operationId = operation ?? AppLogger.newOperation();
    final alias = accountId == null ? null : _log.accountAlias(accountId);
    var currentCookie = cookie;
    String? csrf;
    for (var attempt = 1; ; attempt++) {
      final request = _AuthRequest(
        ApiEndpoint.authenticationTicket,
        operationId,
        attempt,
        alias,
      );
      final response = await _send(request, currentCookie, csrf: csrf);
      final body = _ResponseBody(response);
      final rotated = _rotatedCookie(response, currentCookie);
      final nextCsrf = response.headers['x-csrf-token']?.trim();
      final ticket = response.headers['rbx-authentication-ticket']?.trim();
      var category = _statusFailure(response, body);
      final retryCsrf =
          category == RobloxFailure.forbidden &&
          attempt == 1 &&
          nextCsrf != null &&
          nextCsrf.isNotEmpty;
      if (category == RobloxFailure.forbidden &&
          attempt == 2 &&
          ((nextCsrf?.isNotEmpty ?? false) || body.csrfRejected)) {
        category = RobloxFailure.csrfRejected;
      }
      if (response.statusCode == 200 &&
          category == null &&
          (ticket == null || ticket.isEmpty)) {
        category = body.malformed
            ? RobloxFailure.invalidResponse
            : RobloxFailure.missingTicket;
      }
      _recordResponse(
        request,
        response,
        body,
        rotated,
        retryCsrf ? null : category,
      );
      if (rotated != null) {
        await onCookieRotated?.call(rotated);
        currentCookie = rotated;
      }
      if (retryCsrf) {
        beforeRetry?.call();
        csrf = nextCsrf;
        continue;
      }
      if (category != null) throw _error(category, request, response);
      return AuthTicket(
        ticket!,
        currentCookie == cookie ? null : currentCookie,
      );
    }
  }

  Future<http.Response> _send(
    _AuthRequest request,
    String cookie, {
    String? csrf,
  }) async {
    _log.record(
      LogLevel.debug,
      LogComponent.robloxApi,
      LogEvent.requestStarted,
      {...request.fields, 'hasCsrf': csrf != null},
    );
    final abort = Completer<void>();
    final outgoing = http.AbortableRequest(
      request.endpoint.method,
      Uri.parse(request.endpoint.url),
      abortTrigger: abort.future,
    )..followRedirects = false;
    if (request.endpoint.method == 'POST') outgoing.body = '{}';
    outgoing.headers.addAll(_headers(cookie, csrf: csrf));
    try {
      return await _client
          .send(outgoing)
          .then(http.Response.fromStream)
          .timeout(
            _timeout,
            onTimeout: () {
              abort.complete();
              throw TimeoutException('Roblox request');
            },
          );
    } catch (error) {
      final (category, kind) = switch (error) {
        TimeoutException() => (RobloxFailure.timeout, 'TimeoutException'),
        SocketException() || TlsException() || HttpException() => (
          RobloxFailure.network,
          DiagnosticSanitizer.exceptionKind(error),
        ),
        http.RequestAbortedException() => (
          RobloxFailure.network,
          'RequestAbortedException',
        ),
        http.ClientException() => (RobloxFailure.network, 'ClientException'),
        FormatException() => (RobloxFailure.invalidResponse, 'FormatException'),
        _ => (RobloxFailure.unknown, 'unexpected'),
      };
      _log.record(
        LogLevel.error,
        LogComponent.robloxApi,
        LogEvent.requestFailed,
        {...request.fields, 'category': category.name, 'exception': kind},
      );
      throw RobloxApiException(category, operation: request.operation);
    } finally {
      request.timer.stop();
    }
  }

  static RobloxFailure? _statusFailure(
    http.Response response,
    _ResponseBody body,
  ) {
    final status = response.statusCode;
    if (response.headers.keys.any(
          (key) => const {
            'rblx-challenge-id',
            'rblx-challenge-type',
            'rblx-challenge-metadata',
          }.contains(key),
        ) ||
        (status == 403 && body.challengeRequired)) {
      return RobloxFailure.securityChallenge;
    }
    return switch (status) {
      200 => null,
      401 => RobloxFailure.invalidSession,
      403 => RobloxFailure.forbidden,
      429 => RobloxFailure.rateLimited,
      >= 500 && <= 599 => RobloxFailure.server,
      _ =>
        body.malformed ? RobloxFailure.invalidResponse : RobloxFailure.unknown,
    };
  }

  static RobloxApiException _error(
    RobloxFailure category,
    _AuthRequest request,
    http.Response response,
  ) => category == RobloxFailure.invalidSession
      ? RobloxAuthException(operation: request.operation)
      : RobloxApiException(
          category,
          operation: request.operation,
          statusCode: response.statusCode,
          retryAfter: category == RobloxFailure.rateLimited
              ? _retryAfter(response)
              : null,
        );

  void _recordResponse(
    _AuthRequest request,
    http.Response response,
    _ResponseBody body,
    String? rotated,
    RobloxFailure? category, {
    String? accountAlias,
  }) {
    final headers = response.headers;
    _log.record(
      category == null ? LogLevel.info : LogLevel.warning,
      LogComponent.robloxApi,
      LogEvent.request,
      {
        ...request.fields,
        'account': ?accountAlias,
        'httpStatus': response.statusCode,
        'hasCsrf': headers.containsKey('x-csrf-token'),
        'hasTicket': headers.containsKey('rbx-authentication-ticket'),
        'hasSetCookie': headers.containsKey('set-cookie'),
        'cookieRotated': rotated != null,
        'hasChallengeId': headers.containsKey('rblx-challenge-id'),
        'challengeType': safeChallengeType(headers['rblx-challenge-type']),
        'hasChallengeMetadata': headers.containsKey('rblx-challenge-metadata'),
        'contentType': body.contentType,
        'bodyFormat': body.format,
        if (body.codes.isNotEmpty) 'errorCodes': body.codes,
        if (body.messages.isNotEmpty) 'errorMessages': body.messages,
        if (category != null) 'category': category.name,
        if (response.statusCode == 429)
          'retryAfterSeconds': _retryAfter(response)?.inSeconds,
      },
    );
  }

  static Duration? _retryAfter(http.Response response) {
    final value = response.headers['retry-after']?.trim();
    if (value == null) return null;
    if (RegExp(r'^\d+$').hasMatch(value)) {
      final seconds = int.tryParse(value);
      if (seconds != null && seconds <= 8640000000000) {
        return Duration(seconds: seconds);
      }
    }
    try {
      final remaining = HttpDate.parse(value)
          .toUtc()
          .difference(DateTime.now().toUtc());
      return remaining.isNegative
          ? Duration.zero
          : Duration(seconds: (remaining.inMilliseconds + 999) ~/ 1000);
    } on FormatException {
      return null;
    } on HttpException {
      return null;
    }
  }

  // package:http folds repeated Set-Cookie fields. The comma in Expires
  // is followed by a date, whereas a new cookie begins with name=.
  static final _cookieSeparator = RegExp(r',(?=\s*[^=;,\s]+\s*=)');

  static String? _rotatedCookie(http.Response response, String current) {
    final header = response.headers['set-cookie'];
    if (header == null) return null;
    String? value;
    for (final part in header.split(_cookieSeparator)) {
      final field = part.trim();
      if (!field.startsWith('.ROBLOSECURITY=')) continue;
      try {
        final cookie = Cookie.fromSetCookieValue(field);
        final lifetime = cookie.maxAge;
        final expiry = cookie.expires;
        value =
            cookie.value.isEmpty ||
                (lifetime != null
                    ? lifetime <= 0
                    : expiry != null && !expiry.isAfter(DateTime.now()))
            ? null
            : cookie.value;
      } on FormatException {
        continue;
      } on HttpException {
        continue;
      }
    }
    return value == current ? null : value;
  }
}

class _AuthRequest {
  _AuthRequest(this.endpoint, this.operation, this.attempt, this.account);
  final ApiEndpoint endpoint;
  final String operation;
  final int attempt;
  final String? account;
  final timer = Stopwatch()..start();

  Map<String, Object?> get fields => {
    'method': endpoint.method,
    'endpoint': endpoint.url,
    'operation': operation,
    'attempt': attempt,
    'account': account,
    'durationMs': timer.elapsedMilliseconds,
  };
}

class _ResponseBody {
  _ResponseBody(http.Response response)
    : contentType = safeContentType(response.headers['content-type']) {
    if (response.bodyBytes.length > 64 * 1024) {
      format = 'tooLarge';
      return;
    }
    final text = utf8.decode(response.bodyBytes, allowMalformed: true).trim();
    if (text.isEmpty) {
      format = 'empty';
    } else if (contentType == 'text/html' || text.startsWith('<')) {
      format = 'html';
    } else if (contentType.endsWith('json') ||
        text.startsWith('{') ||
        text.startsWith('[')) {
      try {
        final decoded = jsonDecode(text);
        format = decoded is Map<String, dynamic> ? 'json' : 'invalidJson';
        if (decoded is Map<String, dynamic>) json = decoded;
      } on FormatException {
        format = 'invalidJson';
      }
    } else {
      format = 'other';
    }
    final errors = json?['errors'];
    if (errors is! List) return;
    for (final error in errors.take(5).whereType<Map>()) {
      final code = error['code'];
      final message = error['message'];
      if (code is int) codes.add(code);
      if (message is! String) continue;
      final key = message.trim().toLowerCase().replaceFirst(RegExp(r'\.$'), '');
      final safe = safeApiMessages[key];
      if (safe != null) messages.add(safe);
      csrfRejected |= key == 'token validation failed';
      challengeRequired |=
          key == 'challenge is required to authorize the request';
    }
  }

  final String contentType;
  late final String format;
  Map<String, dynamic>? json;
  final codes = <int>[];
  final messages = <String>[];
  bool csrfRejected = false;
  bool challengeRequired = false;
  bool get malformed => format != 'json' && format != 'empty';
}
