import 'dart:async';

import 'package:flutter/foundation.dart';

import 'models/account.dart';
import 'models/macro.dart';
import 'models/settings.dart';
import 'services/account_store.dart';
import 'services/anti_afk.dart';
import 'services/logger.dart';
import 'services/macro_player.dart';
import 'services/macro_recorder.dart';
import 'services/macro_store.dart';
import 'services/multi_instance.dart';
import 'services/raw_input.dart';
import 'services/recording_indicator.dart';
import 'services/roblox_api.dart';
import 'services/roblox_launcher.dart';
import 'services/roblox_windows.dart';
import 'services/settings_store.dart';

class AppController extends ChangeNotifier {
  AppController({
    AccountStore? store,
    RobloxApi? api,
    RobloxLauncher? launcher,
    MultiInstance? instances,
    RobloxWindows? windows,
    SettingsStore? settingsStore,
    MacroStore? macroStore,
    MacroRecorder? recorder,
    MacroPlayer? player,
    AppLogger? logger,
  }) : _store = store ?? AccountStore(),
       _api = api ?? RobloxApi(null, logger),
       log = logger ?? AppLogger.instance,
       _launcher = launcher ?? RobloxLauncher(),
       _instances = instances ?? MultiInstance(),
       _windows = windows ?? RobloxWindows(),
       _settingsStore = settingsStore ?? SettingsStore(),
       _macroStore = macroStore ?? MacroStore() {
    final input = RawInputListener();
    // Запись и макросы не идут одновременно, поэтому плашка одна на двоих.
    final indicator = RecordingIndicator();
    macroRecorder = (recorder ?? MacroRecorder(_windows, input, indicator))
      ..addListener(notifyListeners);
    macroPlayer = (player ?? MacroPlayer(_windows, input, indicator))
      ..addListener(notifyListeners);
    antiAfk = AntiAfk(
      _windows,
      isBusy: () => macroRecorder.active || macroPlayer.active,
    )..addListener(notifyListeners);
  }

  final AccountStore _store;
  final AppLogger log;
  final RobloxApi _api;
  final RobloxLauncher _launcher;
  final MultiInstance _instances;
  final RobloxWindows _windows;
  final SettingsStore _settingsStore;
  final MacroStore _macroStore;
  late final AntiAfk antiAfk;
  late final MacroRecorder macroRecorder;
  late final MacroPlayer macroPlayer;

  List<Macro> macros = [];

  /// Какой макрос выбран для окна аккаунта.
  final Map<int, MacroChoice> _macroChoices = {};

  List<Account> _accounts = const [];
  List<Account> get accounts => _accounts;
  Future<void> _accountWrites = Future.value();
  final _sessionRevision = <int, Object>{};
  final Set<int> launching = {};
  bool loaded = false;
  bool initializationFailed = false;
  MultiInstanceStatus multiInstance = MultiInstanceStatus.unsupported;
  bool closingRoblox = false;
  AppSettings settings = const AppSettings();

  /// ID процессов Roblox, запущенных клиентом, по аккаунтам.
  final Map<int, int> _running = {};
  Timer? _runningWatch;

  bool get robloxInstalled => _launcher.exePath != null;

  /// Окно Roblox этого аккаунта открыто.
  bool isRunning(Account account) => _running.containsKey(account.userId);

  int? runningPid(Account account) => _running[account.userId];

  bool get anyRunning => _running.isNotEmpty;

  /// Аккаунты с открытым окном Roblox, в порядке списка.
  List<Account> get runningAccounts =>
      accounts.where((a) => _running.containsKey(a.userId)).toList();

  Future<void> init() async {
    initializationFailed = false;
    notifyListeners();
    log.record(LogLevel.info, LogComponent.app, LogEvent.started);
    try {
      multiInstance = _instances.enable();
      _logMultiInstance();
      settings = await _settingsStore.load();
      log.extended = settings.extendedLogging;
      antiAfk.apply(settings.antiAfk);
      macros = await _macroStore.load();
      _accounts = List.unmodifiable(await _store.load());
      for (final account in accounts) {
        _sessionRevision[account.userId] = Object();
      }
      loaded = true;
      log.record(LogLevel.info, LogComponent.app, LogEvent.ready);
    } catch (error) {
      initializationFailed = true;
      log.record(LogLevel.error, LogComponent.app, LogEvent.failed, {
        'exception': DiagnosticSanitizer.exceptionKind(error),
      });
    }
    notifyListeners();
    if (loaded) unawaited(_refreshAvatars());
  }

