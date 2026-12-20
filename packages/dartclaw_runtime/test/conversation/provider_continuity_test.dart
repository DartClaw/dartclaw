import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/behavior/behavior_file_service.dart';
import 'package:dartclaw_runtime/src/conversation/admitted_exchanges.dart';
import 'package:dartclaw_runtime/src/concurrency/session_mutation_coordinator.dart';
import 'package:dartclaw_runtime/src/conversation/conversation_service.dart';
import 'package:dartclaw_runtime/src/runtime/channel_turn_attachments.dart';
import 'package:dartclaw_runtime/src/turn_runner.dart';
import 'package:dartclaw_runtime/src/execution_coordinator.dart';
import 'package:dartclaw_runtime/src/turn_manager.dart' show TurnManager;
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeGuard;
import 'package:logging/logging.dart';
import 'package:test/test.dart';

import 'provider_continuity_fixture.dart';

void main() {
  test('keeps compatible context across speaker changes on Claude', () async {
    final fixture = _Conversation();
    final wire = ContinuityClaudeWire(fixture.root);
    final runner = fixture.runner(wire.harness());
    final session = await fixture.sessions.createSession(type: SessionType.channel);

    final frames = [
      await wire.drive(
        fixture.request(runner, session.id, 'first request', sender: 'U001'),
        'first answer',
        compact: true,
      ),
      await wire.drive(fixture.request(runner, session.id, 'second request', sender: 'U002'), 'second answer'),
      await wire.drive(fixture.request(runner, session.id, 'third request', sender: 'U001'), 'third answer'),
    ];
    expect(wire.requests.map((request) => request.process).toSet(), hasLength(1));
    expect(frames.map((frame) => frame.text), [
      '[Channel sender {"id":"U001","name":"Alex"}]\nfirst request',
      '[Channel sender {"id":"U002","name":"Alex"}]\nsecond request',
      '[Channel sender {"id":"U001","name":"Alex"}]\nthird request',
    ]);
    final changed = await wire.drive(
      fixture.request(runner, session.id, 'fourth request', sender: 'U002', instructions: 'NEW INSTRUCTIONS'),
      'fourth answer',
    );
    expect(wire.requests.map((request) => request.process).toSet(), hasLength(2));
    expect(changed.text, contains('third answer'));
    expect(changed.text, endsWith('\nfourth request'));
    expect(wire.arguments.last.join(' '), isNot(contains('Alex')));

    final otherWorkspace = await fixture.root.createTemp('other-workspace-');
    final moved = await wire.drive(
      fixture.request(
        runner,
        session.id,
        'fifth request',
        sender: 'U001',
        instructions: 'NEW INSTRUCTIONS',
        directory: otherWorkspace.path,
      ),
      'fifth answer',
    );
    expect(wire.requests.map((request) => request.process).toSet(), hasLength(3));
    expect(wire.directories.last, otherWorkspace.path);
    expect(moved.text, contains('fourth answer'));
    final otherAgent = await wire.drive(
      fixture.request(
        runner,
        session.id,
        'sixth request',
        sender: 'U002',
        instructions: 'NEW INSTRUCTIONS',
        directory: otherWorkspace.path,
        agent: 'secondary',
      ),
      'sixth answer',
    );
    expect(wire.requests.map((request) => request.process).toSet(), hasLength(4));
    expect(otherAgent.text, contains('fifth answer'));
  });

  test('keeps compatible context across speaker changes on Codex', () async {
    final fixture = _Conversation();
    final wire = ContinuityCodexWire(fixture.root);
    final runner = fixture.runner(wire.harness(), provider: 'codex');
    final session = await fixture.sessions.createSession(type: SessionType.channel);
    final inputs = <String>[];
    for (final (index, sender) in ['U001', 'U002', 'U001'].indexed) {
      final result = await wire.drive(
        fixture.request(runner, session.id, 'request $index', sender: sender),
        'answer $index',
        compact: index == 0,
      );
      expect(result.outcome.status, TurnStatus.completed);
      inputs.add(result.text);
    }
    expect(wire.opened, ['thread-1']);
    expect(inputs, [
      '[Channel sender {"id":"U001","name":"Alex"}]\nrequest 0',
      '[Channel sender {"id":"U002","name":"Alex"}]\nrequest 1',
      '[Channel sender {"id":"U001","name":"Alex"}]\nrequest 2',
    ]);
    expect(wire.threadInstructions.single, isNot(contains('Alex')));
    final changed = await wire.drive(
      fixture.request(runner, session.id, 'changed', sender: 'U002', instructions: 'NEW INSTRUCTIONS'),
      'new answer',
    );
    expect(wire.opened, ['thread-1', 'thread-2']);
    expect(changed.text, contains('answer 2'));
  });

  test('resumes a durable Codex thread or refuses an unavailable handle without dispatch', () async {
    final fixture = _Conversation();
    final wire = ContinuityCodexWire(fixture.root);
    final session = await fixture.sessions.createSession();
    final first = await wire.drive(
      fixture.request(fixture.runner(wire.harness(), provider: 'codex'), session.id, 'earlier', durable: true),
      'original answer',
    );
    expect(first.outcome.status, TurnStatus.completed, reason: first.outcome.errorMessage);
    expect(first.outcome.providerSessionId, 'thread-1');
    expect(wire.startFrames.single['ephemeral'], isNull);
    final resumed = await wire.drive(
      fixture.request(
        fixture.runner(wire.harness(), provider: 'codex'),
        session.id,
        'only the active request',
        resume: 'thread-1',
        withImage: true,
      ),
      'active answer',
    );
    expect(wire.resumed, ['thread-1']);
    expect(resumed.text, 'only the active request');
    expect(resumed.blocks.last, {'type': 'image', 'url': 'data:image/png;base64,AQID'});
    final count = wire.inputs.length;
    final unavailable = await wire.drive(
      fixture.request(
        fixture.runner(wire.harness(), provider: 'codex'),
        session.id,
        'do not dispatch',
        resume: 'thread-1',
      ),
      'unused',
      unavailable: true,
    );
    expect(unavailable.outcome.status, TurnStatus.failed);
    expect(wire.resumed, ['thread-1', 'thread-1']);
    expect(wire.opened, ['thread-1']);
    expect(wire.inputs, hasLength(count));
  });

  test('rebuilds a lost worker and ACP opens a fresh session on each request', () async {
    final fixture = _Conversation();
    final claude = ContinuityClaudeWire(fixture.root);
    final acp = ContinuityAcpWire(fixture.root);
    final session = await fixture.sessions.createSession(type: SessionType.channel);
    final lostRunner = fixture.runner(claude.harness());
    await claude.drive(fixture.request(lostRunner, session.id, 'earlier question', sender: 'U001'), 'earlier reply');
    final interrupted = fixture.request(lostRunner, session.id, 'uncertain request', sender: 'U001');
    await claude.loseProcessDuringRequest();
    expect((await interrupted).status, TurnStatus.failed);
    expect(claude.requests, hasLength(2));
    final hostReplay = await claude.drive(
      fixture.request(fixture.runner(claude.harness()), session.id, 'cold question', sender: 'U002'),
      'cold reply',
    );
    expect(claude.requests, hasLength(3));
    expect(hostReplay.text, isNot(contains('uncertain request')));
    expect(hostReplay.text, contains('[Channel sender {"id":"U001","name":"Alex"}]\nearlier question'));
    expect(hostReplay.text, contains('[assistant]: earlier reply'));
    expect(hostReplay.text, endsWith('[Channel sender {"id":"U002","name":"Alex"}]\ncold question'));
    final harness = acp.harness();
    await acp.start(harness);
    final runner = fixture.runner(harness, provider: 'acp');
    final acpInput = await acp.drive(fixture.request(runner, session.id, 'ACP question', sender: 'U001'), 'ACP reply');
    expect(acpInput, contains('cold reply'));
    expect(acpInput, endsWith('ACP question'));
    final updated = await acp.drive(fixture.request(runner, session.id, 'ACP follow-up', sender: 'U002'), 'Done');
    expect(updated, contains('[assistant]: ACP reply'));
    expect(updated, endsWith('ACP follow-up'));
    expect(acp.sessions, ['acp-1', 'acp-2']);
    final refusal = await fixture.request(runner, session.id, 'refuse ACP resume', sender: 'U002', resume: 'acp-2');
    expect(refusal.status, TurnStatus.failed);
    expect(acp.sessions, hasLength(2));
  });

  test('rejects stale provider context before a request can disclose it after narrowing a row', () async {
    final fixture = _Conversation();
    final wire = ContinuityCodexWire(fixture.root);
    final runner = fixture.runner(wire.harness(), provider: 'codex');
    final affected = await fixture.sessions.createSession(type: SessionType.channel);
    final unaffected = await fixture.sessions.createSession(type: SessionType.channel);
    final old = await wire.drive(
      fixture.request(runner, affected.id, 'initial question', sender: 'U001', durable: true),
      'prior private material',
    );
    expect(old.outcome.status, TurnStatus.completed, reason: old.outcome.errorMessage);
    expect(old.outcome.providerSessionId, 'thread-1');
    await wire.drive(fixture.request(runner, unaffected.id, 'other initial', sender: 'U003'), 'other answer');
    final refused = await fixture.request(
      fixture.runner(wire.harness(), provider: 'codex'),
      affected.id,
      'must never arrive',
      sender: 'U001',
      scope: 'narrowed',
      resume: 'thread-1',
    );
    expect(refused.status, TurnStatus.failed);
    expect(wire.resumed, isEmpty);
    final next = await wire.drive(
      fixture.request(runner, affected.id, 'safe follow-up', sender: 'U002', scope: 'narrowed'),
      'safe answer',
    );
    final other = await wire.drive(fixture.request(runner, unaffected.id, 'other follow-up', sender: 'U003'), 'reply');
    expect(next.text, '[Channel sender {"id":"U002","name":"Alex"}]\nsafe follow-up');
    expect(other.text, '[Channel sender {"id":"U003","name":"Alex"}]\nother follow-up');
    expect(wire.opened, ['thread-1', 'thread-2', 'thread-3']);
    expect(wire.inputs.map((input) => input['threadId']), ['thread-1', 'thread-2', 'thread-3', 'thread-2']);
  });

  test('rebuilds the returning provider with the intervening correction', () async {
    final fixture = _Conversation();
    final claude = ContinuityClaudeWire(fixture.root);
    final codex = ContinuityCodexWire(fixture.root);
    final worker = claude.harness();
    final primary = fixture.runner(worker);
    final coordinator = ExecutionCoordinator(
      providerCapacities: const {'codex': 1},
      primary: primary,
      createWorker: (_) async => fixture.runner(codex.harness(), provider: 'codex'),
      admitExecution: (request) => primary.admitTurn(request.sessionId, isHumanInput: request.isHumanInput),
      releaseAdmission: primary.releaseAdmission,
    );
    final manager = TurnManager.fromCoordinator(
      coordinator: coordinator,
      turnLimits: const TurnLimitsConfig.defaults(),
      sessions: fixture.sessions,
    );
    final conversation = ConversationService(
      sessions: fixture.sessions,
      messages: fixture.messages,
      turns: manager,
      mutations: SessionMutationCoordinator(),
      ownerWorkspaceDir: fixture.root.path,
    );
    addTearDown(() async {
      await conversation.beginShutdown();
      await coordinator.dispose();
      await conversation.drain();
    });
    final session = await fixture.sessions.createSession(provider: 'claude');

    Future<TurnOutcome> send(String id, String text) async {
      final result = await conversation.submit(
        sessionId: session.id,
        submissionId: id,
        revisionId: '$id-revision',
        message: text,
        attachments: const [],
        references: const [],
      );
      return manager.waitForOutcome(session.id, result.submission.turnId!);
    }

    Future<ConversationState> select(String provider, String model) async => conversation.updateContext(
      sessionId: session.id,
      expectedRevision: (await conversation.snapshot(session.id)).revision,
      projectId: null,
      directory: fixture.root.path,
      provider: provider,
      model: model,
    );

    await select('claude', 'haiku');
    final active = send('first', 'Propose Monday.');
    await claude.waitForNextRequest();
    final firstArgs = claude.arguments.last;
    expect(firstArgs[firstArgs.indexOf('--model') + 1], 'haiku');
    final changed = await select('codex', 'test-codex');
    expect(changed.currentContext?.provider, 'claude');
    expect(changed.nextContext?.provider, 'codex');
    final first = await claude.drive(active, 'The planned day is Monday.');
    expect(first.outcome.status, TurnStatus.completed);
    expect(first.text, 'Propose Monday.');
    await conversation.drain();
    final correction = await codex.drive(
      send('correction', 'Change the day to Thursday.'),
      'The current day is Thursday.',
    );
    expect(correction.outcome.status, TurnStatus.completed);
    expect(codex.inputs.single['model'], 'test-codex');
    expect(codex.inputs.single['cwd'], fixture.root.resolveSymbolicLinksSync());
    expect(correction.text, contains('[assistant]: The planned day is Monday.'));
    await conversation.drain();

    await select('claude', 'haiku');
    final returning = await claude.drive(send('returning', 'What is the current day?'), 'Thursday.');
    expect(returning.outcome.status, TurnStatus.completed);
    expect(claude.requests.map((request) => request.process).toSet(), hasLength(2));
    expect(claude.arguments.last, isNot(contains('--resume')));
    expect(codex.resumed, isEmpty);
    expect('The current day is Thursday.'.allMatches(returning.text), hasLength(1));
    expect('What is the current day?'.allMatches(returning.text), hasLength(1));

    await conversation.drain();
    await manager.resetSessionContinuity(session.id);
    await conversation.clearForReset(session.id);
    final reset = await claude.drive(send('reset', 'Only this request'), 'Understood.');
    expect(reset.outcome.status, TurnStatus.completed);
    expect(reset.text, 'Only this request');
    await conversation.drain();
    final warm = await claude.drive(send('warm', 'Next after reset'), 'Still here.');
    claude.processes.last.exit(91);
    await pumpEventQueue();
    expect(worker.state, WorkerState.crashed);
    expect(warm.text, 'Next after reset');
  });

  test('resumes Claude without sending the prior exchange again', () async {
    final fixture = _Conversation();
    final wire = ContinuityClaudeWire(fixture.root);
    final session = await fixture.sessions.createSession();
    final first = await wire.drive(
      fixture.request(fixture.runner(wire.harness()), session.id, 'earlier request', durable: true),
      'earlier answer',
    );
    expect(first.outcome.providerSessionId, 'native-1');
    final resumed = await wire.drive(
      fixture.request(
        fixture.runner(wire.harness()),
        session.id,
        'active request',
        resume: 'native-1',
        withImage: true,
      ),
      'active answer',
    );
    expect(wire.arguments.last.skip(wire.arguments.last.indexOf('--resume')).first, '--resume');
    expect(wire.arguments.last[wire.arguments.last.indexOf('--resume') + 1], 'native-1');
    expect(wire.arguments.last, isNot(contains('--no-session-persistence')));
    expect(resumed.text, 'active request');
    expect(resumed.blocks, hasLength(2));
    expect(resumed.blocks.last['type'], 'image');
  });

  test('rejects stale provider context before a request can disclose it', () async {
    final fixture = _Conversation();
    final wire = ContinuityClaudeWire(fixture.root);
    final session = await fixture.sessions.createSession();
    final diagnosticMessages = <String>[];
    final records = Logger.root.onRecord.listen((record) {
      if (record.message.startsWith('Provider input:')) diagnosticMessages.add(record.message);
    });
    addTearDown(records.cancel);
    final runner = fixture.runner(
      wire.harness(),
      guards: GuardChain(
        guards: [
          FakeGuard(
            name: 'outbound',
            evaluator: (context) => context.hookPoint == 'beforeAgentSend' && context.messageContent == 'blocked secret'
                ? GuardVerdict.block('test refusal')
                : GuardVerdict.pass(),
          ),
        ],
      ),
    );
    final first = await wire.drive(fixture.request(runner, session.id, 'first request', durable: true), 'valid answer');
    expect(first.outcome.status, TurnStatus.completed);
    final blocked = await wire.drive(
      fixture.request(runner, session.id, 'second request', resume: 'native-1'),
      'blocked secret',
    );
    expect(blocked.outcome.status, TurnStatus.failed);
    final before = wire.requests.length;
    final refused = await fixture.request(
      fixture.runner(wire.harness()),
      session.id,
      'must never be sent',
      resume: 'native-1',
    );
    expect(refused.status, TurnStatus.failed);
    expect(refused.errorMessage, contains('resume'));
    expect(wire.requests, hasLength(before));
    final cold = await wire.drive(fixture.request(runner, session.id, 'new request'), 'new answer');
    expect(cold.text, contains('valid answer'));
    expect(cold.text, isNot(contains('blocked secret')));
    expect(cold.text, isNot(contains('second request')));
    expect(cold.text, endsWith('\nnew request'));
    expect(
      diagnosticMessages,
      contains('Provider input: session=${session.id}, path=refused, reason=unverified native coverage'),
    );
    expect(diagnosticMessages.join('\n'), isNot(contains('blocked secret')));
    expect(diagnosticMessages.join('\n'), isNot(contains('must never be sent')));
  });

  test('rebuilds live provider context after the response contract refuses an answer', () async {
    final fixture = _Conversation();
    final wire = ContinuityClaudeWire(fixture.root);
    final runner = fixture.runner(wire.harness());
    final session = await fixture.sessions.createSession(type: SessionType.logicalAgent);

    final first = await wire.drive(fixture.request(runner, session.id, 'first request', durable: true), 'valid answer');
    expect(first.outcome.providerSessionId, 'native-1');

    final refused = await wire.drive(
      fixture.request(
        runner,
        session.id,
        'second request',
        durable: true,
        checkResponse: (response) async => (error: 'Response exceeds the caller limit', content: response),
      ),
      'refused answer',
    );
    expect(refused.text, 'second request');
    final followUp = await wire.drive(fixture.request(runner, session.id, 'third request'), 'new answer');
    expect(wire.processes, hasLength(2));
    expect(followUp.text, contains('valid answer'));
    expect(followUp.text, isNot(contains('refused answer')));
    expect(followUp.text, endsWith('third request'));
    expect(refused.outcome.status, TurnStatus.failed);
    expect(refused.outcome.providerSessionId, isNull);
  });

  test('refuses obsolete native context when effective operator grants change', () async {
    final fixture = _Conversation();
    final wire = ContinuityClaudeWire(fixture.root);
    final session = await fixture.sessions.createSession();
    var policy = 'initial grants';
    final runner = fixture.runner(wire.harness(), providerPolicyScope: (_) => policy);
    final first = await wire.drive(fixture.request(runner, session.id, 'first request', durable: true), 'first answer');
    expect(first.outcome.providerSessionId, 'native-1');
    policy = 'narrowed grants';
    final failed = await fixture.request(runner, session.id, 'old context request', resume: 'native-1');
    expect(failed.status, TurnStatus.failed);
    expect(wire.requests, hasLength(1));
    final newContext = await wire.drive(fixture.request(runner, session.id, 'fresh request'), 'fresh answer');
    expect(wire.processes, hasLength(2));
    expect(wire.arguments.last, isNot(contains('--resume')));
    expect(newContext.text, contains('first answer'));
    expect(newContext.text, isNot(contains('old context request')));
  });

  test('withdrawal during Claude startup stops even the first channel message', () async {
    final fixture = _Conversation();
    final wire = ContinuityClaudeWire(fixture.root);
    final session = await fixture.sessions.createSession(type: SessionType.channel);
    final runner = fixture.runner(
      wire.harness(),
      currentChannelReplayScope: (_) => wire.processes.isEmpty ? 'row-grant' : null,
    );
    final turn = fixture.request(runner, session.id, 'private request', sender: 'U001');
    await Future.any([wire.waitForNextRequest(), turn.then<void>((_) {})]);
    expect(wire.processes, hasLength(1));
    expect(wire.requests, isEmpty);
    expect((await turn).errorMessage, contains('channel grant changed'));
  });

  test('withdrawal while Codex resumes a channel thread stops the new input', () async {
    final fixture = _Conversation();
    final wire = ContinuityCodexWire(fixture.root);
    final session = await fixture.sessions.createSession(type: SessionType.channel);
    TurnRunner runner() => fixture.runner(
      wire.harness(),
      provider: 'codex',
      currentChannelReplayScope: (_) => wire.resumed.isEmpty ? 'row-grant' : null,
    );
    final first = await wire.drive(
      fixture.request(runner(), session.id, 'allowed', sender: 'U001', durable: true),
      'reply',
    );
    expect(first.outcome.providerSessionId, 'thread-1');
    final second = await wire.drive(
      fixture.request(runner(), session.id, 'private request', sender: 'U001', resume: 'thread-1'),
      'unused',
    );
    expect(wire.resumed, ['thread-1']);
    expect(wire.inputs, hasLength(1));
    expect(second.outcome.errorMessage, contains('channel grant changed'));
  });

  for (final path in ['live', 'complete live', 'native resume', 'cold']) {
    test('refuses $path Codex input when an original changes during turn accounting', () async {
      final fixture = _Conversation();
      final wire = ContinuityCodexWire(fixture.root);
      final session = await fixture.sessions.createSession();
      final clipped = path == 'live';
      if (clipped) {
        await fixture.messages.insertMessage(sessionId: session.id, role: 'user', content: 'm' * (1100 * 1024));
      }
      final ledger = _PausingDispatchLedger(filePath: '${fixture.root.path}/usage.json');
      addTearDown(ledger.dispose);
      final runner = fixture.runner(wire.harness(), provider: 'codex', kv: ledger);
      final first = await wire.drive(
        fixture.request(runner, session.id, 'first request', durable: path == 'native resume'),
        'first answer',
      );
      expect(first.outcome.status, TurnStatus.completed);
      expect(first.outcome.providerSessionId, path == 'native resume' ? 'thread-1' : null);
      expect(wire.opened, ['thread-1']);
      final window = await fixture.messages.getRecoveryOriginals(session.id);
      expect(window.complete, !clipped);
      final original = [...window.head, ...window.tail].singleWhere((message) => message.content == 'first request');
      final next = path.endsWith('live') ? runner : fixture.runner(wire.harness(), provider: 'codex', kv: ledger);

      final (entered: entered, release: release) = ledger.pauseNextWrite();
      final pending = fixture.request(next, session.id, 'follow-up', resume: first.outcome.providerSessionId);
      await entered.timeout(const Duration(seconds: 5));
      try {
        await fixture.messages.replaceMessageWithIdentity(
          sessionId: session.id,
          messageId: original.id,
          content: 'replaced original',
        );
      } finally {
        release();
      }

      final followUp = await wire.drive(pending, 'unexpected live reply');
      expect(wire.inputs, hasLength(1), reason: 'Codex must receive no frame under stale transcript authority');
      expect(followUp.outcome.status, TurnStatus.failed);
      expect(followUp.outcome.errorMessage, contains('transcript changed before provider dispatch'));
    });
  }

  test('refuses cold input when a temporary original changes during provider startup', () async {
    final fixture = _Conversation();
    final wire = ContinuityClaudeWire(fixture.root);
    final session = await fixture.sessions.createSession(retention: ConversationRetention.process);
    final first = fixture.runner(wire.harness());
    await wire.drive(fixture.request(first, session.id, 'first request'), 'first answer');
    final original = (await fixture.messages.getMessages(session.id)).first;
    final next = fixture.runner(
      wire.harness(
        beforeSpawn: (_) => fixture.messages.replaceMessageWithIdentity(
          sessionId: session.id,
          messageId: original.id,
          content: 'changed first request',
        ),
      ),
    );
    final pending = fixture.request(next, session.id, 'follow-up');
    final outcome = await Future.any([pending, wire.waitForNextRequest().then<TurnOutcome?>((_) => null)]);
    if (outcome == null) await wire.loseProcessDuringRequest();
    expect(wire.requests.length, 1);
    expect(outcome?.status, TurnStatus.failed);
    expect(outcome?.errorMessage, contains('transcript changed before provider dispatch'));
  });

  test('editing a queued request during accounting keeps the clipped live turn', () async {
    final fixture = _Conversation();
    final wire = ContinuityClaudeWire(fixture.root);
    final session = await fixture.sessions.createSession(provider: 'claude');
    await fixture.messages.insertMessage(sessionId: session.id, role: 'user', content: 'm' * (1100 * 1024));
    final ledger = _PausingDispatchLedger(filePath: '${fixture.root.path}/usage.json');
    addTearDown(ledger.dispose);
    final turns = TurnManager(
      messages: fixture.messages,
      worker: wire.harness(),
      sessions: fixture.sessions,
      behavior: BehaviorFileService(workspaceDir: fixture.root.path, personalMemoryEnabled: false),
      turnLimits: const TurnLimitsConfig.defaults(),
      kv: ledger,
    );
    final conversation = ConversationService(
      sessions: fixture.sessions,
      messages: fixture.messages,
      turns: turns,
      mutations: SessionMutationCoordinator(),
      ownerWorkspaceDir: fixture.root.path,
    );
    addTearDown(() async {
      await conversation.beginShutdown();
      await turns.executions.dispose();
      await conversation.drain();
    });
    Future<ConversationAdmission> submit(String id, String text) => conversation.submit(
      sessionId: session.id,
      submissionId: id,
      revisionId: '$id-revision',
      message: text,
      attachments: const [],
      references: const [],
    );
    final first = await submit('first', 'prior request');
    final prior = await wire.drive(turns.waitForOutcome(session.id, first.submission.turnId!), 'prior answer');
    expect(prior.outcome.status, TurnStatus.completed);
    await conversation.drain();

    final (entered: entered, release: release) = ledger.pauseNextWrite();
    final active = await submit('active', 'active request');
    try {
      await entered.timeout(const Duration(seconds: 5));
      final queued = await submit('queued', 'queued before edit');
      expect(queued.submission.workState, ConversationWorkState.queued);
      await conversation.editQueueItem(
        sessionId: session.id,
        queueId: queued.submission.queueId!,
        expectedRevision: queued.snapshot.revision,
        revisionId: 'updated-revision',
        message: 'queued after edit',
        attachments: const [],
        references: const [],
      );
    } finally {
      release();
    }

    final current = await wire.drive(turns.waitForOutcome(session.id, active.submission.turnId!), 'active answer');
    expect(current.outcome.status, TurnStatus.completed, reason: current.outcome.errorMessage);
    expect(current.text, 'active request');
    final queued = await wire.replyNext('queued answer');
    expect(queued.text, 'queued after edit');
    expect(wire.processes, hasLength(1));
  });

  for (final changed in ['channel grant', 'provider policy']) {
    test(
      'rejects stale provider context before a request can disclose it when $changed changes during dispatch',
      () async {
        final fixture = _Conversation();
        final wire = ContinuityClaudeWire(fixture.root);
        final session = await fixture.sessions.createSession(type: SessionType.channel);
        final ledger = _PausingDispatchLedger(filePath: '${fixture.root.path}/usage.json');
        addTearDown(ledger.dispose);
        String? grant = 'row-grant';
        var policy = 'original policy';
        final runner = fixture.runner(
          wire.harness(),
          kv: ledger,
          currentChannelReplayScope: (_) => grant,
          providerPolicyScope: (_) => policy,
        );
        final first = await wire.drive(
          fixture.request(runner, session.id, 'first request', sender: 'U001', durable: true),
          'earlier answer under the row',
        );
        expect(first.outcome.providerSessionId, 'native-1');

        final (entered: entered, release: release) = ledger.pauseNextWrite();
        final pending = fixture.request(runner, session.id, 'second request', sender: 'U001', resume: 'native-1');
        await entered;
        if (changed == 'channel grant') {
          grant = null;
        } else {
          policy = 'narrowed policy';
        }
        release();

        final outcome = await pending.timeout(const Duration(seconds: 1));
        expect(outcome.status, TurnStatus.failed);
        expect(outcome.errorMessage, contains('$changed changed'));
        expect(wire.requests, hasLength(1));
      },
    );
  }
}

