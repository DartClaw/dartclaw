/// Configuration for associating channel threads with tasks.
class ThreadBindingFeatureConfig {
  /// Enables task notification threads and supplies the bound task ID to the channel agent on replies.
  final bool enabled;

  /// How many minutes of inactivity before a thread binding is removed.
  ///
  /// Defaults to 60 minutes (1 hour). The idle-timeout sweep runs every
  /// 5 minutes so actual removal may lag by up to 5 minutes.
  final int idleTimeoutMinutes;

  /// Creates a thread binding feature config.
  const new({this.enabled = false, this.idleTimeoutMinutes = 60});

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ThreadBindingFeatureConfig && enabled == other.enabled && idleTimeoutMinutes == other.idleTimeoutMinutes;

  @override
  int get hashCode => Object.hash(enabled, idleTimeoutMinutes);

  /// Parses from a YAML map. Returns defaults when [yaml] is `null` or empty.
  factory fromYaml(Map<String, dynamic>? yaml) {
    if (yaml == null) return const ThreadBindingFeatureConfig();
    final timeoutRaw = yaml['idle_timeout_minutes'];
    final timeoutMinutes = timeoutRaw is int ? timeoutRaw : 60;
    return ThreadBindingFeatureConfig(enabled: yaml['enabled'] == true, idleTimeoutMinutes: timeoutMinutes);
  }

  /// Serializes to a JSON map.
  Map<String, dynamic> toJson() => {'enabled': enabled, 'idleTimeoutMinutes': idleTimeoutMinutes};
}

/// Configuration for the `features:` top-level config namespace.
///
/// Groups optional feature flags that can be enabled independently.
class FeaturesConfig {
  /// Thread binding feature configuration.
  final ThreadBindingFeatureConfig threadBinding;

  /// Creates a features config.
  const new({this.threadBinding = const ThreadBindingFeatureConfig()});

  @override
  bool operator ==(Object other) =>
      identical(this, other) || other is FeaturesConfig && threadBinding == other.threadBinding;

  @override
  int get hashCode => threadBinding.hashCode;

  /// Parses from a YAML map. Returns defaults when [yaml] is `null` or empty.
  factory fromYaml(Map<String, dynamic>? yaml) {
    if (yaml == null) return const FeaturesConfig();
    final threadBindingRaw = yaml['thread_binding'];
    final threadBinding = threadBindingRaw is Map
        ? ThreadBindingFeatureConfig.fromYaml(Map<String, dynamic>.from(threadBindingRaw))
        : const ThreadBindingFeatureConfig();
    return FeaturesConfig(threadBinding: threadBinding);
  }

  /// Serializes to a JSON map.
  Map<String, dynamic> toJson() => {'threadBinding': threadBinding.toJson()};
}
