part of 'turn_runner.dart';

enum IsolatedEvidenceStatus { ready, unavailable, capacity, budget, timeout, cancelled, changed, invalid, failed }

typedef IsolatedEvidenceResult = ({IsolatedEvidenceStatus status, Map<String, dynamic>? payload, TurnResult? result});

/// Runs one schema-bound evidence request with a fresh process and no work tools or transcript.
Future<IsolatedEvidenceResult> runIsolatedEvidenceTurn({
  required ExecutionCoordinator executions,
  required Session source,
  required String provider,
  required ExecutionPolicy policy,
  required String? agentName,
  required TurnProvenance? provenance,
  required String? directory,
  required String? model,
  required String? effort,
  required String purpose,
  required String input,
  required String prompt,
  required Map<String, dynamic> schema,
  required Future<bool> Function() stillAllowed,
  required Duration deadline,
  required int outputTokens,
  bool typedOnly = false,
  double? spendLimit,
  void Function()? onDispatch,
  Future<Object?>? cancellation,
  SessionLockTimerFactory timerFactory = Timer.new,
}) async {
  final stop = Completer<IsolatedEvidenceStatus>();
  final timer = timerFactory(deadline, () {
    if (!stop.isCompleted) stop.complete(IsolatedEvidenceStatus.timeout);
  });
  unawaited(
    cancellation?.then((_) {
      if (!stop.isCompleted) stop.complete(IsolatedEvidenceStatus.cancelled);
    }),
  );
  final request = ExecutionRequest(
    surface: ExecutionSurface.recovery,
    providerId: provider,
    policy: policy,
    sessionId: TurnRunner._uuid.v4(),
    retention: ConversationRetention.process,
    admission: ExecutionAdmission.failFast,
    provenance: provenance,
    logicalAgentId: TurnRunner._harnessAgentId(agentName),
    workspace: source.workspace,
    directory: directory,
    allowedTools: const [],
    yieldToForeground: spendLimit == null
        ? null
        : () {
            if (!stop.isCompleted) stop.complete(IsolatedEvidenceStatus.cancelled);
          },
    spawnEnvironment: {
      'CLAUDE_CODE_MAX_OUTPUT_TOKENS': '$outputTokens',
      'CLAUDE_CODE_MAX_RETRIES': '0',
      'CLAUDE_CODE_DISABLE_CLAUDE_MDS': '1',
      'CLAUDE_CODE_DISABLE_AUTO_MEMORY': '1',
      'CLAUDE_CODE_DISABLE_ATTACHMENTS': '1',
      if (spendLimit != null) ...{claudeSpendLimitEnv: '$spendLimit', 'MAX_STRUCTURED_OUTPUT_RETRIES': '0'},
    },
  );
  final stopwatch = Stopwatch()..start();

  IsolatedEvidenceResult unavailable(IsolatedEvidenceStatus status, [TurnResult? result]) =>
      (status: status, payload: null, result: result);
  Future<void> requireAuthority() async {
    if (stop.isCompleted || !await stillAllowed() || stop.isCompleted) {
      throw const _ProviderResumeRefused('The authority to send evidence changed before dispatch');
    }
    onDispatch?.call();
  }

  Future<IsolatedEvidenceResult> run() async {
    ExecutionLease? lease;
    final turnId = TurnRunner._uuid.v4();
    try {
      if (stop.isCompleted) return unavailable(await stop.future);
      lease = await executions.acquire(request);
      if (lease == null) return unavailable(IsolatedEvidenceStatus.capacity);
      final runner = lease.runner;
      final worker = runner.harness;
      if (spendLimit != null && worker is! ClaudeCodeHarness) return unavailable(IsolatedEvidenceStatus.unavailable);
      if (!worker.supportsNoWorkTools) return unavailable(IsolatedEvidenceStatus.unavailable);
      final constrainedSchema = runner._harnessOutputSchema(schema, !typedOnly);
      if (constrainedSchema == null) return unavailable(IsolatedEvidenceStatus.unavailable);
      if (worker is ClaudeCodeHarness) {
        worker.setTurnContext(
          HarnessTurnContext(
            sessionId: request.sessionId,
            turnId: turnId,
            agentName: agentName ?? 'main',
            source: purpose,
            verifyBeforeDispatch: requireAuthority,
          ),
        );
      } else {
        await requireAuthority();
      }
      if (stop.isCompleted) return unavailable(await stop.future);
      runner._installTurnPolicy(request.sessionId, turnId, const [], true, allowClaudeStructuredOutput: true);
      final tracker = runner._usageTracker;
      await tracker?.admit(
        turnId,
        timestamp: DateTime.now(),
        sessionId: source.retention.isDurable ? source.id : null,
        agentName: purpose,
        provider: provider,
        evidence: true,
      );
      if (stop.isCompleted) return unavailable(await stop.future);
      final pending = worker
          .turn(
            sessionId: request.sessionId,
            agentId: request.logicalAgentId,
            messages: [
              {'role': 'user', 'content': input},
            ],
            systemPrompt: prompt,
            directory: directory,
            model: model,
            effort: effort,
            maxTurns: 1,
            outputSchema: constrainedSchema,
          )
          .then<TurnResult?>((result) async {
            await tracker?.record(
              UsageEvent(
                timestamp: DateTime.now(),
                sessionId: source.id,
                agentName: purpose,
                inputTokens: result.inputTokens,
                outputTokens: result.outputTokens,
                tokenUsageComplete: result.tokenUsageComplete,
                durationMs: stopwatch.elapsedMilliseconds,
              ),
              attemptId: turnId,
              result: result,
              reportsCost: worker.supportsCostReporting,
            );
            return result;
          });
      final result = await Future.any([pending, stop.future.then<TurnResult?>((_) => null)]);
      if (result == null) return unavailable(await stop.future);
      if (result.isError || result.isCancelled) return unavailable(IsolatedEvidenceStatus.failed, result);
      if (result.outputTokens > outputTokens) return unavailable(IsolatedEvidenceStatus.invalid, result);
      Map<String, dynamic>? payload = worker.supportsStructuredOutput ? result.structuredOutput : null;
      if (result.finalText case final String body when !worker.supportsStructuredOutput) {
        if (utf8.encode(body).length > 8 * 1024) return unavailable(IsolatedEvidenceStatus.invalid, result);
        final decoded = jsonDecode(body);
        payload = decoded is Map<String, dynamic> ? decoded : null;
      }
      return payload == null
          ? unavailable(IsolatedEvidenceStatus.invalid, result)
          : (status: IsolatedEvidenceStatus.ready, payload: payload, result: result);
    } on BudgetExhaustedException {
      return unavailable(IsolatedEvidenceStatus.budget);
    } on UnsupportedHarnessCapabilityException {
      return unavailable(IsolatedEvidenceStatus.unavailable);
    } on _ProviderResumeRefused {
      return unavailable(IsolatedEvidenceStatus.changed);
    } on FormatException {
      return unavailable(IsolatedEvidenceStatus.invalid);
    } catch (_) {
      return unavailable(IsolatedEvidenceStatus.failed);
    } finally {
      if (lease != null) {
        try {
          await lease.release();
        } finally {
          lease.runner._clearTurnPolicy(request.sessionId, turnId);
        }
      }
    }
  }

  try {
    // Keep ownership through release so the fire cannot start another worker during teardown.
    if (spendLimit != null) return await run();
    return await Future.any([run(), stop.future.then(unavailable)]);
  } finally {
    timer.cancel();
  }
}
