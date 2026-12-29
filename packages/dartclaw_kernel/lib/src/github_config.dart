import 'dart:io';

import 'dartclaw_config.dart';

/// One `github.triggers` entry: the inbound event it matches and the workflow it starts.
class GitHubWorkflowTrigger {
  /// Webhook event this trigger matches.
  final String event;

  /// Event actions this trigger matches; empty matches every action.
  final List<String> actions;

  /// Labels the pull request must all carry; empty applies no label filter.
  final List<String> labels;

  /// Name of the workflow to start; empty when the entry names none.
  final String workflow;

  /// Creates a [GitHubWorkflowTrigger] value.
  const new({required this.event, required this.actions, required this.labels, required this.workflow});
}

/// The parsed `github` section.
class GitHubWebhookConfig {
  /// Whether the webhook endpoint is served.
  final bool enabled;

  /// HMAC-SHA256 key deliveries are signed with.
  final String? webhookSecret;

  /// HTTP path the webhook endpoint is mounted at.
  final String webhookPath;

  /// Triggers in the order written; the first match starts its workflow.
  final List<GitHubWorkflowTrigger> triggers;

  /// Creates a [GitHubWebhookConfig] value.
  const new({this.enabled = false, this.webhookSecret, this.webhookPath = '/webhook/github', this.triggers = const []});

  /// Creates a [GitHubWebhookConfig.defaults] value.
  const new defaults() : this();
}

/// Registers [parseGitHubWebhookConfig] as the `github` extension parser.
void ensureGitHubWebhookConfigRegistered() {
  DartclawConfig.registerExtensionParser('github', (yaml, warns) => parseGitHubWebhookConfig(yaml, warns));
}

/// Parses the `github` section, reporting a missing secret into [warns].
///
/// Supplies no trigger and no workflow the section leaves out: an entry without
/// a workflow keeps its position with an empty [GitHubWorkflowTrigger.workflow].
GitHubWebhookConfig parseGitHubWebhookConfig(Map<String, dynamic> yaml, List<String> warns) {
  final enabled = yaml['enabled'] == true;
  final webhookSecret = _expandEnv(yaml['webhook_secret'] as String?);
  final webhookPath = (yaml['webhook_path'] as String?)?.trim();
  final triggers = [
    for (final entry in (yaml['triggers'] as List?) ?? const [])
      _parseTrigger(entry is Map ? Map<String, dynamic>.from(entry) : const {}),
  ];
  if (enabled && (webhookSecret == null || webhookSecret.isEmpty)) {
    warns.add('github.webhook_secret is missing while github.enabled=true');
  }
  return GitHubWebhookConfig(
    enabled: enabled,
    webhookSecret: webhookSecret,
    webhookPath: webhookPath == null || webhookPath.isEmpty ? '/webhook/github' : webhookPath,
    triggers: triggers,
  );
}

GitHubWorkflowTrigger _parseTrigger(Map<String, dynamic> raw) => GitHubWorkflowTrigger(
  event: (raw['event'] as String?)?.trim() ?? 'pull_request',
  actions: (raw['actions'] as List?)?.map((value) => value.toString()).toList() ?? const ['opened', 'synchronize'],
  labels: (raw['labels'] as List?)?.map((value) => value.toString()).toList() ?? const [],
  workflow: (raw['workflow'] as String?)?.trim() ?? '',
);

String? _expandEnv(String? value) {
  if (value == null) {
    return null;
  }
  final match = RegExp(r'^\$\{([A-Z0-9_]+)\}$').firstMatch(value.trim());
  if (match == null) {
    return value;
  }
  final name = match.group(1);
  if (name == null) {
    return null;
  }
  return Platform.environment[name];
}
