import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';

/// Configuration for the WhatsApp channel.
class WhatsAppConfig {
  static const _defaultResponsePrefix = '*{agent.identity.name}*';

  /// Whether the WhatsApp integration is enabled.
  final bool enabled;

  /// Executable name or path for the GOWA sidecar binary.
  final String gowaExecutable;

  /// Host interface where the GOWA HTTP API listens.
  final String gowaHost;

  /// TCP port where the GOWA HTTP API listens.
  final int gowaPort;

  /// Optional database connection string for persistent GOWA state.
  final String? gowaDbUri;

  /// Direct-message access policy for WhatsApp chats.
  final DmAccessMode dmAccess;

  /// Group-message access policy for WhatsApp groups.
  final GroupAccessMode groupAccess;

  /// Approved direct-message rows when [dmAccess] is allowlist-based.
  final List<GroupEntry> dmAllowlist;

  /// Approved group entries when [groupAccess] is allowlist-based.
  final List<GroupEntry> groupAllowlist;

  /// Whether group messages must explicitly mention the bot.
  final bool requireMention;

  /// Additional regex patterns treated as bot mentions in groups.
  final List<String> mentionPatterns;

  /// WhatsApp markup put above the first chunk of each reply, so a reader can tell it from the account owner's own
  /// messages. `{agent.identity.name}` stands for the instance name. Empty sends no prefix.
  final String responsePrefix;

  /// Maximum size of each outbound WhatsApp text chunk.
  final int maxChunkSize;

  /// Creates immutable WhatsApp channel configuration.
  const new({
    this.enabled = false,
    this.gowaExecutable = 'whatsapp',
    this.gowaHost = '127.0.0.1',
    this.gowaPort = 3000,
    this.gowaDbUri,
    this.dmAccess = DmAccessMode.pairing,
    this.groupAccess = GroupAccessMode.disabled,
    this.dmAllowlist = const <GroupEntry>[],
    this.groupAllowlist = const <GroupEntry>[],
    this.requireMention = true,
    this.mentionPatterns = const [],
    this.responsePrefix = _defaultResponsePrefix,
    this.maxChunkSize = 4000,
  });

  /// Returns the group IDs from [groupAllowlist] as a plain string list.
  ///
  /// Provides backward-compatible access equivalent to the previous
  /// `List<String> groupAllowlist` field.
  List<String> get groupIds => GroupEntry.groupIds(groupAllowlist);

  /// The peer ids from [dmAllowlist] as a plain string list – the shape the
  /// DM access check consumes.
  List<String> get dmIds => GroupEntry.groupIds(dmAllowlist);

  /// Creates a disabled WhatsApp configuration.
  const new disabled() : this();

  /// Parses WhatsApp configuration from YAML, appending warnings to [warns].
  factory fromYaml(Map<String, dynamic> yaml, List<String> warns) {
    final common = CommonChannelFields<GroupAccessMode>.fromYaml(
      'whatsapp',
      yaml,
      warns,
      defaultDmAccess: DmAccessMode.pairing,
      defaultGroupAccess: GroupAccessMode.disabled,
      parseGroupAccess: (value) {
        for (final candidate in GroupAccessMode.values) {
          if (candidate.name == value) {
            return candidate;
          }
        }
        return null;
      },
    );

    final gowaExecutable = readString(
      'gowa_executable',
      yaml,
      warns,
      defaultValue: 'whatsapp',
      warnKey: 'whatsapp.gowa_executable',
    )!;
    final gowaHost = readString('gowa_host', yaml, warns, defaultValue: '127.0.0.1', warnKey: 'whatsapp.gowa_host')!;
    final gowaPort = readInt('gowa_port', yaml, warns, defaultValue: 3000, warnKey: 'whatsapp.gowa_port')!;

    var responsePrefix = readString(
      'response_prefix',
      yaml,
      warns,
      defaultValue: _defaultResponsePrefix,
      warnKey: 'whatsapp.response_prefix',
    )!;
    if (responsePrefix.contains('{model}')) {
      // A reply reaches the channel as text only, and the model can differ per group, session and turn.
      warns.add('Invalid value for whatsapp.response_prefix: {model} is not available – using default');
      responsePrefix = _defaultResponsePrefix;
    }

    final gowaDbUri = yaml['gowa_db_uri'];
    if (gowaDbUri != null && gowaDbUri is! String) {
      warns.add('Invalid type for whatsapp.gowa_db_uri: "${gowaDbUri.runtimeType}" — using default');
    }

    return WhatsAppConfig(
      enabled: common.enabled,
      gowaExecutable: gowaExecutable,
      gowaHost: gowaHost,
      gowaPort: gowaPort,
      gowaDbUri: gowaDbUri is String ? gowaDbUri : null,
      dmAccess: common.dmAccess,
      groupAccess: common.groupAccess,
      dmAllowlist: common.dmAllowlist,
      groupAllowlist: common.groupAllowlist,
      requireMention: common.requireMention,
      mentionPatterns: common.mentionPatterns,
      responsePrefix: responsePrefix,
      maxChunkSize: CommonChannelFields.readMaxChunkSize('whatsapp', yaml, warns),
    );
  }
}
