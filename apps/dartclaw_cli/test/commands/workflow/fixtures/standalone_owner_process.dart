import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_cli/src/commands/workflow/workflow_resume_command.dart';
import 'package:dartclaw_cli/src/commands/workflow/workflow_run_command.dart';
import 'package:dartclaw_cli/src/commands/workflow/workflow_status_command.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:dartclaw_workflow/testing.dart';

/// An agent that never reads stdin, so it outlives an owner killed with SIGKILL.
///
/// Every agent appends `start <attempt> <item> <pid>` to the journal. One that
/// hangs then appends `<pid> <seq>` until signalled, or until the journal's
/// directory is gone.
const _agentScript = r'''
printf 'start %s %s %s\n' "$2" "$3" "$$" >> "$1"
[ "$4" = hang ] || exit 0
seq=0
while printf '%s %s\n' "$$" "$seq" >> "$1"; do
  seq=$((seq + 1))
  sleep 0.05
done
''';

/// `<data dir> <journal> <command> [args...]` runs one standalone workflow
/// command on the file-backed store. Under `run` the agent of item `beta` hangs.
Future<void> main(List<String> arguments) async {
  final [dataDir, journal, ...command] = arguments;
  final config = DartclawConfig(
    agent: const AgentConfig(provider: 'claude'),
    server: ServerConfig(port: 0, dataDir: dataDir, claudeExecutable: Platform.resolvedExecutable),
  );
  final environment = {'HOME': dataDir, 'PATH': Platform.environment['PATH'] ?? ''};
  final harnessFactory = HarnessFactory()
    ..register('claude', (config) => _ProcessHarness(config.processFactory, journal, command.first));
  final runner = CommandRunner<void>('dartclaw', 'test')
    ..addCommand(
      WorkflowRunCommand(
        config: config,
        environment: environment,
        reachabilityProbe: (_) async => false,
        harnessFactory: harnessFactory,
        providerAuthPreflight: FakeProviderAuthPreflight(),
        skillIntrospector: FakeSkillIntrospector({}),
      ),
    )
    ..addCommand(
      WorkflowResumeCommand(
        config: config,
        environment: environment,
        reachabilityProbe: (_) async => false,
        harnessFactory: harnessFactory,
        providerAuthPreflight: FakeProviderAuthPreflight(),
        skillIntrospector: FakeSkillIntrospector({}),
      ),
    )
    ..addCommand(WorkflowStatusCommand(config: config, environment: environment));
  await runner.run(command);
}

/// Runs each turn as one agent process and settles when that process exits.
class _ProcessHarness extends FakeAgentHarness {
  new(this._processFactory, this._journal, this._attempt)
    : super(supportsStructuredOutput: true, supportsSessionContinuity: true);

  final ProcessFactory? _processFactory;
  final String _journal;
  final String _attempt;

  @override
  Future<TurnResult> turn({
    required String sessionId,
    required List<Map<String, dynamic>> messages,
    required String systemPrompt,
    String? agentId,
    Map<String, dynamic>? mcpServers,
    String? providerSessionId,
    bool requestProviderSessionResume = false,
    String? directory,
    String? model,
    String? effort,
    int? maxTurns,
    Map<String, dynamic>? outputSchema,
  }) async {
    // The host asks for a step's declared outputs in a turn of its own, which is not a dispatch.
    if (outputSchema != null) {
      return const TurnResult(
        structuredOutput: {
          'outputs': {
            'items': ['alpha', 'beta'],
          },
          'step_outcome': {'outcome': 'succeeded', 'reason': 'listed'},
        },
      );
    }
    final startProcess = _processFactory;
    if (startProcess == null) throw StateError('The composition gave the harness no process factory');
    final item = RegExp(r'work on (\w+)').firstMatch('${messages.last['content']}')!.group(1)!;
    final hangs = _attempt == 'run' && item == 'beta';
    final agent = await startProcess('sh', [
      '-c',
      _agentScript,
      'agent',
      _journal,
      _attempt,
      item,
      hangs ? 'hang' : 'settle',
    ]);
    final code = await agent.exitCode;
    if (code != 0) throw StateError('Agent for $item exited with $code');
    return const TurnResult();
  }
}
