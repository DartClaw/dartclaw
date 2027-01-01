import 'package:dartclaw_acp/dartclaw_acp.dart';
import 'package:test/test.dart';

import 'support/load_config.dart';

void main() {
  group('ACP harness config', () {
    test('direct construction retains normalized lookup compatibility', () {
      const agent = AcpAgentConfig(binary: 'goose');
      const config = AcpConfig(agents: {' Goose ': agent});

      expect(config['goose'], same(agent));
    });

    test('direct construction never routes blank IDs to a default provider', () {
      const agent = AcpAgentConfig(binary: 'goose');
      const config = AcpConfig(agents: {'claude': agent, ' ': agent});

      expect(config[' '], isNull);
      expect(const AcpConfig(agents: {' ': agent})['claude'], isNull);
    });

    test('direct construction rejects normalized lookup collisions', () {
      const first = AcpAgentConfig(binary: 'goose-first');
      const second = AcpAgentConfig(binary: 'goose-second');
      const config = AcpConfig(agents: {'Goose': first, ' goose ': second});

      expect(() => config['goose'], throwsStateError);
    });

    test('parses an ACP agent without provider capacity coupling', () {
      final config = loadYaml('''
harness:
  acp:
    agents:
      goose:
        binary: goose
        args: ["acp", "--with-builtin", "developer"]
        runs_unguarded_on_host: true
providers:
  goose:
    executable: goose
    pool_size: 2
''');

      expect(
        acpConfigFor(config)['goose'],
        const AcpAgentConfig(binary: 'goose', args: ['acp', '--with-builtin', 'developer'], runsUnguardedOnHost: true),
      );
      expect(config.providers['goose']!.poolSize, 2);
      expect(config.warnings, isEmpty);
    });

    test('normalizes ACP provider IDs and rejects normalization collisions', () {
      final config = loadYaml('''
harness:
  acp:
    agents:
      Goose:
        binary: goose-first
      goose:
        binary: goose-second
''');

      expect(acpConfigFor(config).agents.keys, ['goose']);
      expect(acpConfigFor(config)['GOOSE']?.binary, 'goose-first');
      expect(config.warnings, anyElement(contains('collides with another provider after normalization')));
    });

    test('skips missing binary without creating an agent', () {
      final config = loadYaml('''
harness:
  acp:
    agents:
      goose:
        args: ["acp"]
''');

      expect(acpConfigFor(config).isEmpty, isTrue);
      expect(config.warnings, anyElement(contains('harness.acp.agents.goose missing "binary"')));
    });

    test('parses once per config and appends each warning once', () {
      final config = loadYaml('''
harness:
  acp:
    agents:
      goose:
        args: [acp]
''');

      final first = acpConfigFor(config);
      final second = acpConfigFor(config);

      expect(second, same(first));
      expect(config.warnings.where((warning) => warning.contains('missing "binary"')), hasLength(1));
    });

    /// `credential` is the only path by which a DartClaw-managed credential
    /// reaches an ACP agent, so a reference that cannot be presented has to be
    /// visible at load — the spawn itself is silent about it.
    group('credential reference', () {
      String yamlWithCredential(String reference) =>
          '''
credentials:
  anthropic:
    api_key: \${ANTHROPIC_API_KEY}
  literal:
    api_key: sk-literal
  project:
    type: github-token
    token: \${GITHUB_TOKEN}
harness:
  acp:
    agents:
      goose:
        binary: goose
        runs_unguarded_on_host: true
        credential: $reference
''';

      const env = {'HOME': defaultTestHome, 'ANTHROPIC_API_KEY': 'sk-ant-configured', 'GITHUB_TOKEN': 'ghp-configured'};

      test('an api_key entry parses and survives an equality round-trip', () {
        final config = loadYaml(yamlWithCredential('anthropic'), env: env);

        expect(acpConfigFor(config)['goose']!.credential, 'anthropic');
        expect(config.warnings, isEmpty);
        expect(
          acpConfigFor(config)['goose'],
          const AcpAgentConfig(binary: 'goose', runsUnguardedOnHost: true, credential: 'anthropic'),
        );
        expect(
          const AcpAgentConfig(binary: 'goose', credential: 'anthropic'),
          isNot(const AcpAgentConfig(binary: 'goose')),
          reason: 'a dropped field in == would let a credentialed registration compare equal to an isolated one',
        );
      });

      test('an unpresentable reference warns and leaves the agent uncredentialed', () {
        final cases = {
          'openai': 'is not a configured credentials entry',
          'project': 'is not an api_key credential',
          'literal': 'is a literal value with no environment variable name',
        };

        for (final entry in cases.entries) {
          final config = loadYaml(yamlWithCredential(entry.key), env: env);

          expect(acpConfigFor(config)['goose']!.credential, isNull, reason: entry.key);
          expect(
            config.warnings,
            anyElement(allOf(contains('harness.acp.agents.goose.credential'), contains(entry.value))),
            reason: entry.key,
          );
        }
      });

      test('an entry whose environment variable is unset warns rather than presenting an empty key', () {
        final config = loadYaml(yamlWithCredential('anthropic'), env: const {'HOME': defaultTestHome});

        expect(acpConfigFor(config)['goose']!.credential, isNull);
        expect(config.warnings, anyElement(contains('resolves to an empty value')));
      });
    });
  });
}
