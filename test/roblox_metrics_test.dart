import 'dart:io';

import 'package:bloxawys/models/settings.dart';
import 'package:bloxawys/services/roblox_metrics.dart';
import 'package:flutter_test/flutter_test.dart';

const _gib = 1024 * 1024 * 1024;

ResourceCounters _sample({
  int idle = 1000,
  int total = 2000,
  int available = 8 * _gib,
  int? windowCpu,
  int startedAt = 10,
}) => (
  idleTicks: idle,
  totalTicks: total,
  availableBytes: available,
  totalBytes: 16 * _gib,
  windows: {
    if (windowCpu != null)
      42: (startedAt: startedAt, cpuTicks: windowCpu, memoryBytes: _gib),
  },
);

void main() {
  test('computes system headroom and per-window consumption from deltas', () {
    final metrics = RobloxMetrics.compare(
      _sample(windowCpu: 100),
      _sample(idle: 1500, total: 3000, windowCpu: 180),
    );
    expect(metrics.freeCpuPercent, 50);
    expect(metrics.availableBytes, 8 * _gib);
    expect(metrics.totalBytes, 16 * _gib);
    expect(metrics.windows[42], (cpuPercent: 8.0, memoryBytes: _gib));
    expect(metrics.averageWindow, metrics.windows[42]);
    expect(metrics.runningWindows, 1);
    expect(metrics.windowCapacity, 4);
  });

  test('uses the tighter RAM budget and keeps system reserves', () {
    final previous = _sample(windowCpu: 100);
    expect(
      RobloxMetrics.compare(
        previous,
        _sample(idle: 1800, total: 3000, windowCpu: 130, available: 4 * _gib),
      ).windowCapacity,
      2,
    );
    expect(
      RobloxMetrics.compare(
        previous,
        _sample(idle: 1800, total: 3000, windowCpu: 130, available: _gib),
      ).windowCapacity,
      1,
    );
    expect(
      RobloxMetrics.compare(
        previous,
        _sample(idle: 1050, total: 3000, windowCpu: 130),
      ).windowCapacity,
      1,
    );
  });

  test(
    'waits for valid measurements and ignores stale counters after PID reuse',
    () {
      final previous = _sample(windowCpu: 100);
      final first = RobloxMetrics.compare(null, previous);
      expect(first.freeCpuPercent, isNull);
      expect(first.windows[42]?.memoryBytes, _gib);
      expect(first.runningWindows, 1);
      expect(first.windowCapacity, isNull);
      final reused = RobloxMetrics.compare(
        previous,
        _sample(idle: 1500, total: 3000, windowCpu: 180, startedAt: 20),
      );
      expect(reused.windows[42]?.cpuPercent, isNull);
      expect(reused.windowCapacity, isNull);
      final closed = RobloxMetrics.compare(
        previous,
        _sample(idle: 1500, total: 3000),
      );
      expect(closed.windows, isEmpty);
      expect(closed.runningWindows, 0);
      expect(closed.windowCapacity, isNull);
    },
  );

  test('metrics are enabled by default and an explicit opt-out persists', () {
    final settings = AppSettings.fromJson({});
    expect(settings.showRobloxMetrics, isTrue);
    final disabled = settings.copyWith(showRobloxMetrics: false);
    final restored = AppSettings.fromJson(disabled.toJson());
    expect(restored.showRobloxMetrics, isFalse);
    expect(restored.copyWith(theme: AppTheme.dark).showRobloxMetrics, isFalse);
  });

  test('reads real system and process counters on Windows', () {
    final snapshot = readRobloxResourceCounters(windowPids: [pid]);
    expect(snapshot.totalBytes, greaterThan(0));
    expect(snapshot.availableBytes, inInclusiveRange(0, snapshot.totalBytes!));
    final process = snapshot.windows[pid]!;
    expect(process.memoryBytes, greaterThan(0));
    if (snapshot.totalTicks != null) {
      expect(snapshot.idleTicks, inInclusiveRange(0, snapshot.totalTicks!));
      expect(process.startedAt, greaterThan(0));
      expect(process.cpuTicks, greaterThanOrEqualTo(0));
    }
  }, skip: !Platform.isWindows);
}
