import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'roblox_api_error.dart';

enum LogLevel { debug, info, warning, error }

enum LogComponent {
  app,
  login,
  accounts,
  robloxApi,
  launcher,
  multiInstance,
  diagnostics,
}

enum LogEvent {
  started,
  ready,
  cancelled,
  failed,
  profileCleanupFailed,
  cookieCaptured,
  accountAdded,
  accountUpdated,
  accountRemoved,
  cookieRotated,
  sessionChanged,
  requestStarted,
  request,
  requestFailed,
  launchStarted,
  launchSucceeded,
  status,
  settingsChanged,
  exported,
}

enum ApiEndpoint {
  authenticatedUser('GET', 'https://users.roblox.com/v1/users/authenticated'),
  authenticationTicket(
    'POST',
    'https://auth.roblox.com/v1/authentication-ticket',
  );

  const ApiEndpoint(this.method, this.url);
  final String method;
  final String url;
}

/// Only these locally defined messages can cross the HTTP diagnostic boundary.
const safeApiMessages = {
  'authorization has been denied for this request':
      'Authorization has been denied for this request.',
  'token validation failed': 'Token Validation Failed',
  'challenge is required to authorize the request':
      'Challenge is required to authorize the request',
  'too many requests': 'Too Many Requests',
  'internal server error': 'Internal Server Error',
  'service unavailable': 'Service Unavailable',
  'unauthorized': 'Unauthorized',
  'forbidden': 'Forbidden',
};

const _challengeTypes = {
  'captcha',
  'twostepverification',
  'reauthentication',
  'biometric',
  'deviceintegrity',
  'proofofwork',
  'securityquestions',
  'emailverification',
  'chef',
  'blocksession',
  'forceauthenticator',
  'unknown',
};

String? safeChallengeType(String? value) {
  if (value == null) return null;
  final type = value.toLowerCase().trim();
  return _challengeTypes.contains(type) ? type : 'unknown';
}

String safeContentType(String? value) {
  final type = value?.split(';').first.trim().toLowerCase();
  return switch (type) {
    'application/json' ||
    'application/problem+json' ||
    'text/html' ||
    'text/plain' ||
    'application/octet-stream' => type!,
    null || '' => 'absent',
    _ => 'other',
  };
}

/// Structured allowlist. Free text (including exception strings, headers,
/// profile names and response bodies) is never accepted.
class DiagnosticSanitizer {
  static final _id = RegExp(r'^[0-9a-f]{24}$');
  static final _timestamp = RegExp(r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$');

  static String exceptionKind(Object error) => switch (error) {
    SocketException() => 'SocketException',
    HandshakeException() => 'HandshakeException',
    TlsException() => 'TlsException',
    HttpException() => 'HttpException',
    FileSystemException() => 'FileSystemException',
    ProcessException() => 'ProcessException',
    FormatException() => 'FormatException',
    _ => 'unexpected',
  };

  static Map<String, Object> fields(Map<dynamic, dynamic> input) {
    final result = <String, Object>{};
    for (final MapEntry(:key, :value) in input.entries) {
      final allowed = switch (key) {
        'operation' || 'account' => value is String && _id.hasMatch(value),
        'method' => const {'GET', 'POST'}.contains(value),
        'endpoint' => ApiEndpoint.values.any(
          (endpoint) => endpoint.url == value,
        ),
        'category' => RobloxFailure.values.asNameMap().containsKey(value),
        'attempt' => value is int && value >= 1 && value <= 2,
        'httpStatus' => value is int && value >= 100 && value <= 599,
        'durationMs' || 'retryAfterSeconds' =>
          value is int && value >= 0 && value <= 8640000000000,
        'hasCsrf' ||
        'hasTicket' ||
        'hasSetCookie' ||
        'cookieRotated' ||
        'hasChallengeId' ||
        'hasChallengeMetadata' ||
        'extended' => value is bool,
        'challengeType' => _challengeTypes.contains(value),
        'contentType' => const {
          'application/json',
          'application/problem+json',
          'text/html',
          'text/plain',
          'application/octet-stream',
          'absent',
          'other',
        }.contains(value),
        'bodyFormat' => const {
          'empty',
          'json',
          'invalidJson',
          'html',
          'other',
          'tooLarge',
        }.contains(value),
        'exception' => const {
          'TimeoutException',
          'ClientException',
          'RequestAbortedException',
          'SocketException',
          'HandshakeException',
          'TlsException',
          'HttpException',
          'FileSystemException',
          'ProcessException',
          'FormatException',
          'unexpected',
        }.contains(value),
        'status' => const {
          'enabled',
          'robloxAlreadyRunning',
          'unsupported',
        }.contains(value),
        _ => false,
      };
      if (allowed) result[key as String] = value as Object;
    }
    final codes = input['errorCodes'];
    if (codes is List) {
      result['errorCodes'] = codes
          .take(5)
          .whereType<int>()
          .where((code) => code >= 0 && code <= 65535)
          .toList();
    }
    final messages = input['errorMessages'];
    if (messages is List) {
      result['errorMessages'] = messages
          .take(5)
          .whereType<String>()
          .where(safeApiMessages.containsValue)
          .toList();
    }
    return result;
  }

  static Map<String, Object>? storedRecord(String line) {
    try {
      final record = jsonDecode(line);
      if (record is! Map) return null;
      final timestamp = record['time'];
      final level = record['level'];
      final component = record['component'];
      final event = record['event'];
      if (timestamp is! String ||
          !_timestamp.hasMatch(timestamp) ||
          !LogLevel.values.any((item) => item.name.toUpperCase() == level) ||
          !LogComponent.values.asNameMap().containsKey(component) ||
          !LogEvent.values.asNameMap().containsKey(event)) {
        return null;
      }
      return {
        'time': timestamp,
        'level': level as String,
        'component': component as String,
        'event': event as String,
        ...fields(record),
      };
    } on FormatException {
      return null;
    }
  }
}

class AppLogger {
  AppLogger({
    required this._directory,
    this.maxFileBytes = 256 * 1024,
    this.fileCount = 4,
  }) : assert(maxFileBytes > 0 && fileCount > 0);

