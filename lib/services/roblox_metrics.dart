import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

import 'roblox_windows.dart';
import 'win32.dart' as win;

typedef WindowUsage = ({double? cpuPercent, int? memoryBytes});
typedef WindowCounters = ({int? startedAt, int? cpuTicks, int? memoryBytes});
typedef ResourceCounters = ({
  int? idleTicks,
  int? totalTicks,
  int? availableBytes,
  int? totalBytes,
  Map<int, WindowCounters> windows,
});

class RobloxMetrics {
  const RobloxMetrics._({
    required this.freeCpuPercent,
    required this.availableBytes,
    required this.totalBytes,
    required this.windows,
    required this.averageWindow,
    required this.windowCapacity,
  });

  final double? freeCpuPercent;
  final int? availableBytes;
  final int? totalBytes;
  final Map<int, WindowUsage> windows;
  final WindowUsage averageWindow;
  int get runningWindows => windows.length;

  /// Current windows plus the number that fits in the remaining budget.
  final int? windowCapacity;

  factory RobloxMetrics.compare(
    ResourceCounters? previous,
    ResourceCounters current,
  ) {
    final totalDelta = _delta(previous?.totalTicks, current.totalTicks);
    final idleDelta = _delta(previous?.idleTicks, current.idleTicks);
    final freeCpu = _percent(idleDelta, totalDelta);
    final usage = <int, WindowUsage>{};
    for (final MapEntry(key: pid, value: counters) in current.windows.entries) {
      final before = previous?.windows[pid];
      final sameProcess =
          counters.startedAt != null && counters.startedAt == before?.startedAt;
      usage[pid] = (
        cpuPercent: sameProcess
            ? _percent(_delta(before?.cpuTicks, counters.cpuTicks), totalDelta)
            : null,
        memoryBytes: counters.memoryBytes,
      );
    }
    final cpu = usage.values.map((item) => item.cpuPercent).whereType<double>();
    final memory = usage.values
        .map((item) => item.memoryBytes)
        .whereType<int>();
    final totalRam = current.totalBytes;
    final freeRam = current.availableBytes;
    int? capacity;
    if (freeCpu != null &&
        totalRam != null &&
        freeRam != null &&
        usage.isNotEmpty &&
        cpu.length == usage.length &&
        memory.length == usage.length) {
      final ramReserve = math.max(1024 * 1024 * 1024, totalRam * 0.15);
      final windowRam = math.max(1, memory.reduce(math.max) * 1.25);
      final windowCpu = math.max(1.0, cpu.reduce(math.max) * 1.25);
      capacity =
          usage.length +
          math.max(
            0,
            math.min(
              ((freeRam - ramReserve) / windowRam).floor(),
              ((freeCpu - 20) / windowCpu).floor(),
            ),
          );
    }
    return RobloxMetrics._(
      freeCpuPercent: freeCpu,
      availableBytes: freeRam,
      totalBytes: totalRam,
      windows: Map.unmodifiable(usage),
      averageWindow: (
        cpuPercent: cpu.isEmpty
            ? null
            : cpu.reduce((a, b) => a + b) / cpu.length,
        memoryBytes: memory.isEmpty
            ? null
            : memory.reduce((a, b) => a + b) ~/ memory.length,
      ),
      windowCapacity: capacity,
    );
  }

  static int? _delta(int? before, int? after) =>
      before != null && after != null && after >= before
      ? after - before
      : null;

  static double? _percent(int? value, int? total) =>
      value != null && total != null && total > 0
      ? (100 * value / total).clamp(0.0, 100.0)
      : null;
}

class RobloxMetricsMonitor extends ValueNotifier<RobloxMetrics?> {
  RobloxMetricsMonitor() : super(null);

  Timer? _timer;
  ResourceCounters? _previous;
  bool _sampling = false;

  void setActive(bool active) {
    if (active == (_timer != null)) return;
    if (!active) {
      _timer?.cancel();
      _timer = null;
      _previous = null;
      return;
    }
    final timer = Timer.periodic(const Duration(seconds: 3), _sample);
    _timer = timer;
    unawaited(_sample(timer));
  }

  Future<void> _sample(Timer timer) async {
    if (_sampling) return;
    _sampling = true;
    try {
      final current = await Isolate.run(readRobloxResourceCounters);
      if (_timer != timer) return;
      value = RobloxMetrics.compare(_previous, current);
      _previous = current;
    } catch (_) {
      if (_timer == timer) {
        _previous = null;
        value = null;
      }
    } finally {
      _sampling = false;
    }
  }

