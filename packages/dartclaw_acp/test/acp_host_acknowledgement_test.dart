import 'dart:io';

import 'package:dartclaw_acp/dartclaw_acp.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:test/test.dart';

import 'support/load_config.dart';

const _retiredKeys = {
  'topology': 'direct',
  'verification': 'a0_1_goose_direct',
  'model_provider': 'anthropic',
  'required_builtins': '[developer]',
  'requires_guard_mediation': 'false',
  'container_isolation_required': 'false',
  'container_profile': 'workspace',
};

DartclawConfig _goose(Map<String, String> options) => loadYaml(
  [
    'harness:',
    '  acp:',
    '    agents:',
    '      goose:',
    '        binary: "${Platform.resolvedExecutable}"',
    for (final MapEntry(:key, :value) in options.entries) '        $key: $value',
  ].join('\n'),
);

void main() {
  const registrar = AcpHarnessRegistrar();

  group('an ACP agent starts only when the operator accepts that it runs unguarded', () {
    final refused = <String, Map<String, String>>{
      'no acknowledgement': const {},
      'a false acknowledgement': const {'runs_unguarded_on_host': 'false'},
      'a non-boolean acknowledgement': const {'runs_unguarded_on_host': '"yes"'},
      'every option an earlier release started with': _retiredKeys,
    };
    for (final MapEntry(key: name, value: options) in refused.entries) {
      test('$name refuses startup and names what the agent can do and the key to set', () async {
        final refusal = throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            allOf(
              contains('"goose" runs directly on this host'),
              contains('read or write any file'),
              contains('run any command'),
              contains('use the network'),
              contains('harness.acp.agents.goose.runs_unguarded_on_host: true'),
            ),
          ),
        );
        final factory = HarnessFactory();

        expect(() => registrar.declare(_goose(options)), refusal);
        await expectLater(registrar.activate(_goose(options), factory), refusal);
        expect(factory.supports('goose'), isFalse);
      });
    }

    test('one unacknowledged agent refuses startup even beside an acknowledged one', () {
      final config = loadYaml('''
harness:
  acp:
    agents:
      goose: {binary: goose, runs_unguarded_on_host: true}
      vibe: {binary: vibe-acp}
''');

      expect(
        () => registrar.declare(config),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            allOf(contains('agents.vibe.'), isNot(contains('agents.goose.'))),
          ),
        ),
      );
    });

    test('a true acknowledgement registers the agent', () async {
      final config = _goose(const {'runs_unguarded_on_host': 'true'});
      final factory = HarnessFactory();

      expect(registrar.declare(config).providerEntries.keys, ['goose']);
      await registrar.activate(config, factory);

      expect(factory.supports('goose'), isTrue);
      expect(config.warnings, isEmpty);
    });
  });

  test('each retired option is ignored with a message naming it, and the acknowledged agent still starts', () async {
    final config = _goose(const {..._retiredKeys, 'runs_unguarded_on_host': 'true'});
    final factory = HarnessFactory();

    await registrar.activate(config, factory);

    expect(factory.supports('goose'), isTrue);
    expect(config.warnings, hasLength(_retiredKeys.length));
    for (final key in _retiredKeys.keys) {
      expect(config.warnings, contains(contains('harness.acp.agents.<id>.$key')));
    }
  });
}
