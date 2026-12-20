import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:logging/logging.dart';

/// Applies the host warning and capture policies to a measured provider context.
class ContextMonitor implements Reconfigurable {
  int reserveTokens;
  int warningThreshold;

  new({this.reserveTokens = 20000, this.warningThreshold = 80});

  @override
  Set<String> get watchKeys => const {'context.*'};

  @override
  void reconfigure(ConfigDelta delta) {
    reserveTokens = delta.current.context.reserveTokens;
    warningThreshold = delta.current.context.warningThreshold;
    Logger('ContextMonitor').info('Context policy reloaded');
  }

  bool shouldWarn(SessionContextTelemetry telemetry) => (telemetry.usagePercent ?? 0) >= warningThreshold;

  bool withinReserve(SessionContextTelemetry telemetry) =>
      telemetry.usagePercent != null && telemetry.usedTokens! > telemetry.contextWindowTokens! - reserveTokens;
}
