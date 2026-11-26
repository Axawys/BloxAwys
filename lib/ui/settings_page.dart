import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../models/settings.dart';
import '../services/app_updater.dart';
import '../services/diagnostics.dart';
import '../services/logger.dart';
import 'theme.dart';

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key, required this.controller, this.updater});

  final AppController controller;
  final AppUpdater? updater;

  static Future<void> open(BuildContext context, AppController controller) {
    return Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => SettingsPage(controller: controller)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Настройки')),
      body: ListenableBuilder(
        listenable: controller,
        builder: (context, _) => ListView(
          padding: const EdgeInsets.only(bottom: 16),
          children: [
            _UpdateTile(updater: updater),
            const Divider(height: 32),
            _AppearanceSection(controller: controller),
            const Divider(height: 32),
            _AntiAfkSection(controller: controller),
            const Divider(height: 32),
            _MacrosSection(controller: controller),
            const Divider(height: 32),
            _DiagnosticsSection(controller: controller),
          ],
        ),
      ),
    );
  }
}

class _UpdateTile extends StatefulWidget {
  const _UpdateTile({this.updater});

  final AppUpdater? updater;

  @override
  State<_UpdateTile> createState() => _UpdateTileState();
}

class _UpdateTileState extends State<_UpdateTile>
    with AutomaticKeepAliveClientMixin<_UpdateTile> {
  late final _updater = widget.updater ?? AppUpdater();
  late final _version = Diagnostics.appVersion();
  AppUpdate? _available;
  bool _checking = false;
  bool _installing = false;
  double? _progress;
  String? _status;

  @override
  bool get wantKeepAlive => true;

  Future<void> _check(String version) async {
    if (_checking || _installing) return;
    setState(() {
      _checking = true;
      _status = 'Проверяем релизы GitHub…';
    });
    try {
      final update = await _updater.check(version);
      if (!mounted) return;
      setState(() {
        _available = update;
        _status = update == null ? 'Установлена последняя версия.' : null;
      });
    } catch (error) {
      if (mounted) setState(() => _status = _errorMessage(error));
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _install(AppUpdate update) async {
    if (_installing) return;
    setState(() {
      _installing = true;
      _progress = 0;
      _status = 'Загружаем установщик…';
    });
    try {
      await _updater.install(
        update,
        onProgress: (progress) {
          if (!mounted ||
              (progress * 100).floor() == ((_progress ?? 0) * 100).floor()) {
            return;
          }
          setState(() {
            _progress = progress;
            if (progress == 1) _status = 'Проверяем и запускаем установщик…';
          });
        },
      );
      if (mounted) setState(() => _status = 'Установщик запущен.');
    } catch (error) {
      if (mounted) {
        setState(() => _status = _errorMessage(error, installing: true));
      }
    } finally {
      if (mounted) setState(() => _installing = false);
    }
  }

  String _errorMessage(Object error, {bool installing = false}) =>
      switch (error) {
        AppUpdateException() => error.message,
        TimeoutException() => 'GitHub не ответил вовремя. Попробуйте ещё раз.',
        _ when installing =>
          'Не удалось скачать или открыть установщик. Попробуйте ещё раз.',
        _ =>
          'Не удалось проверить обновления. Проверьте подключение к интернету.',
      };

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final theme = Theme.of(context);
    final update = _available;
    return PopScope(
      canPop: !_installing,
      child: FutureBuilder(
        future: _version,
        builder: (context, snapshot) {
          final version = snapshot.data;
          return ListTile(
            title: Wrap(
              spacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                const Text('BloxAwys'),
                Text(
                  version == null || version == 'unknown' ? '—' : version,
                  style: update == null
                      ? null
                      : TextStyle(color: theme.colorScheme.error),
                ),
                if (update != null) ...[
                  const Text('→'),
                  Text(
                    update.version,
                    style: TextStyle(color: AppColors.of(context).success),
                  ),
                ],
              ],
            ),
            subtitle: _status == null ? null : Text(_status!),
            trailing: _checking || _installing
                ? SizedBox.square(
                    dimension: 22,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.5,
                      value: _installing && _progress != 1 ? _progress : null,
                    ),
                  )
                : update == null
                ? TextButton(
                    onPressed:
                        Platform.isWindows &&
                            version != null &&
                            version != 'unknown'
                        ? () => _check(version)
                        : null,
                    child: const Text('Проверить обновления'),
                  )
                : FilledButton.tonal(
                    onPressed: () => _install(update),
                    child: Text(
                      'Установить обновление (${(update.size / 1000000).toStringAsFixed(1).replaceAll('.', ',')} МБ)',
                    ),
                  ),
          );
        },
      ),
    );
  }
}

class _DiagnosticsSection extends StatefulWidget {
  const _DiagnosticsSection({required this.controller});

  final AppController controller;

  @override
  State<_DiagnosticsSection> createState() => _DiagnosticsSectionState();
}

