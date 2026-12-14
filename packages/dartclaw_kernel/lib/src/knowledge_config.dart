import 'domain_labels.dart';

/// Knowledge automation configuration.
class KnowledgeConfig {
  /// Inbox drop-folder processing configuration.
  final KnowledgeInboxConfig inbox;

  /// Wiki lint job configuration.
  final KnowledgeWikiLintConfig wikiLint;

  /// Creates a [KnowledgeConfig] value.
  const new({
    this.inbox = const KnowledgeInboxConfig.defaults(),
    this.wikiLint = const KnowledgeWikiLintConfig.defaults(),
  });

  /// Creates a [KnowledgeConfig.defaults] value.
  const new defaults() : this();

  @override
  bool operator ==(Object other) =>
      identical(this, other) || other is KnowledgeConfig && inbox == other.inbox && wikiLint == other.wikiLint;

  @override
  int get hashCode => Object.hash(inbox, wikiLint);
}

/// Filesystem knowledge inbox scheduler settings.
class KnowledgeInboxConfig {
  /// Whether scheduled inbox processing is enabled.
  final bool enabled;

  /// Interval between inbox scans.
  final int intervalMinutes;

  /// Maximum accepted source file size.
  final int maxBytes;

  /// Processing retry attempts before quarantine.
  final int retryAttempts;

  /// Days to retain successfully processed source files.
  final int processedRetentionDays;

  /// Scheduled report delivery mode.
  final String deliveryMode;

  /// Reasoning effort for the extraction turn.
  final String effort;

  /// Labels applied to newly created wiki pages and facts from extraction.
  final DomainLabels? domains;

  /// Creates a [KnowledgeInboxConfig] value.
  const new({
    required this.enabled,
    required this.intervalMinutes,
    required this.maxBytes,
    required this.retryAttempts,
    required this.processedRetentionDays,
    required this.deliveryMode,
    required this.effort,
    this.domains,
  });

  /// Creates a [KnowledgeInboxConfig.defaults] value.
  const new defaults()
    : enabled = false,
      intervalMinutes = 5,
      maxBytes = 1024 * 1024,
      retryAttempts = 2,
      processedRetentionDays = 30,
      deliveryMode = 'announce',
      effort = 'medium',
      domains = null;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is KnowledgeInboxConfig &&
          enabled == other.enabled &&
          intervalMinutes == other.intervalMinutes &&
          maxBytes == other.maxBytes &&
          retryAttempts == other.retryAttempts &&
          processedRetentionDays == other.processedRetentionDays &&
          deliveryMode == other.deliveryMode &&
          effort == other.effort &&
          domains == other.domains;

  @override
  int get hashCode => Object.hash(
    enabled,
    intervalMinutes,
    maxBytes,
    retryAttempts,
    processedRetentionDays,
    deliveryMode,
    effort,
    domains,
  );
}

/// Wiki lint scheduler settings.
class KnowledgeWikiLintConfig {
  /// Whether scheduled wiki linting is enabled.
  final bool enabled;

  /// Interval between wiki lint runs.
  final int intervalMinutes;

  /// Scheduled report delivery mode.
  final String deliveryMode;

  /// Creates a [KnowledgeWikiLintConfig] value.
  const new({required this.enabled, required this.intervalMinutes, required this.deliveryMode});

  /// Creates a [KnowledgeWikiLintConfig.defaults] value.
  const new defaults() : enabled = false, intervalMinutes = 60, deliveryMode = 'announce';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is KnowledgeWikiLintConfig &&
          enabled == other.enabled &&
          intervalMinutes == other.intervalMinutes &&
          deliveryMode == other.deliveryMode;

  @override
  int get hashCode => Object.hash(enabled, intervalMinutes, deliveryMode);
}
