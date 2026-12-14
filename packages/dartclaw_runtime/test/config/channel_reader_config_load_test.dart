import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_signal/dartclaw_signal.dart';
import 'package:dartclaw_slack/dartclaw_slack.dart';
import 'package:dartclaw_whatsapp/dartclaw_whatsapp.dart';
import 'package:test/test.dart';

DartclawConfig _load(String channel, String list, String rows, {String mode = 'token'}) => loadDartclawConfig(
  configPath: 'dartclaw.yaml',
  fileReader: (path) => path == 'dartclaw.yaml'
      ? '''
gateway:
  auth_mode: $mode
agent:
  agents:
    eng-helper:
      prompt: Team helper.
channels:
  $channel:
    $list:
$rows
'''
      : null,
  env: const {'HOME': '/h'},
  resolveStoredCredentials: false,
);

void main() {
  setUpAll(ensureGitHubWebhookConfigRegistered);

  for (final (channel, type, dm, group) in [
    ('google_chat', ChannelType.googlechat, 'users/7', 'spaces/ENG'),
    ('signal', ChannelType.signal, '+46700000001', 'grp-1'),
    ('slack', ChannelType.slack, 'U0ANA', 'C0ENG'),
    ('whatsapp', ChannelType.whatsapp, '46700000001@s.whatsapp.net', '46700000001@g.us'),
  ]) {
    for (final (list, id) in [('dm_allowlist', dm), ('group_allowlist', group)]) {
      final field = 'channels.$channel.$list';
      final row = '      - id: "$id"';
      final bound = '$row\n        agent: eng-helper';
      List<String>? domains(DartclawConfig config) {
        final (dms, groups) = switch (resolveChannelConfig<Object>(config, type)) {
          GoogleChatConfig(:final dmAllowlist, :final groupAllowlist) => (dmAllowlist, groupAllowlist),
          SignalConfig(:final dmAllowlist, :final groupAllowlist) => (dmAllowlist, groupAllowlist),
          SlackConfig(:final dmAllowlist, :final groupAllowlist) => (dmAllowlist, groupAllowlist),
          WhatsAppConfig(:final dmAllowlist, :final groupAllowlist) => (dmAllowlist, groupAllowlist),
          _ => throw TestFailure('No config for $channel'),
        };
        return (list == 'dm_allowlist' ? dms : groups).single.domains?.values;
      }

      Matcher refusal(String detail) => isA<FormatException>().having(
        (e) => e.message,
        'message',
        allOf(contains(field), contains(id), contains(detail)),
      );

      test('$field loads unfiltered, public-only and normalized reader rows', () {
        expect(domains(_load(channel, list, '$bound\n        domains: [" Eng ", "eng"]')), ['eng']);
        expect(domains(_load(channel, list, '$bound\n        domains: []')), isEmpty);
        expect(domains(_load(channel, list, row)), isNull);
        expect(domains(_load(channel, list, row, mode: 'none')), isNull);
      });

      test('$field refuses invalid, unbound and unauthenticated reader rows', () {
        for (final (yaml, expected) in [('[Sales!]', 'Sales!'), ('eng', '"eng"'), ('', 'must be a list')]) {
          expect(() => _load(channel, list, '$bound\n        domains: $yaml'), throwsA(refusal(expected)));
        }
        expect(() => _load(channel, list, '$row\n        domains: [eng]'), throwsA(refusal('agent')));
        expect(
          () => _load(channel, list, '$bound\n        domains: [eng]', mode: 'none'),
          throwsA(refusal('auth_mode: token')),
        );
      });
    }
  }

  test('a loaded Slack list never drops domain settings through a duplicate', () {
    const filtered = '      - id: C0ENG\n        agent: eng-helper\n        domains: [eng]';
    const plain = '      - C0ENG';
    for (final rows in ['$filtered\n$plain', '$plain\n$filtered']) {
      expect(
        () => _load('slack', 'group_allowlist', rows),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            allOf(contains('channels.slack.group_allowlist'), contains('C0ENG')),
          ),
        ),
      );
    }
  });

  test('loaded Slack rows sharing an id are distinct across lists and unfiltered duplicates warn', () {
    final config = _load('slack', 'dm_allowlist', '''
      - {id: C0ENG, agent: eng-helper, domains: [eng]}
    group_allowlist:
      - {id: C0ENG, agent: eng-helper}
      - {id: C0ENG, agent: eng-helper}
''');
    final slack = resolveChannelConfig<SlackConfig>(config, ChannelType.slack);
    expect(slack.dmAllowlist.single.id, 'C0ENG');
    expect(slack.dmAllowlist.single.domains?.values, ['eng']);
    expect(slack.groupAllowlist.single.id, 'C0ENG');
    expect(slack.groupAllowlist.single.domains, isNull);
    expect(config.warnings, contains('slack.group_allowlist: duplicate id "C0ENG" — last entry wins'));
  });
}