  static final instance = AppLogger(
    directory: () async => Directory(
      p.join((await getApplicationSupportDirectory()).path, 'logs'),
    ),
  );
  static final _random = Random.secure();

  static String newOperation() => List.generate(
    12,
    (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  final Future<Directory> Function() _directory;
  final int maxFileBytes;
  final int fileCount;
  final _accountAliases = <int, String>{};
  Future<void> _tail = Future.value();
  bool extended = false;
  bool _writeFailed = false;
  bool get writeFailed => _writeFailed;

  String accountAlias(int userId) =>
      _accountAliases.putIfAbsent(userId, newOperation);

  void record(
    LogLevel level,
    LogComponent component,
    LogEvent event, [
    Map<String, Object?> data = const {},
  ]) {
    if (level == LogLevel.debug && !extended) return;
    final now = DateTime.now().toUtc();
    final time = DateTime.fromMillisecondsSinceEpoch(
      now.millisecondsSinceEpoch,
      isUtc: true,
    );
    final line = utf8.encode(
      '${jsonEncode({'time': time.toIso8601String(), 'level': level.name.toUpperCase(), 'component': component.name, 'event': event.name, ...DiagnosticSanitizer.fields(data)})}\n',
    );
    _write(line);
  }

  void _write(List<int> line) {
    _enqueue(() async {
      try {
        if (line.length > maxFileBytes) return;
        final dir = await _openDirectory();
        final file = _file(dir, 0);
        if (await file.exists() &&
            await file.length() + line.length > maxFileBytes) {
          final oldest = _file(dir, fileCount - 1);
          if (await oldest.exists()) await oldest.delete();
          for (var index = fileCount - 2; index >= 0; index--) {
            final source = _file(dir, index);
            if (await source.exists()) {
              await source.rename(_file(dir, index + 1).path);
            }
          }
        }
        await file.writeAsBytes(line, mode: FileMode.append);
        _writeFailed = false;
      } catch (_) {
        _writeFailed = true;
      }
    });
  }

  Future<T> _enqueue<T>(Future<T> Function() action) {
    final result = _tail.then((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<Directory> _openDirectory() async =>
      (await _directory()).create(recursive: true);

  Future<Directory> openDirectory() => _enqueue(_openDirectory);

  File _file(Directory dir, int index) => File(
    p.join(dir.path, index == 0 ? 'bloxawys.jsonl' : 'bloxawys.$index.jsonl'),
  );

  Future<int> size() => _enqueue(() async {
    final dir = await _openDirectory();
    var total = 0;
    for (var i = 0; i < fileCount; i++) {
      final file = _file(dir, i);
      if (await file.exists()) total += await file.length();
    }
    return total;
  });

  Future<void> clear() => _enqueue(() async {
    final dir = await _openDirectory();
    for (var i = 0; i < fileCount; i++) {
      final file = _file(dir, i);
      if (await file.exists()) await file.delete();
    }
    _writeFailed = false;
  });

  Future<List<Map<String, Object>>> snapshot() => _enqueue(() async {
    final dir = await _openDirectory();
    final result = <Map<String, Object>>[];
    for (var i = fileCount - 1; i >= 0; i--) {
      final file = _file(dir, i);
      if (!await file.exists()) continue;
      final bytes = await file
          .openRead(0, min(await file.length(), maxFileBytes))
          .expand((chunk) => chunk)
          .toList();
      for (final line in const LineSplitter().convert(
        utf8.decode(bytes, allowMalformed: true),
      )) {
        final record = DiagnosticSanitizer.storedRecord(line);
        if (record != null) result.add(record);
      }
    }
    return result;
  });
}