  void _logMultiInstance() => log.record(
    multiInstance == MultiInstanceStatus.enabled
        ? LogLevel.info
        : LogLevel.warning,
    LogComponent.multiInstance,
    LogEvent.status,
    {'status': multiInstance.name},
  );

  /// Закрывает Roblox, открытый до клиента (например, из автозагрузки),
  /// чтобы заработали несколько окон.
  Future<void> closeOtherClients() async {
    closingRoblox = true;
    notifyListeners();
    try {
      multiInstance = await _instances.closeRobloxAndEnable();
      _logMultiInstance();
    } catch (error) {
      log.record(LogLevel.error, LogComponent.multiInstance, LogEvent.failed, {
        'exception': DiagnosticSanitizer.exceptionKind(error),
      });
      rethrow;
    } finally {
      closingRoblox = false;
      notifyListeners();
    }
  }

  Future<void> updateSettings(AppSettings value) async {
    final loggingChanged = value.extendedLogging != settings.extendedLogging;
    settings = value;
    log.extended = value.extendedLogging;
    antiAfk.apply(value.antiAfk);
    notifyListeners();
    try {
      await _settingsStore.save(value);
      if (loggingChanged) {
        log.record(
          LogLevel.info,
          LogComponent.diagnostics,
          LogEvent.settingsChanged,
          {'extended': value.extendedLogging},
        );
      }
    } catch (error) {
      log.record(LogLevel.error, LogComponent.app, LogEvent.failed, {
        'exception': DiagnosticSanitizer.exceptionKind(error),
      });
      if (loggingChanged) rethrow;
    }
  }

  void recheckRoblox() {
    _launcher.refresh();
    notifyListeners();
  }

  Future<void> _refreshAvatars() async {
    try {
      final urls = await _api.getHeadshots(
        accounts.map((a) => a.userId).toList(),
      );
      if (urls.isEmpty) return;
      await _mutateAccounts(
        () => [for (final a in accounts) a.copyWith(avatarUrl: urls[a.userId])],
      );
    } catch (error) {
      log.record(LogLevel.debug, LogComponent.accounts, LogEvent.failed, {
        'exception': DiagnosticSanitizer.exceptionKind(error),
      });
    }
  }

  /// Сохраняет аккаунт по cookie из окна входа. Если такой аккаунт уже есть,
  /// обновляет его cookie (повторный вход).
  Future<Account> addFromCookie(String cookie, {String? operation}) async {
    final operationId = operation ?? AppLogger.newOperation();
    final user = await _api.getAuthenticatedUser(
      cookie,
      operation: operationId,
    );
    final avatars = await _api
        .getHeadshots([user.id])
        .catchError((_) => <int, String>{});
    final account = Account(
      userId: user.id,
      username: user.name,
      displayName: user.displayName,
      cookie: user.rotatedCookie ?? cookie,
      avatarUrl: avatars[user.id],
    );
    await _mutateAccounts(
      () {
        final index = accounts.indexWhere((a) => a.userId == user.id);
        final next = [...accounts];
        if (index >= 0) {
          next[index] = account;
        } else {
          next.add(account);
        }
        return next;
      },
      afterSave: () {
        final existed = _sessionRevision.containsKey(user.id);
        _sessionRevision[user.id] = Object();
        log.record(
          LogLevel.info,
          LogComponent.accounts,
          existed ? LogEvent.accountUpdated : LogEvent.accountAdded,
          {'account': log.accountAlias(user.id), 'operation': operationId},
        );
      },
    );
    return account;
  }

