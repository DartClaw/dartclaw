import 'session_maintenance_config.dart';
import 'session_scope_config.dart';

/// Configuration for the session subsystem.
class SessionConfig {
  /// Local hour at which main, channel and cron sessions are archived and
  /// restarted under the same key. Negative disables the daily reset.
  int get resetHour => configuredResetHour ?? 4;

  /// An explicitly configured hour also applies to shared team threads.
  bool get explicitResetHour => configuredResetHour != null;

  /// The operator's setting, or null when the default applies.
  final int? configuredResetHour;

  /// idleTimeoutMinutes.
  final int idleTimeoutMinutes;

  /// scopeConfig.
  final SessionScopeConfig scopeConfig;

  /// maintenanceConfig.
  final SessionMaintenanceConfig maintenanceConfig;

  /// Whole days an eligible idle conversation remains active before settling.
  ///
  /// Zero disables automatic settling.
  final int autoSettleIdleDays;

  /// Creates a [SessionConfig] value.
  const new({
    int? resetHour,
    this.idleTimeoutMinutes = 0,
    this.scopeConfig = const SessionScopeConfig.defaults(),
    this.maintenanceConfig = const SessionMaintenanceConfig.defaults(),
    this.autoSettleIdleDays = 0,
  }) : configuredResetHour = resetHour;

  /// Default configuration.
  const new defaults() : this();

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SessionConfig &&
          configuredResetHour == other.configuredResetHour &&
          idleTimeoutMinutes == other.idleTimeoutMinutes &&
          autoSettleIdleDays == other.autoSettleIdleDays &&
          scopeConfig == other.scopeConfig &&
          maintenanceConfig == other.maintenanceConfig;

  @override
  int get hashCode =>
      Object.hash(resetHour, explicitResetHour, idleTimeoutMinutes, autoSettleIdleDays, scopeConfig, maintenanceConfig);
}
