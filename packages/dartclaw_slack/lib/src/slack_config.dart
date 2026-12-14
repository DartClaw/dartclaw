import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';

/// A Slack user ID (`U…` or `W…`), the form `dm_allowlist` entries take.
final slackUserIdPattern = RegExp(r'^[UW][A-Z0-9]+$');

/// Public and private Slack channel IDs, excluding direct messages.
final slackChannelIdPattern = RegExp(r'^[CG][A-Z0-9]+$');

/// One configured Slack history channel and its optional label override.
final class SlackHistoryFeedChannel(final String id, {final DomainLabels? domains}) {
  static SlackHistoryFeedChannel _parse(Object? entry) {
    const field = 'channels.slack.history_feed.channels';
    if (entry is String) return SlackHistoryFeedChannel(entry);
    if (entry is! Map<Object?, Object?> || entry['id'] is! String) {
      throw FormatException('$field: expected a channel ID or a map with a string id.');
    }
    final id = entry['id'] as String;
    for (final key in entry.keys) {
      if (key != 'id' && key != 'domains') {
        throw FormatException('$field: entry "$id" has an unknown key "$key".');
      }
    }
    return SlackHistoryFeedChannel(
      id,
      domains: entry.containsKey('domains')
          ? DomainLabels.parse(entry['domains'], field: '$field entry "$id" domains')
          : null,
    );
  }
}

/// Restart-tier configuration for the scheduled Slack history feed.
final class const SlackHistoryFeedConfig({
  final bool enabled = false,
  final int intervalMinutes = 60,
  final List<SlackHistoryFeedChannel> channels = const [],
}) {
  static SlackHistoryFeedConfig _parse(Object? value) {
    const field = 'channels.slack.history_feed';
    if (value == null) return const SlackHistoryFeedConfig();
    if (value is! Map<Object?, Object?>) throw const FormatException('$field: expected a map.');
    final enabled = value['enabled'] ?? false;
    if (enabled is! bool) throw const FormatException('$field.enabled: expected a boolean.');
    if (!enabled) return const SlackHistoryFeedConfig();
    final interval = value['interval_minutes'] ?? 60;
    if (interval is! int || interval < 1) {
      throw const FormatException('$field.interval_minutes: expected a positive integer.');
    }
    final channels = value['channels'] ?? const [];
    if (channels is! List) throw const FormatException('$field.channels: expected a list.');
    return SlackHistoryFeedConfig(
      enabled: true,
      intervalMinutes: interval,
      channels: List.unmodifiable(channels.map(SlackHistoryFeedChannel._parse)),
    );
  }
}

/// Configuration for the Slack channel.
class SlackConfig {
  /// Whether the Slack integration is enabled.
  final bool enabled;

  /// How Slack delivers events: `socket` or `events`.
  final String mode;

  /// Name of the `credentials` entry holding the bot token, or `null` when absent.
  final String? botTokenCredential;

  /// Name of the `credentials` entry holding the app-level token, or `null` when absent.
  final String? appTokenCredential;

  /// Name of the `credentials` entry holding the signing secret, or `null` when absent.
  final String? signingSecretCredential;

  /// HTTP path Slack's Events API requests are posted to in `events` mode.
  final String webhookPath;

  /// Direct-message access policy.
  final DmAccessMode dmAccess;

  /// Channel access policy.
  final GroupAccessMode groupAccess;

  /// Approved direct-message rows when [dmAccess] is allowlist-based.
  final List<GroupEntry> dmAllowlist;

  /// Approved channel rows when [groupAccess] is allowlist-based.
  final List<GroupEntry> groupAllowlist;

  /// Whether a channel message must mention the bot to open a thread.
  final bool requireMention;

  /// Additional regex patterns treated as bot mentions in channels.
  final List<String> mentionPatterns;

  /// Whether a reply streams into its thread as the agent writes it.
  final bool streaming;

  /// Import history from selected Slack channels on a schedule.
  final SlackHistoryFeedConfig historyFeed;

  /// Creates immutable Slack channel configuration.
  const new({
    this.enabled = false,
    this.mode = 'socket',
    this.botTokenCredential,
    this.appTokenCredential,
    this.signingSecretCredential,
    this.webhookPath = '/integrations/slack',
    this.dmAccess = DmAccessMode.allowlist,
    this.groupAccess = GroupAccessMode.disabled,
    this.dmAllowlist = const <GroupEntry>[],
    this.groupAllowlist = const <GroupEntry>[],
    this.requireMention = true,
    this.mentionPatterns = const [],
    this.streaming = true,
    this.historyFeed = const SlackHistoryFeedConfig(),
  });

  /// Creates a disabled Slack configuration.
  const new disabled() : this();

  /// The channel IDs from [groupAllowlist] as a plain string list.
  List<String> get groupIds => GroupEntry.groupIds(groupAllowlist);

  /// The sender IDs from [dmAllowlist] as a plain string list.
  List<String> get dmIds => GroupEntry.groupIds(dmAllowlist);

  /// Labels written for [channelId], using the group allowlist only as a default.
  DomainLabels feedLabelsFor(String channelId) =>
      historyFeed.channels.where((channel) => channel.id == channelId).firstOrNull?.domains ??
      groupAllowlist.where((row) => row.id == channelId).lastOrNull?.domains ??
      DomainLabels.empty;

  /// Parses Slack configuration from YAML, appending warnings to [warns].
  factory fromYaml(Map<String, dynamic> yaml, List<String> warns) {
    final common = CommonChannelFields<GroupAccessMode>.fromYaml(
      'slack',
      yaml,
      warns,
      defaultDmAccess: DmAccessMode.allowlist,
      defaultGroupAccess: GroupAccessMode.disabled,
      parseGroupAccess: (value) => GroupAccessMode.values.asNameMap()[value],
    );

    return SlackConfig(
      enabled: common.enabled,
      mode: readString('mode', yaml, warns, defaultValue: 'socket', warnKey: 'slack.mode')!,
      botTokenCredential: readString('bot_token_credential', yaml, warns, warnKey: 'slack.bot_token_credential'),
      appTokenCredential: readString('app_token_credential', yaml, warns, warnKey: 'slack.app_token_credential'),
      signingSecretCredential: readString(
        'signing_secret_credential',
        yaml,
        warns,
        warnKey: 'slack.signing_secret_credential',
      ),
      webhookPath: readString(
        'webhook_path',
        yaml,
        warns,
        defaultValue: '/integrations/slack',
        warnKey: 'slack.webhook_path',
      )!,
      dmAccess: common.dmAccess,
      groupAccess: common.groupAccess,
      dmAllowlist: common.dmAllowlist,
      groupAllowlist: common.groupAllowlist,
      requireMention: common.requireMention,
      mentionPatterns: common.mentionPatterns,
      streaming: readBool('streaming', yaml, warns, defaultValue: true, warnKey: 'slack.streaming')!,
      historyFeed: SlackHistoryFeedConfig._parse(yaml['history_feed']),
    );
  }
}
