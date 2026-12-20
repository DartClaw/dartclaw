import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_acp/dartclaw_acp.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show CapturingFakeProcess, FakeCodexProcess, defaultCommandProbe, noOpDelay;
import 'package:test/test.dart';

final class ContinuityClaudeWire {
  final Directory root;
  final processes = <CapturingFakeProcess>[];
  final arguments = <List<String>>[];
  final directories = <String?>[];
  final contexts = <HarnessTurnContext>[];
  final grants = <HarnessTurnContext, List<String>?>{};
  var drove = 0;

  new(this.root);

  final _seen = <CapturingFakeProcess, int>{};
  final _requests = <({CapturingFakeProcess process, Map<String, dynamic> frame})>[];

  List<({CapturingFakeProcess process, Map<String, dynamic> frame})> get requests {
    for (final process in processes) {
      final frames = process.capturedStdinJson;
      for (final frame in frames.skip(_seen[process] ?? 0)) {
        if (frame['type'] == 'user') _requests.add((process: process, frame: frame));
      }
      _seen[process] = frames.length;
    }
    return List.unmodifiable(_requests);
  }

  ClaudeCodeHarness harness({
    List<String>? allowedTools,
    Map<String, String> environment = const {},
    GuardChain? guards,
    HistoryConfig historyConfig = const HistoryConfig.defaults(),
    Future<void> Function(List<String>)? beforeSpawn,
  }) => _RecordingClaudeHarness(
    onContext: (context) {
      if (context == null) return;
      contexts.add(context);
      grants[context] = allowedTools;
    },
    cwd: root.path,
    environment: {'ANTHROPIC_API_KEY': 'synthetic-key', ...environment},
    declaredCanonicalTools: allowedTools,
    providerOptions: allowedTools == null ? const {} : const {'permissionMode': 'default'},
    guardChain: guards,
    historyConfig: historyConfig,
    commandProbe: (_, _) async => ProcessResult(0, 0, '2.1.346', ''),
    delayFactory: (_) async {},
    processFactory: (_, args, {workingDirectory, environment, includeParentEnvironment = true}) async {
      await beforeSpawn?.call(args);
      final process = CapturingFakeProcess(stdoutController: StreamController<List<int>>(), completeExitOnKill: true);
      processes.add(process);
      arguments.add(List.of(args));
      directories.add(workingDirectory);
      scheduleMicrotask(() => process.emitStdout(jsonEncode({'type': 'control_response', 'response': {}})));
      return process;
    },
  );

  Future<void> waitForNextRequest() =>
      Stream<void>.periodic(const Duration(milliseconds: 4)).take(750).firstWhere((_) => requests.length > drove);

  Future<void> loseProcessDuringRequest() async {
    await waitForNextRequest();
    requests[drove++].process.exit(91);
  }

  Future<({TurnOutcome outcome, String text, List<Map<String, dynamic>> blocks})> drive(
    Future<TurnOutcome> turn,
    String response, {
    bool compact = false,
    Map<String, dynamic>? structured,
    int inputTokens = 0,
    int outputTokens = 0,
    Future<void> Function(CapturingFakeProcess process)? beforeReply,
  }) async {
    await Future.any([
      waitForNextRequest(),
      turn.then<void>((outcome) {
        if (requests.length <= drove) fail('Turn ended before provider input: ${outcome.errorMessage}');
      }),
    ]);
    final (:text, :blocks) = await replyNext(
      response,
      compact: compact,
      structured: structured,
      inputTokens: inputTokens,
      outputTokens: outputTokens,
      beforeReply: beforeReply,
    );
    return (outcome: await turn, text: text, blocks: blocks);
  }

