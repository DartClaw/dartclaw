import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_slack/dartclaw_slack.dart';
import 'package:test/test.dart';

void main() {
  group('history feed', () {
    test('defaults to disabled with no channels and a sixty-minute interval', () {
      final feed = SlackConfig.fromYaml(const {}, []).historyFeed;
      expect(feed.enabled, isFalse);
      expect(feed.intervalMinutes, 60);
      expect(feed.channels, isEmpty);
    });

    test('channel labels override, inherit, or explicitly clear the group row labels', () {
      final config = SlackConfig.fromYaml({
        'group_allowlist': [
          for (final id in ['C0ENG', 'C0OPS', 'C0GEN'])
            {
              'id': id,
              'domains': ['eng'],
            },
        ],
        'history_feed': {
          'enabled': true,
          'interval_minutes': 15,
          'channels': [
            'C0ENG',
            {
              'id': 'C0OPS',
              'domains': ['OPS'],
            },
            {'id': 'C0GEN', 'domains': <String>[]},
            'C0RND',
          ],
        },
      }, []);
      expect(config.historyFeed.intervalMinutes, 15);
      expect(config.historyFeed.channels.map((channel) => channel.id), ['C0ENG', 'C0OPS', 'C0GEN', 'C0RND']);
      expect(config.feedLabelsFor('C0ENG').values, ['eng']);
      expect(config.feedLabelsFor('C0OPS').values, ['ops']);
      expect(config.feedLabelsFor('C0GEN').values, isEmpty);
      expect(config.feedLabelsFor('C0RND').values, isEmpty);
    });

    for (final (key, value, detail) in [
      ('domain', ['eng'], 'domain'),
      ('domains', 'eng', 'eng'),
    ]) {
      test('refuses invalid entry $key naming the feed and channel', () {
        expect(
          () => SlackConfig.fromYaml({
            'history_feed': {
              'enabled': true,
              'channels': [
                {'id': 'C0ENG', key: value},
              ],
            },
          }, []),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              allOf(contains('channels.slack.history_feed.channels'), contains('C0ENG'), contains(detail)),
            ),
          ),
        );
      });
    }
  });

  test('an empty section is a disabled Slack that admits listed senders and ignores channels', () {
    final warnings = <String>[];

    final config = SlackConfig.fromYaml(const {}, warnings);

    expect(config.enabled, isFalse);
    expect(config.mode, 'socket');
    expect(config.dmAccess, DmAccessMode.allowlist);
    expect(config.groupAccess, GroupAccessMode.disabled);
    expect(config.requireMention, isTrue);
    expect(config.botTokenCredential, isNull);
    expect(config.appTokenCredential, isNull);
    expect(config.signingSecretCredential, isNull);
    expect(config.webhookPath, '/integrations/slack');
    expect(warnings, isEmpty);
  });

  test('every Slack key is read, allowlist rows keep the agent they bind', () {
    final warnings = <String>[];

    final config = SlackConfig.fromYaml({
      'enabled': true,
      'mode': 'socket',
      'bot_token_credential': 'slack_bot',
      'app_token_credential': 'slack_app',
      'signing_secret_credential': 'slack_signing',
      'webhook_path': '/hooks/slack',
      'dm_access': 'open',
      'dm_allowlist': [
        'U1',
        {'id': 'U2', 'name': 'Bo'},
      ],
      'group_access': 'allowlist',
      'group_allowlist': [
        'C1',
        {'id': 'C2', 'agent': 'eng-bot'},
      ],
      'require_mention': false,
      'mention_patterns': [r'\bbot\b'],
    }, warnings);

    expect(config.enabled, isTrue);
    expect(config.botTokenCredential, 'slack_bot');
    expect(config.appTokenCredential, 'slack_app');
    expect(config.signingSecretCredential, 'slack_signing');
    expect(config.webhookPath, '/hooks/slack');
    expect(config.dmAccess, DmAccessMode.open);
    expect(config.dmIds, ['U1', 'U2']);
    expect(config.groupIds, ['C1', 'C2']);
    expect(config.groupAllowlist.last.agent, 'eng-bot');
    expect(config.requireMention, isFalse);
    expect(config.mentionPatterns, [r'\bbot\b']);
    expect(warnings, isEmpty);
  });

  test('events mode is read as written, without touching the path default', () {
    final warnings = <String>[];

    final config = SlackConfig.fromYaml({'mode': 'events', 'signing_secret_credential': 'slack_signing'}, warnings);

    expect(config.mode, 'events');
    expect(config.webhookPath, '/integrations/slack');
    expect(warnings, isEmpty);
  });

  test('streaming defaults to on, turns off with false, and a non-bool warns naming the key', () {
    final warnings = <String>[];

    expect(SlackConfig.fromYaml(const {}, warnings).streaming, isTrue);
    expect(SlackConfig.fromYaml(const {'streaming': false}, warnings).streaming, isFalse);
    expect(warnings, isEmpty);

    expect(SlackConfig.fromYaml(const {'streaming': 'off'}, warnings).streaming, isTrue);
    expect(warnings.single, contains('slack.streaming'));
  });

  test('a value of the wrong type warns and keeps the default', () {
    final warnings = <String>[];

    final config = SlackConfig.fromYaml({
      'enabled': 'yes',
      'bot_token_credential': 12,
      'signing_secret_credential': true,
      'webhook_path': 5,
      'dm_access': 'sometimes',
    }, warnings);

    expect(config.enabled, isFalse);
    expect(config.botTokenCredential, isNull);
    expect(config.signingSecretCredential, isNull);
    expect(config.webhookPath, '/integrations/slack');
    expect(config.dmAccess, DmAccessMode.allowlist);
    expect(warnings, hasLength(5));
  });
}