class _DiagnosticsSectionState extends State<_DiagnosticsSection> {
  late final _diagnostics = Diagnostics(widget.controller.log);
  late Future<int> _size;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _size = _diagnostics.log.size();
  }

  void _snack(String message) =>
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));

  Future<void> _run(Future<void> Function() action, String failure) async {
    setState(() => _busy = true);
    try {
      await action();
    } catch (error) {
      _diagnostics.log.record(
        LogLevel.error,
        LogComponent.diagnostics,
        LogEvent.failed,
        {'exception': DiagnosticSanitizer.exceptionKind(error)},
      );
      if (mounted) _snack(failure);
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _size = _diagnostics.log.size();
        });
      }
    }
  }

  Future<void> _export() async {
    final file = await _diagnostics.export();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: const Text('Диагностический отчёт сохранён в папке загрузок.'),
        action: SnackBarAction(
          label: 'Показать ZIP',
          onPressed: () => _run(
            () => _diagnostics.revealReport(file),
            'Не удалось показать архив в Проводнике.',
          ),
        ),
      ),
    );
  }

  Future<void> _clear() async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Очистить логи?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Очистить'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;
    await _run(_diagnostics.log.clear, 'Не удалось очистить логи.');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final controller = widget.controller;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
          child: Text(
            'Диагностика',
            style: theme.textTheme.labelLarge?.copyWith(
              color: theme.colorScheme.primary,
            ),
          ),
        ),
        FutureBuilder(
          future: _size,
          builder: (context, size) => ListTile(
            title: Text(
              size.hasData
                  ? 'Размер логов: ${(size.data! / 1024).toStringAsFixed(1)} КиБ'
                        '${_diagnostics.log.writeFailed ? '\nНе удалось записать часть логов' : ''}'
                  : size.hasError
                  ? 'Размер логов недоступен'
                  : 'Подсчёт размера логов…',
            ),
            trailing: IconButton(
              tooltip: 'Обновить размер логов',
              onPressed: _busy
                  ? null
                  : () => setState(() => _size = _diagnostics.log.size()),
              icon: const Icon(Icons.refresh),
            ),
          ),
        ),
        SwitchListTile(
          title: const Text('Расширенное логирование'),
          value: controller.settings.extendedLogging,
          onChanged: _busy || !controller.loaded
              ? null
              : (value) => _run(
                  () => controller.updateSettings(
                    controller.settings.copyWith(extendedLogging: value),
                  ),
                  'Не удалось сохранить настройку логирования.',
                ),
        ),
        ListTile(
          leading: const Icon(Icons.folder_open_outlined),
          title: const Text('Открыть папку с логами'),
          onTap: _busy
              ? null
              : () => _run(
                  _diagnostics.openLogDirectory,
                  'Не удалось открыть папку с логами.',
                ),
        ),
        ListTile(
          leading: const Icon(Icons.archive_outlined),
          title: const Text('Экспорт диагностического отчёта'),
          subtitle: const Text('Сохранить ZIP в папке загрузок'),
          onTap: _busy
              ? null
              : () => _run(_export, 'Не удалось сохранить ZIP-отчёт.'),
        ),
        ListTile(
          leading: const Icon(Icons.delete_outline),
          title: const Text('Очистить логи'),
          onTap: _busy ? null : _clear,
        ),
        if (_busy) const LinearProgressIndicator(minHeight: 2),
      ],
    );
  }
}

class _AppearanceSection extends StatelessWidget {
  const _AppearanceSection({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
          child: Text(
            'Оформление',
            style: theme.textTheme.labelLarge?.copyWith(
              color: theme.colorScheme.primary,
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: SegmentedButton<AppTheme>(
            segments: const [
              ButtonSegment(
                value: AppTheme.system,
                icon: Icon(Icons.brightness_auto_outlined),
                label: Text('Как в системе'),
              ),
              ButtonSegment(
                value: AppTheme.light,
                icon: Icon(Icons.light_mode_outlined),
                label: Text('Светлая'),
              ),
              ButtonSegment(
                value: AppTheme.dark,
                icon: Icon(Icons.dark_mode_outlined),
                label: Text('Тёмная'),
              ),
            ],
            selected: {controller.settings.theme},
            showSelectedIcon: false,
            onSelectionChanged: (v) => controller.updateSettings(
              controller.settings.copyWith(theme: v.first),
            ),
          ),
        ),
        if (Platform.isWindows)
          SwitchListTile(
            title: const Text('Показывать метрики Roblox'),
            subtitle: const Text('ЦП, ОЗУ и количество окон на главном экране'),
            value: controller.settings.showRobloxMetrics,
            onChanged: controller.loaded
                ? (value) => controller.updateSettings(
                    controller.settings.copyWith(showRobloxMetrics: value),
                  )
                : null,
          ),
      ],
    );
  }
}

class _AntiAfkSection extends StatelessWidget {
  const _AntiAfkSection({required this.controller});

  final AppController controller;

