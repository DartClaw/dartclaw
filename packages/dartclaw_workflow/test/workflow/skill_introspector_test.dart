import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_workflow/dartclaw_workflow.dart';
import 'package:test/test.dart';

void main() {
  test('a timed-out skill probe names the provider, drops the pending read and disposes its environment', () async {
    var calls = 0;
    var disposed = 0;
    final introspector = CliSkillIntrospector(
      environmentForProvider: (_) async => ProviderProbeEnvironment({}, dispose: () async => disposed++),
      runner: (executable, arguments, {environment}) async {
        if (++calls == 1) throw TimeoutException('probe stalled');
        return ProcessResult(1, 0, 'andthen:review\n', '');
      },
    );

    await expectLater(
      introspector.listAvailable(provider: 'claude'),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('Skill introspection failed for provider "claude": timed out'),
        ),
      ),
    );
    expect(disposed, 1);
    expect(await introspector.listAvailable(provider: 'claude'), {'andthen:review'});
    expect(disposed, 2);
  });

  test('parses line-delimited skill names without retaining completed probes', () async {
    final calls = <({String executable, List<String> arguments})>[];
    final introspector = CliSkillIntrospector(
      runner: (executable, arguments, {environment}) async {
        calls.add((executable: executable, arguments: arguments));
        return ProcessResult(1, 0, 'andthen:review\n\ndartclaw-sample-skill\n', '');
      },
    );

    final first = await introspector.listAvailable(provider: 'claude', executable: '/bin/claude');
    final second = await introspector.listAvailable(provider: 'claude', executable: '/bin/claude');

    expect(first, {'andthen:review', 'dartclaw-sample-skill'});
    expect(second, first);
    expect(calls, hasLength(2));
    expect(calls.every((call) => call.executable == '/bin/claude'), isTrue);
    expect(calls.every((call) => call.arguments.contains(skillIntrospectionPrompt)), isTrue);
  });

  test('coalesces concurrent probes for the same provider executable', () async {
    final completer = Completer<ProcessResult>();
    var calls = 0;
    final introspector = CliSkillIntrospector(
      runner: (executable, arguments, {environment}) {
        calls++;
        return completer.future;
      },
    );

    final first = introspector.listAvailable(provider: 'codex', executable: 'codex-a');
    final second = introspector.listAvailable(provider: 'codex', executable: 'codex-a');
    completer.complete(ProcessResult(1, 0, 'dartclaw-sample-skill\n', ''));

    expect(await first, {'dartclaw-sample-skill'});
    expect(await second, {'dartclaw-sample-skill'});
    expect(calls, 1);
  });

  test('does not coalesce concurrent Codex aliases with different home policies', () async {
    final calls = <Map<String, String>?>[];
    final completers = [Completer<ProcessResult>(), Completer<ProcessResult>()];
    final introspector = CliSkillIntrospector(
      environmentForProvider: (provider) async => ProviderProbeEnvironment({'PROVIDER_ID': provider}),
      runner: (executable, arguments, {environment}) {
        calls.add(environment);
        return completers[calls.length - 1].future;
      },
    );

    final systemProbe = introspector.listAvailable(
      provider: 'codex-system',
      executable: '/bin/codex',
      providerOptions: const {'family': 'codex', 'use_system_codex_home': true},
    );
    final isolatedProbe = introspector.listAvailable(
      provider: 'codex-isolated',
      executable: '/bin/codex',
      providerOptions: const {'family': 'codex', 'use_system_codex_home': false},
    );
    completers[0].complete(ProcessResult(1, 0, 'system-skill\n', ''));
    completers[1].complete(ProcessResult(2, 0, 'isolated-skill\n', ''));

    expect(await systemProbe, {'system-skill'});
    expect(await isolatedProbe, {'isolated-skill'});
    expect(calls, [
      {'PROVIDER_ID': 'codex-system'},
      {'PROVIDER_ID': 'codex-isolated'},
    ]);
  });

  test('parses claude json result output when present', () async {
    final introspector = CliSkillIntrospector(
      runner: (executable, arguments, {environment}) async {
        return ProcessResult(1, 0, '{"result":"andthen:review\\nandthen:plan\\n"}', '');
      },
    );

    expect(await introspector.listAvailable(provider: 'claude'), {'andthen:review', 'andthen:plan'});
  });

  test('uses supported Codex noninteractive probe flags', () async {
    late List<String> capturedArguments;
    final introspector = CliSkillIntrospector(
      runner: (executable, arguments, {environment}) async {
        capturedArguments = arguments;
        return ProcessResult(1, 0, 'andthen-review\n', '');
      },
    );

    expect(await introspector.listAvailable(provider: 'codex', executable: '/bin/codex'), {'andthen-review'});
    expect(capturedArguments, containsAll(['exec', '--skip-git-repo-check', '--ephemeral', '--sandbox', 'read-only']));
    expect(capturedArguments, isNot(contains('--full-auto')));
    expect(capturedArguments, contains(skillIntrospectionPrompt));
  });

  test('uses restricted Claude probe flags', () async {
    late List<String> capturedArguments;
    final introspector = CliSkillIntrospector(
      runner: (executable, arguments, {environment}) async {
        capturedArguments = arguments;
        return ProcessResult(1, 0, 'andthen:review\n', '');
      },
    );

    expect(await introspector.listAvailable(provider: 'claude', executable: '/bin/claude'), {'andthen:review'});
    expect(capturedArguments, containsAll(['--allowedTools', '', '-p', skillIntrospectionPrompt]));
    expect(capturedArguments, isNot(contains('--permission-mode')));
    expect(capturedArguments.indexOf('--allowedTools'), lessThan(capturedArguments.indexOf('-p')));
    expect(capturedArguments[capturedArguments.indexOf('--allowedTools') + 1], isEmpty);
    expect(capturedArguments, isNot(contains('--setting-sources')));
  });

  test('uses project-only Claude probe when user settings inheritance is disabled', () async {
    late List<String> capturedArguments;
    final introspector = CliSkillIntrospector(
      runner: (executable, arguments, {environment}) async {
        capturedArguments = arguments;
        return ProcessResult(1, 0, 'andthen:review\n', '');
      },
    );

    expect(
      await introspector.listAvailable(
        provider: 'claude',
        executable: '/bin/claude',
        providerOptions: const {'inherit_user_settings': false},
      ),
      {'andthen:review'},
    );
    expect(capturedArguments, containsAll(['--setting-sources', 'project']));
    expect(capturedArguments, containsAll(['--allowedTools', '']));
    expect(capturedArguments, isNot(contains('--permission-mode')));
    expect(capturedArguments.indexOf('--allowedTools'), lessThan(capturedArguments.indexOf('-p')));
    expect(capturedArguments.indexOf('--setting-sources'), lessThan(capturedArguments.indexOf('-p')));
  });

  test('passes Claude provider settings to skill discovery only when configured', () async {
    final calls = <List<String>>[];
    final introspector = CliSkillIntrospector(
      runner: (executable, arguments, {environment}) async {
        calls.add(arguments);
        final settingsIndex = arguments.indexOf('--settings');
        return ProcessResult(1, 0, settingsIndex < 0 ? 'project-skill\n' : 'andthen:review\n', '');
      },
    );

    expect(
      await introspector.listAvailable(
        provider: 'claude',
        providerOptions: const {
          'inherit_user_settings': false,
          'settings': {
            'enabledPlugins': {'andthen@andthen': true},
          },
        },
      ),
      {'andthen:review'},
    );
    expect(await introspector.listAvailable(provider: 'claude'), {'project-skill'});
    final configured = calls.first;
    final settingsIndex = configured.indexOf('--settings');
    expect(settingsIndex, greaterThanOrEqualTo(0));
    expect(jsonDecode(configured[settingsIndex + 1]), {
      'enabledPlugins': {'andthen@andthen': true},
    });
    expect(configured, containsAll(['--setting-sources', 'project']));
    expect(calls.last, isNot(contains('--settings')));
  });

  test('does not coalesce concurrent Claude probes with different settings', () async {
    final calls = <List<String>>[];
    final completers = [Completer<ProcessResult>(), Completer<ProcessResult>()];
    final introspector = CliSkillIntrospector(
      runner: (executable, arguments, {environment}) {
        calls.add(arguments);
        return completers[calls.length - 1].future;
      },
    );

    final first = introspector.listAvailable(
      provider: 'claude',
      providerOptions: const {
        'settings': {
          'enabledPlugins': {'one@marketplace': true},
        },
      },
    );
    final second = introspector.listAvailable(
      provider: 'claude',
      providerOptions: const {
        'settings': {
          'enabledPlugins': {'two@marketplace': true},
        },
      },
    );
    completers[0].complete(ProcessResult(1, 0, 'one:skill\n', ''));
    completers[1].complete(ProcessResult(2, 0, 'two:skill\n', ''));

    expect(await first, {'one:skill'});
    expect(await second, {'two:skill'});
    expect(calls, hasLength(2));
  });

  test('does not coalesce probes with different Claude setting-source policies', () async {
    final calls = <List<String>>[];
    final completers = [Completer<ProcessResult>(), Completer<ProcessResult>()];
    final introspector = CliSkillIntrospector(
      runner: (executable, arguments, {environment}) {
        calls.add(arguments);
        return completers[calls.length - 1].future;
      },
    );

    final defaultProbe = introspector.listAvailable(provider: 'claude', executable: '/bin/claude');
    final projectProbe = introspector.listAvailable(
      provider: 'claude',
      executable: '/bin/claude',
      providerOptions: const {'inherit_user_settings': false},
    );
    completers[0].complete(ProcessResult(1, 0, 'andthen:review\n', ''));
    completers[1].complete(ProcessResult(2, 0, 'andthen:review\n', ''));

    expect(await defaultProbe, {'andthen:review'});
    expect(await projectProbe, {'andthen:review'});
    expect(calls, hasLength(2));
    expect(calls.first, isNot(contains('--setting-sources')));
    expect(calls.last, contains('--setting-sources'));
  });

  test('passes provider-specific probe environment to runner', () async {
    late Map<String, String>? capturedEnvironment;
    final introspector = CliSkillIntrospector(
      environmentForProvider: (provider) async => ProviderProbeEnvironment({'PROVIDER': provider, 'PATH': '/bin'}),
      runner: (executable, arguments, {environment}) async {
        capturedEnvironment = environment;
        return ProcessResult(1, 0, 'dartclaw-sample-skill\n', '');
      },
    );

    expect(await introspector.listAvailable(provider: 'codex', executable: '/bin/codex'), {'dartclaw-sample-skill'});
    expect(capturedEnvironment, {'PROVIDER': 'codex', 'PATH': '/bin'});
  });

  test('disposes a scoped provider environment after a successful probe', () async {
    var disposed = false;
    final introspector = CliSkillIntrospector(
      environmentForProvider: (provider) async =>
          ProviderProbeEnvironment({'PROVIDER': provider}, dispose: () async => disposed = true),
      runner: (executable, arguments, {environment}) async {
        expect(disposed, isFalse);
        expect(environment, {'PROVIDER': 'codex'});
        return ProcessResult(1, 0, 'andthen:review\n', '');
      },
    );

    await introspector.listAvailable(provider: 'codex');

    expect(disposed, isTrue);
  });

  test('disposes a scoped provider environment when the probe fails', () async {
    var disposed = false;
    final introspector = CliSkillIntrospector(
      environmentForProvider: (provider) async =>
          ProviderProbeEnvironment({'PROVIDER': provider}, dispose: () async => disposed = true),
      runner: (executable, arguments, {environment}) async => ProcessResult(1, 1, '', 'probe failed'),
    );

    await expectLater(introspector.listAvailable(provider: 'codex'), throwsA(isA<StateError>()));

    expect(disposed, isTrue);
  });

  test('probes noncanonical provider IDs by configured family', () async {
    late List<String> capturedArguments;
    late Map<String, String>? capturedEnvironment;
    final introspector = CliSkillIntrospector(
      environmentForProvider: (provider) async => ProviderProbeEnvironment({'PROVIDER_ID': provider}),
      runner: (executable, arguments, {environment}) async {
        capturedArguments = arguments;
        capturedEnvironment = environment;
        return ProcessResult(1, 0, 'andthen-review\n', '');
      },
    );

    expect(
      await introspector.listAvailable(
        provider: 'my_agent',
        executable: '/opt/bin/custom-agent',
        providerOptions: const {'family': 'codex'},
      ),
      {'andthen-review'},
    );
    expect(capturedArguments, containsAll(['exec', '--skip-git-repo-check']));
    expect(capturedEnvironment, {'PROVIDER_ID': 'my_agent'});
  });

  test('infers probe family from executable for noncanonical provider IDs', () async {
    late List<String> capturedArguments;
    final introspector = CliSkillIntrospector(
      runner: (executable, arguments, {environment}) async {
        capturedArguments = arguments;
        return ProcessResult(1, 0, 'andthen-review\n', '');
      },
    );

    expect(await introspector.listAvailable(provider: 'my_agent', executable: '/opt/codex-wrapper'), {
      'andthen-review',
    });
    expect(capturedArguments, containsAll(['exec', '--skip-git-repo-check']));
  });

  test('surfaces the stdout failure cause, not just the benign env-scrub stderr warning', () async {
    final introspector = CliSkillIntrospector(
      runner: (executable, arguments, {environment}) async {
        // Real cause lives on stdout; stderr carries only the benign
        // CLAUDE_CODE_SUBPROCESS_ENV_SCRUB hardening notice, which must not mask it.
        return ProcessResult(
          1,
          1,
          'Failed to authenticate. API Error: 401 Invalid authentication credentials',
          '⚠ Permission mode forced to default — CLAUDE_CODE_SUBPROCESS_ENV_SCRUB is set '
              '(allowed_non_write_users hardening).',
        );
      },
    );

    Object? caught;
    try {
      await introspector.listAvailable(provider: 'claude', executable: '/bin/claude');
    } catch (error) {
      caught = error;
    }

    expect(caught, isA<StateError>());
    final message = (caught as StateError).message;
    expect(message, contains('exit code 1'));
    expect(message, contains('401 Invalid authentication credentials'));
    // The real stdout cause must precede the benign stderr warning — a
    // stderr-first ordering would reintroduce the masking this fix removes.
    expect(message, contains('stderr:'));
    expect(message.indexOf('401 Invalid authentication credentials'), lessThan(message.indexOf('stderr:')));
  });

  test('falls back to raw stdout when the JSON envelope unwraps to an empty result', () async {
    final introspector = CliSkillIntrospector(
      runner: (executable, arguments, {environment}) async {
        // JSON error envelope whose `result` is empty: _extractPlainText would
        // blank it, dropping the real cause that lives elsewhere in stdout.
        return ProcessResult(
          1,
          1,
          '{"result":"","error":"boom-cause"}',
          '⚠ Permission mode forced to default — CLAUDE_CODE_SUBPROCESS_ENV_SCRUB is set.',
        );
      },
    );

    Object? caught;
    try {
      await introspector.listAvailable(provider: 'claude', executable: '/bin/claude');
    } catch (error) {
      caught = error;
    }

    expect(caught, isA<StateError>());
    final message = (caught as StateError).message;
    expect(message, contains('exit code 1'));
    expect(message, contains('boom-cause'));
  });

  group('plugin state', () {
    const claudeList = '''
[
  {"id": "andthen@andthen", "version": "1.6.0", "scope": "user", "enabled": true, "projectEnabled": false},
  {"id": "sample@market", "version": "9.9.9", "scope": "project", "enabled": true, "projectPath": "/elsewhere"},
  {"id": "sample@market", "version": "0.32.0", "scope": "user", "enabled": false, "projectEnabled": false}
]''';
    const codexList = '''
{"installed": [{"pluginId": "sample@market", "name": "sample", "marketplaceName": "market", "version": "0.31.0",
  "installed": true, "enabled": true, "source": {"source": "local", "path": "/p"}}], "available": []}''';

    ({CliSkillIntrospector introspector, List<(List<String>, Map<String, String>?)> calls}) introspectorAnswering(
      String stdout, {
      int exitCode = 0,
      SkillProbeEnvironmentBuilder? environmentForProvider,
    }) {
      final calls = <(List<String>, Map<String, String>?)>[];
      return (
        introspector: CliSkillIntrospector(
          environmentForProvider: environmentForProvider,
          runner: (executable, arguments, {environment}) async {
            calls.add((arguments, environment));
            return ProcessResult(1, exitCode, stdout, '');
          },
        ),
        calls: calls,
      );
    }

    Matcher installed(String version, PluginVisibility visibility) => isA<PluginState>()
        .having((state) => state.version, 'version', version)
        .having((state) => state.visibility, 'visibility', visibility);
    TypeMatcher<PluginState> absent(PluginVisibility visibility) => isA<PluginState>()
        .having((state) => state.version, 'version', isNull)
        .having((state) => state.visibility, 'visibility', visibility);

    test('reads the Claude plugin state from plugin list JSON', () async {
      final (:introspector, :calls) = introspectorAnswering(claudeList);

      expect(
        await introspector.pluginState(provider: 'claude', pluginId: 'sample@market'),
        installed('0.32.0', .disabled),
        reason: 'the project-scoped install belongs to some other project',
      );
      expect(
        await introspector.pluginState(provider: 'claude', pluginId: 'andthen@andthen'),
        installed('1.6.0', .enabled),
      );
      expect(await introspector.pluginState(provider: 'claude', pluginId: 'other@market'), absent(.notInstalled));
      expect(calls.first.$1, ['plugin', 'list', '--json']);
    });

    test('a Claude plugin read from a folder has the version in that folder', () async {
      for (final (recorded, inFolder) in [('0.32.0', '0.33.0'), ('0.31.0', '0.32.0')]) {
        final (:introspector, calls: _) = introspectorAnswering(
          '[{"id": "sample@market", "version": "$recorded", "scope": "user", "enabled": true, '
          '"readFromFolder": "/checkout/plugin", "folderVersion": "$inFolder"}]',
        );
        expect(
          await introspector.pluginState(provider: 'claude', pluginId: 'sample@market'),
          installed(inFolder, .enabled),
          reason: 'Claude Code runs the files in the folder, whatever version it recorded at install',
        );
      }
    });

    test('a Claude plugin that does not load is broken, with the text Claude reports', () async {
      const folder = '"readFromFolder": "/checkout/plugin"';
      for (final (entry, reported) in [
        ('$folder, "errors": ["Plugin directory not found at path: /checkout/plugin."]', 'Plugin directory not found'),
        ('$folder, "folderVersion": "0.32.0", "errors": ["first", "second"]', 'first; second'),
        (
          '"errors": ["Marketplace market failed to load: cache-miss"]',
          'Marketplace market failed to load: cache-miss',
        ),
        (folder, '"readFromFolder":"/checkout/plugin"'),
      ]) {
        final (:introspector, calls: _) = introspectorAnswering(
          '[{"id": "sample@market", "version": "0.32.0", "scope": "user", "enabled": true, $entry}]',
        );
        expect(
          await introspector.pluginState(provider: 'claude', pluginId: 'sample@market'),
          absent(.broken).having((state) => state.problem, 'problem', contains(reported)),
          reason: entry,
        );
      }

      final (:introspector, calls: _) = introspectorAnswering(
        '[{"id": "sample@market", "version": "0.32.0", "scope": "user", "enabled": true, "errors": []}]',
      );
      expect(
        await introspector.pluginState(provider: 'claude', pluginId: 'sample@market'),
        installed('0.32.0', .enabled),
      );
    });

    test('reads the Codex plugin state for one marketplace', () async {
      final (:introspector, :calls) = introspectorAnswering(codexList);
      expect(
        await introspector.pluginState(provider: 'codex', pluginId: 'sample@market'),
        installed('0.31.0', .enabled),
      );
      expect(calls.single.$1, ['plugin', 'list', '-m', 'market', '--json']);

      final empty = introspectorAnswering('{"installed": [], "available": []}').introspector;
      expect(await empty.pluginState(provider: 'codex', pluginId: 'sample@market'), absent(.notInstalled));
    });

    test("reads plugin state under the provider's probe environment", () async {
      var disposed = 0;
      final (:introspector, :calls) = introspectorAnswering(
        codexList,
        environmentForProvider: (provider) async =>
            ProviderProbeEnvironment({'PROVIDER': provider}, dispose: () async => disposed++),
      );

      final reads = await Future.wait([
        introspector.pluginState(provider: 'codex', pluginId: 'sample@market'),
        introspector.pluginState(provider: 'codex', pluginId: 'sample@market'),
      ]);

      expect(reads, everyElement(installed('0.31.0', .enabled)));
      expect(calls, hasLength(1), reason: 'concurrent reads of one plugin share a probe');
      expect(calls.single.$2, {'PROVIDER': 'codex'});
      expect(disposed, 1);

      final split = introspectorAnswering(
        codexList,
        environmentForProvider: (_) async => ProviderProbeEnvironment(
          const {'CODEX_HOME': '/mirror'},
          pluginEnvironment: const {'CODEX_HOME': '/operator'},
        ),
      );
      await split.introspector.pluginState(provider: 'codex', pluginId: 'sample@market');
      expect(split.calls.single.$2, {'CODEX_HOME': '/operator'});
    });

    test('a Claude provider without user settings sees no user-scope plugin', () async {
      final (:introspector, :calls) = introspectorAnswering(claudeList);

      expect(
        await introspector.pluginState(
          provider: 'claude',
          pluginId: 'andthen@andthen',
          providerOptions: const {'inherit_user_settings': false},
        ),
        absent(.hiddenBySettings),
      );
      expect(calls, isEmpty);
    });

    test('a Codex provider without the system home hides a plugin its home does not carry', () async {
      const options = {'use_system_codex_home': false};
      expect(
        await introspectorAnswering('{"installed": [], "available": []}').introspector
            .pluginState(provider: 'codex', pluginId: 'sample@market', providerOptions: options),
        absent(.hiddenBySettings),
      );
      expect(
        await introspectorAnswering(codexList).introspector
            .pluginState(provider: 'codex', pluginId: 'sample@market', providerOptions: options),
        installed('0.31.0', .enabled),
        reason: 'a stored subscription makes the option void and the mirrored plugin visible',
      );
    });

    test('an unrecognised plugin list shape fails the probe with its output', () async {
      for (final (provider, output) in [
        ('claude', 'No plugins installed.'),
        ('claude', codexList),
        ('claude', '[{"id": "sample@market", "version": 32, "scope": "user", "enabled": true}]'),
        ('claude', '[{"id": "sample@market", "version": "0.32.0", "enabled": true}]'),
        ('codex', claudeList),
        ('codex', '{"installed": [{"pluginId": "sample@market", "version": "0.32.0", "enabled": true}]}'),
      ]) {
        await expectLater(
          introspectorAnswering(output).introspector.pluginState(provider: provider, pluginId: 'sample@market'),
          throwsA(isA<StateError>().having((error) => error.message, 'message', contains(output.trim()))),
          reason: '$provider: $output',
        );
      }
    });

    test('a failed plugin list command fails the probe with its output', () async {
      await expectLater(
        introspectorAnswering(
          'broken marketplace',
          exitCode: 1,
        ).introspector.pluginState(provider: 'codex', pluginId: 'sample@market'),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            allOf(contains('exit code 1'), contains('broken marketplace')),
          ),
        ),
      );
    });
  });
}