final class _PausingDispatchLedger extends KvService {
  new({required super.filePath});

  ({Completer<void> entered, Completer<void> release})? _pause;

  ({Future<void> entered, void Function() release}) pauseNextWrite() {
    final entered = Completer<void>();
    final release = Completer<void>();
    _pause = (entered: entered, release: release);
    return (entered: entered.future, release: release.complete);
  }

  @override
  Future<void> set(String key, String value) async {
    if (_pause case final pause?) {
      _pause = null;
      pause.entered.complete();
      await pause.release.future;
    }
    await super.set(key, value);
  }
}

final class _Conversation {
  final root = Directory.systemTemp.createTempSync('dartclaw_provider_continuity_');
  late final sessions = SessionService(baseDir: root.path);
  late final messages = MessageService(baseDir: root.path, retentionForSession: sessions.retentionFor);

  new() {
    addTearDown(() async {
      await messages.dispose();
      await root.delete(recursive: true);
    });
  }

  TurnRunner runner(
    AgentHarness harness, {
    GuardChain? guards,
    String provider = 'claude',
    Object? Function(String?)? providerPolicyScope,
    String? Function(TurnProvenance?)? currentChannelReplayScope,
    KvService? kv,
  }) {
    addTearDown(harness.dispose);
    return TurnRunner(
      harness: harness,
      messages: messages,
      sessions: sessions,
      behavior: BehaviorFileService(workspaceDir: root.path, personalMemoryEnabled: false),
      turnLimits: const TurnLimitsConfig.defaults(),
      guardChain: guards,
      providerId: provider,
      providerPolicyScope: providerPolicyScope,
      currentChannelReplayScope: currentChannelReplayScope,
      kv: kv,
    );
  }