  AntiAfkSettings get _s => controller.settings.antiAfk;

  void _change(AntiAfkSettings value) =>
      controller.updateSettings(controller.settings.copyWith(antiAfk: value));

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final supported = controller.antiAfk.supported;
    final enabled = _s.enabled && supported;

    Widget header(String text) => Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
      child: Text(
        text,
        style: theme.textTheme.labelLarge?.copyWith(color: scheme.primary),
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        header('Анти-AFK'),
        SwitchListTile(
          title: const Text('Не отключать за бездействие'),
          subtitle: Text(
            supported
                ? 'Roblox отключает игрока через 20 минут без действий. '
                      'Анти-AFK время от времени нажимает клавиши в окнах Roblox.'
                : 'Работает только в Windows.',
          ),
          value: enabled,
          onChanged: supported ? (v) => _change(_s.copyWith(enabled: v)) : null,
        ),
        if (enabled) ...[
          header('Что нажимать'),
          RadioGroup<AntiAfkAction>(
            groupValue: _s.action,
            onChanged: (v) {
              if (v != null) _change(_s.copyWith(action: v));
            },
            child: const Column(
              children: [
                RadioListTile(
                  value: AntiAfkAction.camera,
                  title: Text('Камера'),
                  subtitle: Text(
                    'Стрелки влево и вправо. Персонаж стоит на месте.',
                  ),
                ),
                RadioListTile(
                  value: AntiAfkAction.strafe,
                  title: Text('Шаг в сторону'),
                  subtitle: Text(
                    'A и D. Помогает в играх, которые проверяют, двигается ли '
                    'персонаж, но может сдвинуть его с места.',
                  ),
                ),
                RadioListTile(
                  value: AntiAfkAction.jump,
                  title: Text('Прыжок'),
                  subtitle: Text(
                    'Пробел. Может поднять персонажа с сиденья или прервать '
                    'действие.',
                  ),
                ),
              ],
            ),
          ),
          header('Как часто'),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: SegmentedButton<int>(
              segments: [
                for (final m in AntiAfkSettings.intervals)
                  ButtonSegment(value: m, label: Text('$m мин')),
              ],
              selected: {_s.intervalMinutes},
              showSelectedIcon: false,
              onSelectionChanged: (v) =>
                  _change(_s.copyWith(intervalMinutes: v.first)),
            ),
          ),
          SwitchListTile(
            title: const Text('Не мешать, когда я за компьютером'),
            subtitle: const Text(
              'Если вы пользовались мышью или клавиатурой последние 30 секунд, '
              'нажатие откладывается.',
            ),
            value: _s.respectUserActivity,
            onChanged: (v) => _change(_s.copyWith(respectUserActivity: v)),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Text(
              'Windows передаёт нажатия только активному окну, поэтому каждое '
              'окно Roblox на мгновение становится активным, а потом фокус '
              'возвращается обратно. Свёрнутые окна разворачиваются на время '
              'нажатия и сворачиваются снова.',
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.outline),
            ),
          ),
        ],
      ],
    );
  }
}

class _MacrosSection extends StatelessWidget {
  const _MacrosSection({required this.controller});

  final AppController controller;

  MacroSettings get _s => controller.settings.macros;

  void _change(MacroSettings value) =>
      controller.updateSettings(controller.settings.copyWith(macros: value));

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final supported = controller.antiAfk.supported;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
          child: Text(
            'Макросы',
            style: theme.textTheme.labelLarge?.copyWith(color: scheme.primary),
          ),
        ),
        SwitchListTile(
          title: const Text('Включить макросы'),
          subtitle: Text(
            supported
                ? 'Запись клавиатуры и мыши в окне Roblox и повтор. У '
                      'запущенных аккаунтов появится выбор макроса, а внизу '
                      'главного экрана — панель макросов.'
                : 'Работает только в Windows.',
          ),
          value: _s.enabled,
          onChanged: (v) => _change(_s.copyWith(enabled: v)),
        ),
        if (_s.enabled) ...[
          SwitchListTile(
            title: const Text('Записывать движения мыши'),
            subtitle: const Text(
              'Нужно для поворота камеры. Без этого записываются только '
              'клавиши, клики и колесо.',
            ),
            value: _s.recordMouseMovement,
            onChanged: (v) => _change(_s.copyWith(recordMouseMovement: v)),
          ),
          SwitchListTile(
            title: const Text('Останавливать, если я взялся за мышь'),
            subtitle: const Text(
              'Макросы остановятся, как только вы нажмёте клавишу, кнопку '
              'мыши или сдвинете её. F8 останавливает всегда.',
            ),
            value: _s.stopOnUserInput,
            onChanged: (v) => _change(_s.copyWith(stopOnUserInput: v)),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Text(
              'Многие игры запрещают макросы своими правилами и могут '
              'заблокировать за них аккаунт. Это решает игра, а не BloxAwys.',
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.outline),
            ),
          ),
        ],
      ],
    );
  }
}