  @override
  void dispose() {
    setActive(false);
    super.dispose();
  }
}

ResourceCounters readRobloxResourceCounters({Iterable<int>? windowPids}) {
  if (!Platform.isWindows) {
    return (
      idleTicks: null,
      totalTicks: null,
      availableBytes: null,
      totalBytes: null,
      windows: const {},
    );
  }
  return using((arena) {
    final times = arena<_FileTime>(4);
    final memory = arena<_MemoryStatus>();
    memory.ref.length = sizeOf<_MemoryStatus>();
    final hasMemory = _globalMemoryStatus(memory) != 0;

    // GetSystemTimes counts only the primary group on systems with multiple
    // processor groups. Hide CPU readings there rather than mix denominators.
    final hasCpu =
        _processorGroupCount() == 1 &&
        _systemTimes(times, times + 1, times + 2) != 0;
    final idleTicks = hasCpu ? times[0].ticks : null;
    final totalTicks = hasCpu ? times[1].ticks + times[2].ticks : null;
    final counters = arena<_ProcessMemory>();
    final size = sizeOf<_ProcessMemory>();
    final windows = <int, WindowCounters>{};
    for (final pid in windowPids ?? RobloxWindows().windowPids()) {
      const queryLimitedInformation = 0x1000;
      final process = win.openProcess(queryLimitedInformation, 0, pid);
      if (process == nullptr) {
        windows[pid] = (startedAt: null, cpuTicks: null, memoryBytes: null);
        continue;
      }
      try {
        final timed =
            hasCpu &&
            _processTimes(process, times, times + 1, times + 2, times + 3) != 0;
        counters.ref.length = size;
        final measured = _processMemory(process, counters, size) != 0;
        windows[pid] = (
          startedAt: timed ? times[0].ticks : null,
          cpuTicks: timed ? times[2].ticks + times[3].ticks : null,
          memoryBytes: measured && counters.ref.workingSetBytes > 0
              ? counters.ref.workingSetBytes
              : null,
        );
      } finally {
        win.closeHandle(process);
      }
    }
    return (
      idleTicks: idleTicks,
      totalTicks: totalTicks,
      availableBytes: hasMemory ? memory.ref.availablePhys : null,
      totalBytes: hasMemory ? memory.ref.totalPhys : null,
      windows: windows,
    );
  });
}

final _kernel32 = DynamicLibrary.open('kernel32.dll');
final _processorGroupCount = _kernel32
    .lookupFunction<Uint16 Function(), int Function()>(
      'GetActiveProcessorGroupCount',
    );
final _systemTimes = _kernel32
    .lookupFunction<
      Int32 Function(
        Pointer<_FileTime>,
        Pointer<_FileTime>,
        Pointer<_FileTime>,
      ),
      int Function(Pointer<_FileTime>, Pointer<_FileTime>, Pointer<_FileTime>)
    >('GetSystemTimes');
final _processTimes = _kernel32
    .lookupFunction<
      Int32 Function(
        Pointer<Void>,
        Pointer<_FileTime>,
        Pointer<_FileTime>,
        Pointer<_FileTime>,
        Pointer<_FileTime>,
      ),
      int Function(
        Pointer<Void>,
        Pointer<_FileTime>,
        Pointer<_FileTime>,
        Pointer<_FileTime>,
        Pointer<_FileTime>,
      )
    >('GetProcessTimes');
final _globalMemoryStatus = _kernel32
    .lookupFunction<
      Int32 Function(Pointer<_MemoryStatus>),
      int Function(Pointer<_MemoryStatus>)
    >('GlobalMemoryStatusEx');
final _processMemory = _kernel32
    .lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<_ProcessMemory>, Uint32),
      int Function(Pointer<Void>, Pointer<_ProcessMemory>, int)
    >('K32GetProcessMemoryInfo');

final class _FileTime extends Struct {
  @Uint32()
  external int low;
  @Uint32()
  external int high;
  int get ticks => (high << 32) | low;
}

final class _MemoryStatus extends Struct {
  @Uint32()
  external int length;
  @Uint32()
  external int memoryLoad;
  @Uint64()
  external int totalPhys;
  @Uint64()
  external int availablePhys;
  @Array(5)
  external Array<Uint64> otherSizes;
}

final class _ProcessMemory extends Struct {
  @Uint32()
  external int length;
  @Uint32()
  external int pageFaultCount;
  @UintPtr()
  external int peakWorkingSetBytes;
  @UintPtr()
  external int workingSetBytes;
  @Array(6)
  external Array<UintPtr> otherSizes;
}