  /// Ждёт F8 в окне Roblox одного из запущенных аккаунтов и записывает
  /// макрос в нём до следующего F8. Возвращает макрос несохранённым и
  /// аккаунт, в чьём окне он записан; null — запись пустая или отменена.
  Future<({Macro macro, Account? account})?> recordMacro() async {
    if (_running.isEmpty) {
      throw MacroException('Сначала запустите аккаунт на главном экране');
    }
    final recorded = await macroRecorder.record(
      pids: _running.values.toSet(),
      mouseMovement: settings.macros.recordMouseMovement,
    );
    if (recorded == null) return null;
    // После F8 клиент последним получил ввод, поэтому Windows разрешает
    // ему забрать фокус и показать окно сохранения.
    final own = _windows.ownWindow();
    if (own != null) _windows.focus(own);
    final account = accounts
        .where((a) => _running[a.userId] == recorded.pid)
        .firstOrNull;
    return (macro: recorded.macro, account: account);
  }

  void stopRecording() => macroRecorder.stop();

  void cancelRecording() => macroRecorder.cancel();

  Future<void> addMacro(Macro macro, String name) async {
    macros = [...macros, macro.copyWith(name: name)];
    notifyListeners();
    await _macroStore.save(macros);
  }

  Future<void> renameMacro(Macro macro, String name) async {
    macros = [
      for (final m in macros) m.id == macro.id ? m.copyWith(name: name) : m,
    ];
    notifyListeners();
    await _macroStore.save(macros);
  }

  Future<void> deleteMacro(Macro macro) async {
    macros = macros.where((m) => m.id != macro.id).toList();
    _macroChoices.removeWhere((_, c) => c.macroId == macro.id);
    notifyListeners();
    await _macroStore.save(macros);
  }

  MacroChoice macroChoiceFor(Account account) =>
      _macroChoices[account.userId] ?? const MacroChoice();

  void setMacroChoice(Account account, MacroChoice choice) {
    _macroChoices[account.userId] = choice;
    notifyListeners();
  }

  /// Выбранный для окна аккаунта макрос, если он ещё существует.
  Macro? macroFor(Account account) {
    final id = macroChoiceFor(account).macroId;
    return macros.where((m) => m.id == id).firstOrNull;
  }

  /// Запущенные аккаунты, для которых выбран макрос.
  List<Account> get accountsWithMacro =>
      runningAccounts.where((a) => macroFor(a) != null).toList();

  /// Запускает выбранные макросы в окнах аккаунтов. Возвращает аккаунты,
  /// чьи окна не нашлись.
  List<Account> startMacros() {
    final assignments = <MacroAssignment>[];
    for (final account in accountsWithMacro) {
      assignments.add(
        MacroAssignment(
          userId: account.userId,
          pid: _running[account.userId]!,
          macro: macroFor(account)!,
          mode: macroChoiceFor(account).mode,
        ),
      );
    }
    final missing = macroPlayer.start(
      assignments,
      stopOnUserInput: settings.macros.stopOnUserInput,
    );
    return accounts.where((a) => missing.contains(a.userId)).toList();
  }

  void stopMacros() => macroPlayer.stop();

  Future<void> remove(Account account) async {
    await _mutateAccounts(
      () => accounts.where((a) => a.userId != account.userId).toList(),
      afterSave: () {
        _sessionRevision.remove(account.userId);
        log.record(
          LogLevel.info,
          LogComponent.accounts,
          LogEvent.accountRemoved,
          {'account': log.accountAlias(account.userId)},
        );
      },
    );
  }

