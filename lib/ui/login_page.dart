import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../services/logger.dart';

/// Окно входа в Roblox. Возвращает значение cookie `.ROBLOSECURITY`
/// или null, если пользователь закрыл окно.
///
/// Каждый вход идёт в отдельном временном профиле WebView2, поэтому второй
/// вход не подхватывает первый аккаунт. После входа профиль удаляется.
/// Из аккаунта при этом не выходим: выход сделал бы сохранённую cookie
/// недействительной.
class LoginPage extends StatefulWidget {
  const LoginPage({super.key, required this.operation, required this.log});

  final String operation;
  final AppLogger log;

  static Future<String?> open(
    BuildContext context,
    String operation,
    AppLogger log,
  ) {
    return Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => LoginPage(operation: operation, log: log),
      ),
    );
  }

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  static final _robloxUrl = WebUri('https://www.roblox.com');

  Directory? _profileDir;
  WebViewEnvironment? _env;
  Timer? _poll;
  String? _error;
  bool _done = false;
  bool _checking = false;
  bool _cookieCheckFailed = false;
  double _progress = 0;
  late final AppLogger _log;
  late final String _operation;

  @override
  void initState() {
    super.initState();
    _log = widget.log;
    _operation = widget.operation;
    _record(LogLevel.info, LogEvent.started);
    _createEnvironment();
  }

  Future<void> _createEnvironment() async {
    Directory? dir;
    try {
      final version = await WebViewEnvironment.getAvailableVersion();
      if (!mounted) return;
      if (version == null) {
        _record(LogLevel.warning, LogEvent.failed);
        setState(
          () => _error = 'Не найден Microsoft Edge WebView2 Runtime. Установите его с сайта Microsoft.',
        );
        return;
      }
      dir = await Directory.systemTemp.createTemp('bloxawys_login_');
      final env = await WebViewEnvironment.create(
        settings: WebViewEnvironmentSettings(userDataFolder: dir.path),
      );
      if (!mounted) {
        await _disposeEnvironment(env, dir);
        return;
      }
      setState(() {
        _profileDir = dir;
        _env = env;
      });
      _record(LogLevel.info, LogEvent.ready);
      // Запасная проверка на случай, если после входа не сработает onLoadStop.
      _poll = Timer.periodic(const Duration(seconds: 2), (_) => _checkCookie());
    } catch (e) {
      _record(LogLevel.error, LogEvent.failed, e);
      if (dir != null) unawaited(_deleteProfile(dir));
      if (mounted) {
        setState(() => _error = 'Не удалось открыть окно входа в Roblox.');
      }
    }
  }

  Future<void> _checkCookie() async {
    final env = _env;
    if (env == null || _done || _checking || !mounted) return;
    _checking = true;
    try {
      final cookie = await CookieManager.instance(webViewEnvironment: env)
          .getCookie(url: _robloxUrl, name: '.ROBLOSECURITY');
      final value = cookie?.value?.toString();
      if (value != null &&
          value.isNotEmpty &&
          !_done &&
          mounted &&
          ModalRoute.of(context)?.isCurrent == true) {
        _done = true;
        _poll?.cancel();
        _record(LogLevel.info, LogEvent.cookieCaptured);
        Navigator.of(context).pop(value);
      }
    } catch (error) {
      if (!_cookieCheckFailed) {
        _cookieCheckFailed = true;
        _record(LogLevel.debug, LogEvent.requestFailed, error);
      }
    } finally {
      _checking = false;
    }
  }

  @override
  void dispose() {
    _poll?.cancel();
    final env = _env;
    final dir = _profileDir;
    if (!_done && _error == null) _record(LogLevel.info, LogEvent.cancelled);
    if (env != null) unawaited(_disposeEnvironment(env, dir));
    super.dispose();
  }

  /// Процессы WebView2 держат файлы профиля ещё какое-то время после
  /// закрытия, поэтому удаляем с повторами.
  Future<void> _disposeEnvironment(
    WebViewEnvironment env,
    Directory? dir,
  ) async {
    try {
      await env.dispose();
    } catch (error) {
      _record(LogLevel.warning, LogEvent.failed, error);
    } finally {
      if (dir != null) await _deleteProfile(dir);
    }
  }

  Future<void> _deleteProfile(Directory dir) async {
    for (var i = 0; i < 10; i++) {
      try {
        if (await dir.exists()) await dir.delete(recursive: true);
        return;
      } catch (error) {
        if (i == 9) {
          _record(LogLevel.warning, LogEvent.profileCleanupFailed, error);
          return;
        }
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
  }

  void _record(LogLevel level, LogEvent event, [Object? error]) {
    _log.record(level, LogComponent.login, event, {
      'operation': _operation,
      if (error != null) 'exception': DiagnosticSanitizer.exceptionKind(error),
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Вход в Roblox'),
        bottom: _progress > 0 && _progress < 1
            ? PreferredSize(
                preferredSize: const Size.fromHeight(2),
                child: LinearProgressIndicator(value: _progress, minHeight: 2),
              )
            : null,
      ),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(_error!, textAlign: TextAlign.center),
        ),
      );
    }
    if (_env == null) return const Center(child: CircularProgressIndicator());

    return InAppWebView(
      webViewEnvironment: _env,
      initialUrlRequest: URLRequest(
        url: WebUri('https://www.roblox.com/login'),
      ),
      onLoadStop: (_, _) => _checkCookie(),
      onUpdateVisitedHistory: (_, _, _) => _checkCookie(),
      onProgressChanged: (_, progress) {
        if (mounted) setState(() => _progress = progress / 100);
      },
    );
  }
}