  Future<TurnOutcome> request(
    TurnRunner runner,
    String id,
    String text, {
    String? sender,
    String scope = 'row-grant',
    String instructions = 'Use the admitted conversation.',
    String? directory,
    String agent = 'main',
    bool durable = false,
    bool withImage = false,
    String? resume,
    LogicalAgentResponseCheck? checkResponse,
  }) async {
    final admitted = await messages.insertMessage(
      sessionId: id,
      role: 'user',
      content: text,
      metadata: sender == null ? null : jsonEncode({'senderId': sender, 'senderDisplayName': 'Alex'}),
    );
    final entries = sender == null
        ? [
            {...admittedUserEntry(admitted), admittedRequestIdKey: admitted.id},
          ]
        : [await channelTurnEntry(messages, active: admitted, staged: const [], replayScope: scope)];
    if (withImage) {
      entries.last['images'] = [
        {'mediaType': 'image/png', 'data': 'AQID'},
      ];
    }
    final turn = await runner.reserveTurn(
      id,
      agentName: agent,
      directory: directory,
      systemPromptOverride: instructions,
      providerSessionId: resume,
      requestProviderSessionResume: durable,
      provenance: sender == null
          ? const TurnProvenance.web()
          : TurnProvenance.channel(
              channelType: ChannelType.slack,
              sessionKey: 'slack-thread',
              senderId: sender,
              admittingRow: const AllowlistRowRef(ChannelType.slack, AllowlistKind.group, 'C001'),
              threadId: 'native-thread',
              recipientId: 'C001',
            ),
    );
    runner.executeTurn(id, turn, entries, source: sender == null ? 'web' : 'channel', checkResponse: checkResponse);
    final outcome = await runner.waitForOutcome(id, turn);
    await runner.waitForExecutionSettled(id, turn);
    return outcome;
  }
}