  /// Запускает Roblox под аккаунтом. Если окно этого аккаунта уже открыто
  /// или запускается, бросает [AlreadyRunningException].
  Future<void> launch(
    Account account, {
    int? placeId,
    String? operation,
  }) async {
    if (isRunning(account) || launching.contains(account.userId)) {
      throw AlreadyRunningException();
    }
    final id = account.userId;
    final operationId = operation ?? AppLogger.newOperation();
    final fields = {'account': log.accountAlias(id), 'operation': operationId};
    final revision = _sessionRevision[id];
    Account current() {
      final saved = accounts.where((item) => item.userId == id).firstOrNull;
      if (saved == null || _sessionRevision[id] != revision) {
        throw const AccountSessionChangedException();
      }
      return saved;
    }

    launching.add(id);
    notifyListeners();
    log.record(
      LogLevel.info,
      LogComponent.launcher,
      LogEvent.launchStarted,
      fields,
    );
    try {
      final AuthTicket ticket;
      try {
        ticket = await _api.getAuthTicket(
          current().cookie,
          accountId: id,
          operation: operationId,
          beforeRetry: current,
          onCookieRotated: (cookie) async {
            await _mutateAccounts(() {
              final saved = current();
              return _replaceAccount(saved.copyWith(cookie: cookie));
            });
            log.record(
              LogLevel.info,
              LogComponent.accounts,
              LogEvent.cookieRotated,
              fields,
            );
          },
        );
      } on RobloxAuthException {
        await _mutateAccounts(() {
          final saved = current();
          return saved.needsRelogin
              ? null
              : _replaceAccount(saved.copyWith(needsRelogin: true));
        });
        rethrow;
      }
      await _mutateAccounts(() {
        final saved = current();
        return saved.needsRelogin
            ? _replaceAccount(saved.copyWith(needsRelogin: false))
            : null;
      });
      current();
      final pid = await _launcher.launch(
        ticket: ticket.ticket,
        placeId: placeId,
      );
      _running[id] = pid;
      log.record(
        LogLevel.info,
        LogComponent.launcher,
        LogEvent.launchSucceeded,
        fields,
      );
      _runningWatch ??= Timer.periodic(
        const Duration(seconds: 5),
        (_) => _checkRunning(),
      );
    } on AccountSessionChangedException {
      log.record(
        LogLevel.warning,
        LogComponent.launcher,
        LogEvent.sessionChanged,
        fields,
      );
      rethrow;
    } on RobloxApiException {
      rethrow; // The API recorded the failure and operation ID.
    } catch (error) {
      log.record(LogLevel.error, LogComponent.launcher, LogEvent.failed, {
        ...fields,
        'exception': DiagnosticSanitizer.exceptionKind(error),
      });
      rethrow;
    } finally {
      launching.remove(id);
      notifyListeners();
    }
  }

  /// Запускает аккаунты по очереди: пауза нужна, чтобы окна успели
  /// стартовать и не мешали друг другу. Ошибки по отдельным аккаунтам
  /// собираются и возвращаются, остальные аккаунты всё равно запускаются.
  Future<Map<Account, Object>> launchMany(
    List<Account> list, {
    int? placeId,
  }) async {
    final errors = <Account, Object>{};
    for (var i = 0; i < list.length; i++) {
      if (i > 0) await Future<void>.delayed(const Duration(seconds: 2));
      try {
        await launch(list[i], placeId: placeId);
      } catch (e) {
        errors[list[i]] = e;
      }
    }
    return errors;
  }

  /// Убирает отметку «в игре» у аккаунтов, чьи окна Roblox закрыли.
  void _checkRunning() {
    final alive = _windows.robloxPids().toSet();
    final before = _running.length;
    _running.removeWhere((_, pid) => !alive.contains(pid));
    if (_running.isEmpty) {
      _runningWatch?.cancel();
      _runningWatch = null;
    }
    if (_running.length != before) notifyListeners();
  }

  List<Account> _replaceAccount(Account account) => [
    for (final item in accounts) item.userId == account.userId ? account : item,
  ];

  Future<void> _mutateAccounts(
    List<Account>? Function() change, {
    void Function()? afterSave,
  }) {
    final update = _accountWrites.then((_) async {
      final next = change();
      if (next == null) return;
      try {
        await _store.save(next);
      } catch (error) {
        log.record(LogLevel.error, LogComponent.accounts, LogEvent.failed, {
          'exception': DiagnosticSanitizer.exceptionKind(error),
        });
        throw const AccountStorageException();
      }
      _accounts = List.unmodifiable(next);
      afterSave?.call();
      notifyListeners();
    });
    _accountWrites = update.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return update;
  }

  @override
  void dispose() {
    _runningWatch?.cancel();
    macroRecorder.removeListener(notifyListeners);
    macroPlayer.removeListener(notifyListeners);
    antiAfk.dispose();
    super.dispose();
  }
}

class AccountSessionChangedException implements Exception {
  const AccountSessionChangedException();

  @override
  String toString() =>
      'Аккаунт изменился во время запуска. Выберите его снова.';
}

class AccountStorageException implements Exception {
  const AccountStorageException();

  @override
  String toString() => 'Не удалось сохранить аккаунты в защищённом хранилище.';
}

/// Выбор макроса для окна аккаунта.
class MacroChoice {
  const MacroChoice({this.macroId, this.mode = MacroPlayMode.loop});

  final String? macroId;
  final MacroPlayMode mode;
}