  Future<({String text, List<Map<String, dynamic>> blocks})> replyNext(
    String response, {
    bool compact = false,
    Map<String, dynamic>? structured,
    int inputTokens = 0,
    int outputTokens = 0,
    Future<void> Function(CapturingFakeProcess process)? beforeReply,
  }) async {
    await waitForNextRequest();
    final (:process, :frame) = requests[drove++];
    final args = arguments[processes.indexOf(process)];
    final resumeIndex = args.indexOf('--resume');
    final native = resumeIndex == -1 ? 'native-${processes.indexOf(process) + 1}' : args[resumeIndex + 1];
    process.emitStdout(jsonEncode({'type': 'system', 'subtype': 'init', 'session_id': native}));
    if (compact) process.emitStdout(jsonEncode({'type': 'system', 'subtype': 'compact_boundary', 'pre_tokens': 100}));
    await beforeReply?.call(process);
    process.emitStdout(
      jsonEncode({
        'type': 'result',
        'result': response,
        'is_error': false,
        'session_id': native,
        'structured_output': ?structured,
        'usage': {'input_tokens': inputTokens, 'output_tokens': outputTokens},
      }),
    );
    final content = (frame['message'] as Map<String, dynamic>)['content'];
    final blocks = content is List ? content.cast<Map<String, dynamic>>() : <Map<String, dynamic>>[];
    final text = content is String ? content : blocks.first['text'] as String;
    return (text: text, blocks: blocks);
  }
}

final class _RecordingClaudeHarness extends ClaudeCodeHarness implements HarnessTurnContextSink {
  new({
    required this.onContext,
    required super.cwd,
    required super.environment,
    super.declaredCanonicalTools,
    super.providerOptions,
    super.guardChain,
    super.historyConfig,
    super.commandProbe,
    super.delayFactory,
    super.processFactory,
  });

  final void Function(HarnessTurnContext?) onContext;

  @override
  void setTurnContext(HarnessTurnContext? context) {
    super.setTurnContext(context);
    onContext(context);
  }
}

final class ContinuityCodexWire {
  final Directory root;
  final processes = <FakeCodexProcess>[];
  final _seen = <FakeCodexProcess, int>{};
  final opened = <String>[];
  final resumed = <String>[];
  final startFrames = <Map<String, dynamic>>[];
  final inputs = <Map<String, dynamic>>[];
  final contexts = <HarnessTurnContext>[];

  new(this.root);

  Iterable<String> get threadInstructions => startFrames.map((frame) => frame['developerInstructions'] as String);

  CodexHarness harness() => _RecordingCodexHarness(
    onContext: (context) {
      if (context != null) contexts.add(context);
    },
    cwd: root.path,
    processFactory: (_, args, {workingDirectory, environment, includeParentEnvironment = true}) async {
      final process = FakeCodexProcess(completeExitOnKill: true);
      processes.add(process);
      return process;
    },
    commandProbe: defaultCommandProbe,
    delayFactory: noOpDelay,
    platformCapabilities: PlatformCapabilities(environment: {'HOME': root.path}),
  );

  Future<({T outcome, String text, List<Map<String, dynamic>> blocks})> drive<T extends Object>(
    Future<T> turn,
    String response, {
    bool compact = false,
    bool unavailable = false,
    void Function(FakeCodexProcess process, String threadId, String turnId)? beforeReply,
    bool settle = true,
    FutureOr<String> Function()? replyFor,
  }) async {
    var text = '';
    var blocks = <Map<String, dynamic>>[];
    T? settled;
    (Object, StackTrace)? failure;
    unawaited(
      turn.then<void>(
        (outcome) => settled = outcome,
        onError: (Object error, StackTrace trace) => failure = (error, trace),
      ),
    );
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (settled == null && failure == null && DateTime.now().isBefore(deadline)) {
      for (final process in processes) {
        final frames = process.sentMessages;
        final count = _seen[process] ?? 0;
        for (final frame in frames.skip(count)) {
          final params = (frame['params'] as Map<String, dynamic>?) ?? const <String, dynamic>{};
          switch (frame['method']) {
            case 'initialize':
              process.emitInitializeResponse(id: frame['id'] as Object);
            case 'thread/start':
              final id = 'thread-${opened.length + 1}';
              opened.add(id);
              startFrames.add(params);
              process.emitThreadStartResponse(id: frame['id'] as Object, threadId: id);
            case 'thread/resume':
              final id = params['threadId'] as String;
              resumed.add(id);
              if (unavailable) {
                process.emitLine({
                  'id': frame['id'],
                  'error': {'code': -32000, 'message': 'session not found'},
                });
              } else {
                process.emitThreadStartResponse(id: frame['id'] as Object, threadId: id);
              }
            case 'turn/start':
              inputs.add(params);
              blocks = (params['input'] as List<Object?>).cast<Map<String, dynamic>>();
              text = blocks.first['text'] as String;
              final threadId = params['threadId'] as String;
              final turnId = 'turn-${inputs.length}';
              process.emitLine({
                'method': 'turn/started',
                'params': {
                  'threadId': threadId,
                  'turn': {'id': turnId},
                },
              });
              if (compact) emitCompaction(process, threadId, turnId, 'compaction');
              beforeReply?.call(process, threadId, turnId);
              if (!settle) continue;
              process.emitItemCompleted('agentMessage', 'reply-${inputs.length}', {
                'text': await replyFor?.call() ?? response,
                'phase': 'final_answer',
              });
              process.emitTurnCompleted(inputTokens: 2, outputTokens: 3);
          }
        }
        _seen[process] = frames.length;
      }
      await Future<void>.delayed(const Duration(milliseconds: 4));
    }
    if (failure case (final error, final trace)) Error.throwWithStackTrace(error, trace);
    if (settled case final result?) return (outcome: result, text: text, blocks: blocks);
    fail(
      'Timed out waiting for Codex turn. Last methods: ${processes.lastOrNull?.sentMessages.map((f) => f['method'])}',
    );
  }
}

void emitCompaction(FakeCodexProcess process, String threadId, String turnId, String itemId) {
  process.emitLine({
    'method': 'item/completed',
    'params': {
      'threadId': threadId,
      'turnId': turnId,
      'item': {'type': 'contextCompaction', 'id': itemId},
    },
  });
}

final class ContinuityAcpWire {
  final Directory root;
  final sessions = <String>[];
  final process = CapturingFakeProcess(completeExitOnKill: true);
  var _seen = 0;

  new(this.root);

  AcpHarness harness() => AcpHarness(
    cwd: root.path,
    processFactory: (_, args, {workingDirectory, environment, includeParentEnvironment = true}) async => process,
  );

  Future<void> start(AcpHarness harness) async {
    final starting = harness.start();
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (process.capturedStdinJson.isEmpty && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 4));
    }
    final init = process.capturedStdinJson.single;
    expect(init['method'], 'initialize');
    process.emitStdout(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': init['id'],
        'result': {'protocolVersion': 1},
      }),
    );
    _seen = 1;
    await starting;
  }

  Future<String> drive(Future<TurnOutcome> turn, String response) async {
    String? prompt;
    TurnOutcome? settled;
    unawaited(turn.then((outcome) => settled = outcome));
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (settled == null && DateTime.now().isBefore(deadline)) {
      final frames = process.capturedStdinJson;
      for (final frame in frames.skip(_seen)) {
        if (frame['id'] == null) continue;
        final Object? result;
        switch (frame['method']) {
          case 'initialize':
            result = {'protocolVersion': 1};
          case 'session/new':
            final id = 'acp-${sessions.length + 1}';
            sessions.add(id);
            result = {'sessionId': id};
          case 'session/prompt':
            final params = frame['params'] as Map<String, dynamic>;
            expect(params['sessionId'], sessions.last);
            prompt = params['prompt'] as String;
            result = {'text': response};
          default:
            result = <String, Object?>{};
        }
        process.emitStdout(jsonEncode({'jsonrpc': '2.0', 'id': frame['id'], 'result': result}));
      }
      _seen = frames.length;
      await Future<void>.delayed(const Duration(milliseconds: 4));
    }
    expect(settled?.status, TurnStatus.completed);
    return prompt!;
  }
}

final class _RecordingCodexHarness extends CodexHarness implements HarnessTurnContextSink {
  new({
    required this.onContext,
    required super.cwd,
    super.processFactory,
    super.commandProbe,
    super.delayFactory,
    super.platformCapabilities,
  });

  final void Function(HarnessTurnContext?) onContext;

  @override
  void setTurnContext(HarnessTurnContext? context) {
    super.setTurnContext(context);
    onContext(context);
  }
}
