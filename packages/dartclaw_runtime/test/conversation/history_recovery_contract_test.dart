import 'dart:async';

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager;
import 'package:dartclaw_kernel/dartclaw_kernel.dart'
    show AgentDefinition, AgentWorkspace, SessionType, TurnLimitsConfig;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' hide TurnManager;
import 'package:dartclaw_runtime/src/concurrency/session_mutation_coordinator.dart';
import 'package:dartclaw_runtime/src/conversation/admitted_exchanges.dart';
import 'package:dartclaw_runtime/src/conversation/conversation_service.dart';
import 'package:dartclaw_runtime/src/conversation/turn_completion.dart';
import 'package:dartclaw_runtime/src/turn_manager.dart' as runtime;
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeAgentHarness;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../session_turn_manager_test_support.dart';
import 'admitted_history_fixture.dart';

void main() {
  // ADR-016 retains DartClaw's own admitted transcript across provider restarts.
  group('reopens retry edit and fork at their admitted exchange boundaries', () {
    Future<Map<String, dynamic>> responseJson(FutureOr<Response> operation, int status) async {
      final result = await operation;
      final body = await result.readAsString();
      expect(result.statusCode, status, reason: body);
      return jsonDecode(body) as Map<String, dynamic>;
    }

    Future<Map<String, dynamic>> mutate(
      AdmittedHistoryFixture fixture,
      String path,
      Map<String, Object?> body,
      int status,
    ) => responseJson(
      fixture.handler(
        Request(
          'POST',
          Uri.parse('http://localhost$path'),
          headers: const {'content-type': 'application/json', 'accept': 'application/json'},
          body: jsonEncode(body),
        ),
      ),
      status,
    );

    test('clear between retry lookup and admission retires the retry and its link', () async {
      final fixture = AdmittedHistoryFixture()..open();
      addTearDown(fixture.dispose);
      final id = (await fixture.sessions.createSession()).id;
      final original = await responseJson(fixture.send(id, 'before clear', 'original'), 202);
      await fixture.harness.turnInvoked;
      fixture.harness.completeSuccess(const TurnResult(stopReason: 'cancelled'));
      await fixture.turns.waitForOutcome(id, original['turn_id'] as String);
      final conversation = fixture.conversation;
      await conversation.drain();
      final reset = SessionResetService(sessions: fixture.sessions, messages: fixture.messages)
        ..bindConversationClear(mutations: conversation.mutations, clear: conversation.clearForReset);
      final gate = Completer<void>();
      final blocked = conversation.mutations.run(id, () => gate.future);
      final retry = conversation.retry(
        sessionId: id,
        sourceAttemptId: original['attempt_id'] as String,
        mutationId: 'again',
      );
      await pumpEventQueue();
      final cleared = reset.resetSession(id);
      gate.complete();
      await blocked;
      await expectLater(
        retry,
        throwsA(isA<ConversationMutationException>().having((e) => e.code, 'code', 'STALE_CONVERSATION_LIFETIME')),
      );
      await cleared;
      await fixture.restart();
      expect(await fixture.messages.getMessages(id), isEmpty);
      expect((await fixture.conversation.snapshot(id)).findBranch('again'), isNull);
    });

    test('retries once with the original input in the same conversation', () async {
      final fixture = AdmittedHistoryFixture()..open();
      addTearDown(fixture.dispose);
      final parent = (await fixture.sessions.createSession()).id;
      const file = '93b10f1a-149f-4e06-9b06-e6d50de6bc15';
      await fixture.stage(parent, file, 'retry.png', [4, 5, 6]);
      final original = await responseJson(fixture.send(parent, 'retry text', 'original', attachmentId: file), 202);
      await fixture.harness.turnInvoked;
      fixture.harness.emit(DeltaEvent('cancelled partial'));
      await pumpEventQueue();
      fixture.harness.completeSuccess(const TurnResult(stopReason: 'cancelled'));
      final originalTurn = original['turn_id'] as String;
      expect((await fixture.turns.waitForOutcome(parent, originalTurn)).status, TurnStatus.cancelled);
      await fixture.conversation.drain();
      final route = "/api/sessions/$parent/attempts/${original['attempt_id']}/retry";
      final retry = await mutate(fixture, route, {'mutation_id': 'retry-once'}, 202);
      await fixture.harness.turnInvoked;
      expect(fixture.harness.lastMessages, hasLength(1));
      expect(fixture.harness.lastMessages!.single['content'], allOf(startsWith('retry text'), contains('retry.png')));
      expect(fixture.harness.lastMessages!.single['images'], [
        {'mediaType': 'image/png', 'data': 'BAUG'},
      ]);
      await fixture.finish(parent, retry['turn_id'] as String, 'retry answer');

      await fixture.restart();
      final repeated = await mutate(fixture, route, {'mutation_id': 'retry-once'}, 200);
      expect(repeated['attempt_id'], retry['attempt_id']);
      expect(repeated['message_id'], retry['message_id']);
      expect(fixture.harness.turnCallCount, 0);
      final state = await fixture.sessions.getConversationState(parent);
      expect(state.findSubmission('original')!.workState, ConversationWorkState.cancelled);
      expect(state.findSubmission('retry-once')!.workState, ConversationWorkState.completed);

      final followUp = await responseJson(fixture.send(parent, 'following retry', 'follow-retry'), 202);
      await fixture.harness.turnInvoked;
      expect(fixture.harness.lastMessages!.map((entry) => entry['content']), [
        allOf(startsWith('retry text'), contains('retry.png')),
        'retry answer',
        'following retry',
      ]);
      await fixture.finish(parent, followUp['turn_id'] as String, 'done');
    });

    for (final kind in [ConversationBranchKind.edit, ConversationBranchKind.fork]) {
      for (final retirement in ['cleared', 'deleted']) {
        test('replaying an interrupted ${kind.name} cannot restore a $retirement branch after restart', () async {
          final fixture = AdmittedHistoryFixture()..open();
          addTearDown(() async {
            fixture.harness.completeError(StateError('Test teardown'));
            await fixture.dispose();
          });
          final parent = (await fixture.sessions.createSession()).id;
          for (final id in ['first', 'second']) {
            final sent = await responseJson(fixture.send(parent, id, id), 202);
            await fixture.harness.turnInvoked;
            await fixture.finish(parent, sent['turn_id'] as String, 'answer to $id');
          }
          final editing = kind == ConversationBranchKind.edit;
          final source = (await fixture.conversation.snapshot(parent)).findSubmission('second')!.messageId;
          final interrupted = ConversationService(
            sessions: fixture.sessions,
            ownerWorkspaceDir: fixture.root.path,
            messages: fixture.messages,
            turns: fixture.turns,
            mutations: fixture.conversation.mutations,
            branchFailpoint: (boundary, _) {
              if (boundary == (editing ? 'branch_edit_admitted' : 'branch_history_copied')) {
                throw StateError('interrupted branch');
              }
            },
          );
          Future<Map<String, Object?>> branch(ConversationService service) => service.branchFromMessage(
            sessionId: parent,
            sourceMessageId: source,
            mutationId: 'interrupted',
            kind: kind,
            editedMessage: editing ? 'revised' : null,
          );
          await expectLater(branch(interrupted), throwsStateError);
          final child = (await fixture.conversation.snapshot(parent)).findBranch('interrupted')!.destinationSessionId;
          if (editing) {
            await fixture.harness.turnInvoked;
            await fixture.finish(child, fixture.turns.activeTurnId(child)!, 'edited answer');
            await interrupted.drain();
          }
          final deleted = retirement == 'deleted';
          if (deleted) {
            final response = await fixture.handler(
              Request('DELETE', Uri.parse('http://localhost/api/sessions/$child')),
            );
            expect(response.statusCode, 204);
            expect(await fixture.sessions.getSession(child), isNull);
          } else {
            final reset = SessionResetService(sessions: fixture.sessions, messages: fixture.messages)
              ..bindConversationClear(mutations: interrupted.mutations, clear: interrupted.clearForReset);
            await reset.resetSession(child);
          }
          await fixture.restart();
          await expectLater(
            branch(fixture.conversation),
            throwsA(
              isA<ConversationMutationException>().having(
                (e) => e.code,
                'code',
                deleted ? 'SESSION_NOT_FOUND' : 'STALE_CONVERSATION_LIFETIME',
              ),
            ),
          );
          if (deleted) {
            expect(await fixture.sessions.getSession(child), isNull);
            expect(Directory('${fixture.root.path}/$child').existsSync(), isFalse);
          } else {
            expect(await fixture.messages.getMessages(child), isEmpty);
            expect((await fixture.conversation.snapshot(child)).findBranch('interrupted'), isNull);
          }
          expect(fixture.harness.turnCallCount, 0);
        });
      }
    }

    test('forks and edits through the same earlier completion after interrupted copy', () async {
      final fixture = AdmittedHistoryFixture()..open();
      addTearDown(fixture.dispose);
      final parent = (await fixture.sessions.createSession()).id;
      const fileA = '93b10f1a-149f-4e06-9b06-e6d50de6bc15';
      const fileB = 'e56a5299-6328-4021-957d-920db17c93e7';
      await fixture.stage(parent, fileA, 'a.png', [1, 2, 3]);
      await fixture.stage(parent, fileB, 'b.png', [4, 5, 6]);
      final a = await responseJson(fixture.send(parent, 'request A', 'a', attachmentId: fileA), 202);
      await fixture.harness.turnInvoked;
      final b = await responseJson(fixture.send(parent, 'request B', 'b', attachmentId: fileB), 202);
      expect(b['state'], 'queued');
      fixture.harness.completeSuccess(const TurnResult(finalText: 'answer A'));
      expect((await fixture.turns.waitForOutcome(parent, a['turn_id'] as String)).status, TurnStatus.completed);
      await fixture.harness.turnInvoked;
      await fixture.finish(parent, fixture.turns.activeTurnId(parent)!, 'answer B');
      final parentWork = await responseJson(fixture.send(parent, 'later parent input', 'later'), 202);
      await fixture.harness.turnInvoked;
      await fixture.send(parent, 'held parent queue', 'held');
      fixture.harness.completeSuccess(const TurnResult(stopReason: 'error', error: 'later parent failure'));
      expect((await fixture.turns.waitForOutcome(parent, parentWork['turn_id'] as String)).status, TurnStatus.failed);
      await fixture.conversation.drain();

      final originals = await fixture.messages.getMessages(parent);
      final answerA = originals.singleWhere((message) => message.content == 'answer A');
      final requestA = a['message_id'] as String;
      final requestB = b['message_id'] as String;
      final interrupted = ConversationService(
        sessions: fixture.sessions,
        ownerWorkspaceDir: fixture.root.path,
        messages: fixture.messages,
        turns: fixture.turns,
        mutations: fixture.conversation.mutations,
        branchFailpoint: (boundary, _) {
          if (boundary == 'branch_history_copied') throw StateError('interrupted during branch');
        },
      );
      await expectLater(
        interrupted.branchFromMessage(
          sessionId: parent,
          sourceMessageId: answerA.id,
          mutationId: 'fork-from-a',
          kind: ConversationBranchKind.fork,
        ),
        throwsA(isA<StateError>().having((error) => error.message, 'message', 'interrupted during branch')),
      );

      await fixture.restart();
      var state = await fixture.conversation.snapshot(parent);
      final reserved = state.findBranch('fork-from-a')!;
      final fork = await mutate(fixture, '/api/sessions/$parent/messages/${answerA.id}/branch', {
        'mutation_id': 'fork-from-a',
        'kind': 'fork',
        'conversation_revision': state.revision,
      }, 201);
      final forkId = fork['destinationSessionId'] as String;
      expect(forkId, reserved.destinationSessionId);
      expect(fork['destinationMessageId'], answerA.id);
      expect(fixture.harness.turnCallCount, 0);

      final invoked = fixture.harness.turnInvoked;
      final interruptedEdit = ConversationService(
        sessions: fixture.sessions,
        ownerWorkspaceDir: fixture.root.path,
        messages: fixture.messages,
        turns: fixture.turns,
        mutations: fixture.conversation.mutations,
        branchFailpoint: (boundary, _) {
          if (boundary == 'branch_edit_admitted') throw StateError('interrupted after edit admission');
        },
      );
      await expectLater(
        interruptedEdit.branchFromMessage(
          sessionId: parent,
          sourceMessageId: requestB,
          mutationId: 'edit-b',
          kind: ConversationBranchKind.edit,
          editedMessage: 'revised B',
        ),
        throwsA(isA<StateError>().having((error) => error.message, 'message', 'interrupted after edit admission')),
      );
      state = await fixture.conversation.snapshot(parent);
      final reservedEdit = state.findBranch('edit-b')!;
      final editId = reservedEdit.destinationSessionId;
      await invoked;
      final editInput = fixture.harness.lastMessages!;
      expect(editInput.map((entry) => entry['content']), [
        allOf(startsWith('request A'), contains('a.png')),
        'answer A',
        allOf(startsWith('revised B'), contains('b.png')),
      ]);
      expect(editInput.last['images'], [
        {'mediaType': 'image/png', 'data': 'BAUG'},
      ]);
      await fixture.finish(editId, fixture.turns.activeTurnId(editId)!, 'edited answer');

      await fixture.restart();
      state = await fixture.conversation.snapshot(parent);
      final edit = await mutate(fixture, '/api/sessions/$parent/messages/$requestB/branch', {
        'mutation_id': 'edit-b',
        'kind': 'edit',
        'message': 'revised B',
        'conversation_revision': state.revision,
      }, 201);
      final stagedEditFile = File('${fixture.root.path}/$editId/attachments/$fileB.json');
      final editedAttachment = jsonDecode(await stagedEditFile.readAsString()) as Map<String, dynamic>;
      expect(edit['destinationSessionId'], editId);
      expect(editedAttachment['owner'], 'accepted');
      expect(fixture.harness.turnCallCount, 0);
      for (final (id, key, expected) in [
        (forkId, 'fork', [requestA, answerA.id]),
        (editId, 'edit', [requestA, answerA.id, edit['destinationMessageId'] as String]),
      ]) {
        final history = await fixture.messages.getMessages(id);
        expect(history.take(expected.length).map((message) => message.id), expected);
        expect(selectAdmittedExchanges(history).first.answer.metadata, answerA.metadata);
        final turn = await responseJson(fixture.send(id, '$key follow-up', '$key-follow'), 202);
        await fixture.harness.turnInvoked;
        expect(fixture.harness.lastMessages!.map((entry) => entry['content']), [
          allOf(startsWith('request A'), contains('a.png')),
          'answer A',
          if (key == 'edit') ...[allOf(startsWith('revised B'), contains('b.png')), 'edited answer'],
          '$key follow-up',
        ]);
        await fixture.finish(id, turn['turn_id'] as String, '$key answer');
      }
      final removedFile = await fixture.handler(
        Request('DELETE', Uri.parse('http://localhost/api/sessions/$forkId/attachments/$fileA')),
      );
      expect(removedFile.statusCode, 409);

      final forkState = await fixture.conversation.snapshot(forkId);
      final nestedEdit = await mutate(fixture, '/api/sessions/$forkId/messages/$requestA/branch', {
        'mutation_id': 'edit-fork-original',
        'kind': 'edit',
        'message': 'revised copied A',
        'conversation_revision': forkState.revision,
      }, 201);
      await fixture.harness.turnInvoked;
      expect(fixture.harness.lastMessages!.single['images'], [
        {'mediaType': 'image/png', 'data': 'AQID'},
      ]);
      final nestedId = nestedEdit['destinationSessionId'] as String;
      await fixture.finish(nestedId, fixture.turns.activeTurnId(nestedId)!, 'nested answer');

      final parentMessages = await fixture.messages.getMessages(parent);
      expect(parentMessages.map((message) => message.id), originals.map((message) => message.id));
      expect(selectAdmittedExchanges(parentMessages).map((exchange) => exchange.request.id), [requestA, requestB]);
    });
  });

  late Directory root;
  late SessionService sessions;
  late MessageService messages;
  late FakeAgentHarness worker;
  late FakeTurnManager turns;
  late ConversationService conversation;
  late String sessionId;

  setUp(() async {
    root = Directory.systemTemp.createTempSync('dartclaw_history_recovery_');
    sessions = SessionService(baseDir: root.path);
    messages = MessageService(baseDir: root.path);
    worker = FakeAgentHarness();
    turns = FakeTurnManager(messages, worker);
    conversation = ConversationService(
      sessions: sessions,
      ownerWorkspaceDir: sessions.baseDir,
      messages: messages,
      turns: turns,
      mutations: SessionMutationCoordinator(),
    );
    sessionId = (await sessions.createSession()).id;
  });

  tearDown(() async {
    await messages.dispose();
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  test('retry links one new attempt while source input context and partial output stay unchanged', () async {
    final source = await conversation.submit(
      sessionId: sessionId,
      submissionId: 'source',
      revisionId: 'source-r1',
      message: 'Original request',
      attachments: const [],
      references: const [
        {'type': 'task', 'id': 'retained-task', 'label': 'Retained task'},
      ],
    );
    final partial = await messages.insertMessage(sessionId: sessionId, role: 'assistant', content: 'Partial output');
    var state = await sessions.getConversationState(sessionId);
    final failed = source.submission.copyWith(
      workState: ConversationWorkState.failed,
      detail: 'provider failed',
      updatedAt: DateTime.utc(2026, 9, 14),
    );
    state = state.put(failed);
    await sessions.updateConversationState(sessionId, state);
    turns.releaseTurn(sessionId, failed.turnId!);
    final sourceBytes = await File('${root.path}/$sessionId/messages.ndjson').readAsBytes();
    final sourceMessageCount = (await messages.getMessages(sessionId)).length;

    await expectLater(
      conversation.retry(sessionId: sessionId, sourceAttemptId: 'missing-attempt', mutationId: 'missing-retry'),
      throwsA(isA<ConversationMutationException>().having((error) => error.code, 'code', 'ATTEMPT_NOT_FOUND')),
    );
    var completedState = await sessions.getConversationState(sessionId);
    completedState = completedState.put(
      failed.copyWith(workState: ConversationWorkState.completed, updatedAt: DateTime.utc(2026, 9, 14, 1)),
    );
    await sessions.updateConversationState(sessionId, completedState);
    await expectLater(
      conversation.retry(sessionId: sessionId, sourceAttemptId: failed.attemptId!, mutationId: 'success-retry'),
      throwsA(isA<ConversationMutationException>().having((error) => error.code, 'code', 'ATTEMPT_NOT_RETRYABLE')),
    );
    await sessions.updateConversationState(sessionId, completedState.put(failed));

    final staleReference = ConversationService(
      sessions: sessions,
      ownerWorkspaceDir: sessions.baseDir,
      messages: messages,
      turns: turns,
      mutations: SessionMutationCoordinator(),
      referenceValidator: (_) async =>
          throw const ConversationMutationException(409, 'REFERENCE_UNAVAILABLE', 'Retained reference is unavailable'),
    );
    await expectLater(
      staleReference.retry(sessionId: sessionId, sourceAttemptId: failed.attemptId!, mutationId: 'stale-retry'),
      throwsA(isA<ConversationMutationException>().having((error) => error.code, 'code', 'REFERENCE_UNAVAILABLE')),
    );
    expect(await messages.getMessages(sessionId), hasLength(sourceMessageCount));

    final rawHandler = sessionRoutes(sessions, messages, turns, ownerWorkspaceDir: sessions.baseDir).call;
    final branchAdminHandler = localAdminMiddleware()(rawHandler);
    final sessionsBeforeStaleBranch = (await sessions.listSessions()).map((session) => session.id).toSet();
    final revisionBeforeStaleBranch = (await sessions.getConversationState(sessionId)).revision;
    final missingRevision = await branchAdminHandler(
      Request(
        'POST',
        Uri.parse('http://localhost/api/sessions/$sessionId/messages/${source.submission.messageId}/branch'),
        headers: const {'content-type': 'application/json'},
        body: jsonEncode({'mutation_id': 'missing-revision-branch', 'kind': 'fork'}),
      ),
    );
    expect(missingRevision.statusCode, 400);
    final staleRevision = await branchAdminHandler(
      Request(
        'POST',
        Uri.parse('http://localhost/api/sessions/$sessionId/messages/${source.submission.messageId}/branch'),
        headers: const {'content-type': 'application/json'},
        body: jsonEncode({
          'mutation_id': 'stale-revision-branch',
          'kind': 'fork',
          'conversation_revision': revisionBeforeStaleBranch - 1,
        }),
      ),
    );
    expect(staleRevision.statusCode, 409);
    expect((await sessions.listSessions()).map((session) => session.id).toSet(), sessionsBeforeStaleBranch);
    expect((await sessions.getConversationState(sessionId)).findBranch('stale-revision-branch'), isNull);
    final unauthorized = await rawHandler(
      Request(
        'POST',
        Uri.parse('http://localhost/api/sessions/$sessionId/attempts/${failed.attemptId}/retry'),
        headers: const {'content-type': 'application/json'},
        body: jsonEncode({'mutation_id': 'unauthorized-retry'}),
      ),
    );
    expect(unauthorized.statusCode, 403);
    expect(await messages.getMessages(sessionId), hasLength(sourceMessageCount));

    final beforeRetry = await conversation.snapshot(sessionId);
    final originalContext = source.submission.admittedContext!;
    await conversation.updateContext(
      sessionId: sessionId,
      expectedRevision: beforeRetry.revision,
      projectId: originalContext.projectId,
      directory: originalContext.directory,
      provider: originalContext.provider,
      model: 'next-turn-model',
    );
    final retry = await conversation.retry(
      sessionId: sessionId,
      sourceAttemptId: failed.attemptId!,
      mutationId: 'retry-1',
    );
    final repeated = await conversation.retry(
      sessionId: sessionId,
      sourceAttemptId: failed.attemptId!,
      mutationId: 'retry-1',
    );

    final current = await conversation.snapshot(sessionId);
    expect(retry.submission.message, 'Original request');
    expect(retry.submission.admittedContext?.toJson(), originalContext.toJson());
    expect(current.nextContext?.model, 'next-turn-model');
    expect(retry.submission.attemptId, isNotNull);
    expect(retry.submission.attemptId, isNot(failed.attemptId));
    expect(repeated.submission.messageId, retry.submission.messageId);
    expect(current.findSubmission('source')?.workState, ConversationWorkState.failed);
    expect((await messages.getMessage(sessionId, partial.id))?.content, 'Partial output');
    expect(current.findBranch('retry-1')?.sourceAttemptId, failed.attemptId);
    await expectLater(
      conversation.retry(sessionId: sessionId, sourceAttemptId: 'different-attempt', mutationId: 'retry-1'),
      throwsA(isA<ConversationMutationException>().having((error) => error.code, 'code', 'HISTORY_IDENTITY_CONFLICT')),
    );
    final currentBytes = await File('${root.path}/$sessionId/messages.ndjson').readAsBytes();
    expect(currentBytes.sublist(0, sourceBytes.length), sourceBytes);

    final adminHandler = localAdminMiddleware()(rawHandler);
    final replayResponse = await adminHandler(
      Request(
        'POST',
        Uri.parse('http://localhost/api/sessions/$sessionId/attempts/${failed.attemptId}/retry'),
        headers: const {'content-type': 'application/json'},
        body: jsonEncode({'mutation_id': 'retry-1'}),
      ),
    );
    expect(replayResponse.statusCode, 200);
    final replayBody = jsonDecode(await replayResponse.readAsString()) as Map<String, dynamic>;
    expect(replayBody['warning'], contains('external tool effects'));
  });

  test('fork copies the visible completed prefix without admitting interleaved queued input', () async {
    final first = await conversation.submit(
      sessionId: sessionId,
      submissionId: 'visible-first',
      revisionId: 'visible-first-r1',
      message: 'Visible input',
      attachments: const [],
      references: const [],
    );
    final queued = await conversation.submit(
      sessionId: sessionId,
      submissionId: 'hidden-queued',
      revisionId: 'hidden-queued-r1',
      message: 'Private unsent queued input',
      attachments: const [],
      references: const [],
    );
    expect(queued.submission.workState, ConversationWorkState.queued);
    final response = await messages.insertMessage(
      sessionId: sessionId,
      role: 'assistant',
      content: 'Visible result',
      metadata: TurnCompletion.encode(
        first.submission.messageId,
        first.submission.turnId!,
        TurnStatus.completed,
        position: 1,
      ),
    );
    final state = await sessions.getConversationState(sessionId);
    await sessions.updateConversationState(
      sessionId,
      state.put(first.submission.copyWith(workState: ConversationWorkState.completed)),
    );
    final sourceBytes = await File('${root.path}/$sessionId/messages.ndjson').readAsBytes();
    final branch = await conversation.branchFromMessage(
      sessionId: sessionId,
      sourceMessageId: response.id,
      mutationId: 'visible-prefix-fork',
      kind: ConversationBranchKind.fork,
    );
    final destinationId = branch['destinationSessionId'] as String;
    expect((await messages.getMessages(destinationId)).map((message) => message.content), [
      'Visible input',
      'Visible result',
    ]);
    expect((await sessions.getConversationState(destinationId)).queue, isEmpty);
    expect(
      (await sessions.getConversationState(sessionId)).findSubmission('hidden-queued')?.workState,
      ConversationWorkState.queued,
    );
    expect(await File('${root.path}/$sessionId/messages.ndjson').readAsBytes(), sourceBytes);
  });

  test('edit and fork preserve source lineage eligibility and explicit destination boundaries', () async {
    const attachmentId = '00000000-0000-4000-8000-000000000101';
    final attachmentBytes = utf8.encode('branch attachment');
    final attachmentDirectory = Directory('${root.path}/$sessionId/attachments')..createSync(recursive: true);
    await File('${attachmentDirectory.path}/$attachmentId.data').writeAsBytes(attachmentBytes);
    await File('${attachmentDirectory.path}/$attachmentId.json').writeAsString(
      jsonEncode({
        'id': attachmentId,
        'filename': 'branch.txt',
        'mediaType': 'text/plain',
        'size': attachmentBytes.length,
        'digest': 'sha256:${sha256.convert(attachmentBytes)}',
        'state': 'ready',
      }),
    );
    final source = await conversation.submit(
      sessionId: sessionId,
      submissionId: 'branch-source',
      revisionId: 'branch-source-r1',
      message: 'Original prompt',
      attachments: const [
        {'id': attachmentId},
      ],
      references: const [],
    );
    var state = await sessions.getConversationState(sessionId);
    state = state.put(
      source.submission.copyWith(workState: ConversationWorkState.completed, updatedAt: DateTime.utc(2026, 9, 14)),
    );
    await sessions.updateConversationState(sessionId, state);
    turns.releaseTurn(sessionId, source.submission.turnId!);
    final answer = await messages.insertMessage(
      sessionId: sessionId,
      role: 'assistant',
      content: 'Original answer',
      metadata: TurnCompletion.encode(
        source.submission.messageId,
        source.submission.turnId!,
        TurnStatus.completed,
        position: 1,
      ),
    );
    final sourceBytes = await File('${root.path}/$sessionId/messages.ndjson').readAsBytes();

    await expectLater(
      conversation.branchFromMessage(
        sessionId: sessionId,
        sourceMessageId: '00000000-0000-4000-8000-000000000099',
        mutationId: 'missing-branch',
        kind: ConversationBranchKind.fork,
      ),
      throwsA(isA<ConversationMutationException>().having((error) => error.code, 'code', 'MESSAGE_NOT_FOUND')),
    );
    var activeState = await sessions.getConversationState(sessionId);
    activeState = activeState.put(
      source.submission.copyWith(workState: ConversationWorkState.running, updatedAt: DateTime.utc(2026, 9, 14, 1)),
    );
    await sessions.updateConversationState(sessionId, activeState);
    await expectLater(
      conversation.branchFromMessage(
        sessionId: sessionId,
        sourceMessageId: answer.id,
        mutationId: 'active-branch',
        kind: ConversationBranchKind.fork,
      ),
      throwsA(isA<ConversationMutationException>().having((error) => error.code, 'code', 'MESSAGE_NOT_COMPLETE')),
    );
    await sessions.updateConversationState(
      sessionId,
      activeState.put(
        source.submission.copyWith(workState: ConversationWorkState.completed, updatedAt: DateTime.utc(2026, 9, 14, 2)),
      ),
    );

    final branchRevision = (await sessions.getConversationState(sessionId)).revision;
    final fork = await conversation.branchFromMessage(
      sessionId: sessionId,
      sourceMessageId: answer.id,
      mutationId: 'fork-1',
      kind: ConversationBranchKind.fork,
      expectedRevision: branchRevision,
    );
    final forkRepeat = await conversation.branchFromMessage(
      sessionId: sessionId,
      sourceMessageId: answer.id,
      mutationId: 'fork-1',
      kind: ConversationBranchKind.fork,
      expectedRevision: branchRevision,
    );
    expect(forkRepeat['destinationSessionId'], fork['destinationSessionId']);
    final sessionsAfterFork = (await sessions.listSessions()).map((session) => session.id).toSet();
    await expectLater(
      conversation.branchFromMessage(
        sessionId: sessionId,
        sourceMessageId: answer.id,
        mutationId: 'stale-new-fork',
        kind: ConversationBranchKind.fork,
        expectedRevision: branchRevision,
      ),
      throwsA(
        isA<ConversationMutationException>().having((error) => error.code, 'code', 'STALE_CONVERSATION_REVISION'),
      ),
    );
    expect((await sessions.listSessions()).map((session) => session.id).toSet(), sessionsAfterFork);
    expect((await sessions.getConversationState(sessionId)).findBranch('stale-new-fork'), isNull);
    await expectLater(
      conversation.branchFromMessage(
        sessionId: sessionId,
        sourceMessageId: source.submission.messageId,
        mutationId: 'fork-1',
        kind: ConversationBranchKind.fork,
      ),
      throwsA(isA<ConversationMutationException>().having((error) => error.code, 'code', 'HISTORY_IDENTITY_CONFLICT')),
    );
    final forkMessages = await messages.getMessages(fork['destinationSessionId']! as String);
    expect(forkMessages.map((message) => message.content), ['Original prompt', 'Original answer']);
    expect(
      await File('${root.path}/${fork['destinationSessionId']}/attachments/$attachmentId.data').readAsBytes(),
      attachmentBytes,
    );

    final edit = await conversation.branchFromMessage(
      sessionId: sessionId,
      sourceMessageId: source.submission.messageId,
      mutationId: 'edit-1',
      kind: ConversationBranchKind.edit,
      editedMessage: 'Edited prompt',
    );
    final editMessages = await messages.getMessages(edit['destinationSessionId']! as String);
    expect(editMessages.last.content, 'Edited prompt');
    expect(await File('${root.path}/$sessionId/messages.ndjson').readAsBytes(), sourceBytes);

    await expectLater(
      conversation.branchFromMessage(
        sessionId: sessionId,
        sourceMessageId: answer.id,
        mutationId: 'edit-invalid',
        kind: ConversationBranchKind.edit,
        editedMessage: 'invalid',
      ),
      throwsA(isA<ConversationMutationException>().having((error) => error.code, 'code', 'EDIT_SOURCE_INVALID')),
    );

    final staleReference = ConversationService(
      sessions: sessions,
      ownerWorkspaceDir: sessions.baseDir,
      messages: messages,
      turns: turns,
      mutations: SessionMutationCoordinator(),
      referenceValidator: (_) async =>
          throw const ConversationMutationException(409, 'REFERENCE_UNAVAILABLE', 'Retained reference is unavailable'),
    );
    var sourceWithReference = await sessions.getConversationState(sessionId);
    sourceWithReference = sourceWithReference.put(
      source.submission.copyWith(
        workState: ConversationWorkState.completed,
        references: const [
          {'type': 'file', 'id': 'removed.txt', 'label': 'removed.txt'},
        ],
        updatedAt: DateTime.utc(2026, 9, 14, 3),
      ),
    );
    await sessions.updateConversationState(sessionId, sourceWithReference);
    await expectLater(
      staleReference.branchFromMessage(
        sessionId: sessionId,
        sourceMessageId: source.submission.messageId,
        mutationId: 'stale-edit',
        kind: ConversationBranchKind.edit,
        editedMessage: 'Edited stale prompt',
      ),
      throwsA(isA<ConversationMutationException>().having((error) => error.code, 'code', 'UNKNOWN_REFERENCE')),
    );
    await expectLater(
      staleReference.branchFromMessage(
        sessionId: sessionId,
        sourceMessageId: source.submission.messageId,
        mutationId: 'stale-fork',
        kind: ConversationBranchKind.fork,
      ),
      throwsA(isA<ConversationMutationException>().having((error) => error.code, 'code', 'UNKNOWN_REFERENCE')),
    );

    final rawHandler = sessionRoutes(sessions, messages, turns, ownerWorkspaceDir: sessions.baseDir).call;
    final unauthorized = await rawHandler(
      Request(
        'POST',
        Uri.parse('http://localhost/api/sessions/$sessionId/messages/${source.submission.messageId}/branch'),
        headers: const {'content-type': 'application/json'},
        body: jsonEncode({'mutation_id': 'unauthorized-branch', 'kind': 'fork'}),
      ),
    );
    expect(unauthorized.statusCode, 403);

    for (final type in [
      SessionType.archive,
      SessionType.channel,
      SessionType.cron,
      SessionType.task,
      SessionType.logicalAgent,
    ]) {
      final ineligible = await sessions.createSession(type: type);
      final message = await messages.insertMessage(sessionId: ineligible.id, role: 'user', content: 'Cannot branch');
      await expectLater(
        conversation.branchFromMessage(
          sessionId: ineligible.id,
          sourceMessageId: message.id,
          mutationId: 'ineligible-${type.name}',
          kind: ConversationBranchKind.fork,
        ),
        throwsA(isA<ConversationMutationException>().having((error) => error.code, 'code', 'BRANCH_UNAVAILABLE')),
      );
    }

    final configuredWorkspace = AgentWorkspace.managed(
      agentId: 'research',
      dataDir: root.path,
      ownerWorkspaceDir: '${root.path}/workspace',
    );
    final configured = await sessions.createSession(provider: 'stale-provider', workspace: configuredWorkspace);
    final configuredRequest = await messages.insertMessage(
      sessionId: configured.id,
      role: 'user',
      content: 'Configured request',
    );
    final configuredMessage = await messages.insertMessage(
      sessionId: configured.id,
      role: 'assistant',
      content: 'Configured history',
      metadata: TurnCompletion.encode(configuredRequest.id, 'configured-turn', TurnStatus.completed, position: 1),
    );
    final configuredTurns = runtime.TurnManager(
      messages: messages,
      worker: worker,
      behavior: BehaviorFileService(workspaceDir: root.path),
      sessions: sessions,
      turnLimits: const TurnLimitsConfig.defaults(),
      agentDefinitions: (agentId) => {
        'research': AgentDefinition(
          id: 'research',
          description: 'Research',
          prompt: '',
          provider: 'codex',
          workspace: configuredWorkspace,
        ),
      }[agentId],
    );
    final configuredConversation = ConversationService(
      sessions: sessions,
      ownerWorkspaceDir: sessions.baseDir,
      messages: messages,
      turns: configuredTurns,
      mutations: SessionMutationCoordinator(),
    );
    final configuredFork = await configuredConversation.branchFromMessage(
      sessionId: configured.id,
      sourceMessageId: configuredMessage.id,
      mutationId: 'configured-fork',
      kind: ConversationBranchKind.fork,
    );
    final configuredDestination = await sessions.getSession(configuredFork['destinationSessionId']! as String);
    expect(configuredDestination?.provider, 'codex');
    expect(configuredDestination?.workspace?.agentId, 'research');
    expect(configuredDestination?.workspace, configuredWorkspace);
    expect(configuredFork['destinationSessionId'], configuredDestination?.id);
    expect(SessionService.persistedPrincipal(configured), 'agent:research');
    expect(SessionService.isVisibleToPrincipal(configured, 'owner'), isTrue);
    expect(SessionService.isVisibleToPrincipal(configured, 'agent:research'), isTrue);
    expect(SessionService.isVisibleToPrincipal(configured, 'agent:peer'), isFalse);

    final restartedSessions = SessionService(baseDir: root.path);
    final restarted = await restartedSessions.getSession(configured.id);
    expect(restarted?.workspace, configuredWorkspace);
    expect(SessionService.persistedPrincipal(restarted!), 'agent:research');

    final removedTurns = runtime.TurnManager(
      messages: messages,
      worker: worker,
      behavior: BehaviorFileService(workspaceDir: root.path),
      sessions: sessions,
      turnLimits: const TurnLimitsConfig.defaults(),
      agentDefinitions: (agentId) => const <String, AgentDefinition>{}[agentId],
    );
    await expectLater(
      ConversationService(
        sessions: sessions,
        ownerWorkspaceDir: sessions.baseDir,
        messages: messages,
        turns: removedTurns,
        mutations: SessionMutationCoordinator(),
      ).branchFromMessage(
        sessionId: configured.id,
        sourceMessageId: configuredMessage.id,
        mutationId: 'removed-configured-fork',
        kind: ConversationBranchKind.fork,
      ),
      throwsA(
        isA<ConversationMutationException>()
            .having((error) => error.code, 'code', 'BRANCH_DESTINATION_UNAVAILABLE')
            .having((error) => error.message, 'message', contains('new conversation')),
      ),
    );
    final relocatedWorkspace = AgentWorkspace.managed(
      agentId: 'research',
      dataDir: '${root.path}/relocated',
      ownerWorkspaceDir: '${root.path}/relocated-workspace',
    );
    final changedTurns = runtime.TurnManager(
      messages: messages,
      worker: worker,
      behavior: BehaviorFileService(workspaceDir: root.path),
      sessions: sessions,
      turnLimits: const TurnLimitsConfig.defaults(),
      agentDefinitions: (agentId) => {
        'research': AgentDefinition(
          id: 'research',
          description: 'Research',
          prompt: '',
          provider: 'codex',
          workspace: relocatedWorkspace,
        ),
      }[agentId],
    );
    await expectLater(
      ConversationService(
        sessions: sessions,
        ownerWorkspaceDir: sessions.baseDir,
        messages: messages,
        turns: changedTurns,
        mutations: SessionMutationCoordinator(),
      ).branchFromMessage(
        sessionId: configured.id,
        sourceMessageId: configuredMessage.id,
        mutationId: 'changed-configured-fork',
        kind: ConversationBranchKind.fork,
      ),
      throwsA(
        isA<ConversationMutationException>()
            .having((error) => error.code, 'code', 'BRANCH_DESTINATION_UNAVAILABLE')
            .having((error) => error.message, 'message', contains('new conversation')),
      ),
    );
  });

  test('a clear requested during a fork runs after the complete destination is linked', () async {
    final original = await messages.insertMessage(sessionId: sessionId, role: 'user', content: 'Original');
    await TurnCompletion.persistSuccess(
      messages,
      sessionId: sessionId,
      requestId: original.id,
      turnId: 'original',
      answer: 'Confirmed',
    );
    final events = <String>[];
    final reset = SessionResetService(sessions: sessions, messages: messages)
      ..bindConversationClear(
        mutations: conversation.mutations,
        clear: (id) {
          events.add('clear');
          return conversation.clearForReset(id);
        },
      );
    late Future<String?> clear;
    final branching = ConversationService(
      sessions: sessions,
      ownerWorkspaceDir: root.path,
      messages: messages,
      turns: turns,
      mutations: conversation.mutations,
      branchFailpoint: (boundary, branch) {
        if (boundary == 'branch_destination') clear = reset.resetSession(branch.destinationSessionId);
        if (boundary == 'branch_destination_linked') events.add('linked');
      },
    );
    final result = await branching.branchFromMessage(
      sessionId: sessionId,
      sourceMessageId: original.id,
      mutationId: 'fork',
      kind: ConversationBranchKind.fork,
    );
    final child = result['destinationSessionId']! as String;
    expect(await clear, child);
    expect(events, ['linked', 'clear']);
    expect((await sessions.getConversationState(child)).findBranch('fork'), isNull);
    expect(await messages.getMessages(child), isEmpty);
  });

  test('reserved branch identity resumes one exact destination after partial failure', () async {
    final source = await conversation.submit(
      sessionId: sessionId,
      submissionId: 'crash-source',
      revisionId: 'crash-source-r1',
      message: 'Original',
      attachments: const [],
      references: const [],
    );
    var state = await sessions.getConversationState(sessionId);
    state = state.put(source.submission.copyWith(workState: ConversationWorkState.completed));
    await sessions.updateConversationState(sessionId, state);
    turns.releaseTurn(sessionId, source.submission.turnId!);
    final answer = await messages.insertMessage(
      sessionId: sessionId,
      role: 'assistant',
      content: 'Answer',
      metadata: TurnCompletion.encode(
        source.submission.messageId,
        source.submission.turnId!,
        TurnStatus.completed,
        position: 1,
      ),
    );
    for (final boundary in const [
      'branch_reserved',
      'branch_destination',
      'branch_history_copied',
      'branch_destination_linked',
    ]) {
      final mutationId = 'crash-fork-$boundary';
      final originalRevision = (await sessions.getConversationState(sessionId)).revision;
      var failed = false;
      final interrupted = ConversationService(
        sessions: sessions,
        ownerWorkspaceDir: sessions.baseDir,
        messages: messages,
        turns: turns,
        mutations: SessionMutationCoordinator(),
        branchFailpoint: (reachedBoundary, _) {
          if (!failed && reachedBoundary == boundary) {
            failed = true;
            throw StateError('simulated crash at $boundary');
          }
        },
      );
      await expectLater(
        interrupted.branchFromMessage(
          sessionId: sessionId,
          sourceMessageId: answer.id,
          mutationId: mutationId,
          kind: ConversationBranchKind.fork,
          expectedRevision: originalRevision,
        ),
        throwsStateError,
      );
      final reserved = (await sessions.getConversationState(sessionId)).findBranch(mutationId)!;
      expect(reserved.completed, isFalse, reason: boundary);
      final recovered = await conversation.branchFromMessage(
        sessionId: sessionId,
        sourceMessageId: answer.id,
        mutationId: mutationId,
        kind: ConversationBranchKind.fork,
        expectedRevision: originalRevision,
      );
      expect(recovered['destinationSessionId'], reserved.destinationSessionId, reason: boundary);
      expect((await sessions.getConversationState(sessionId)).findBranch(mutationId)?.completed, isTrue);
      expect(
        (await sessions.getConversationState(reserved.destinationSessionId)).findBranch(mutationId)?.completed,
        isTrue,
      );
      expect(await messages.getMessages(reserved.destinationSessionId), hasLength(2), reason: boundary);
    }

    final dispatchesBeforeEdit = turns.executeCallCount;
    var failed = false;
    final interruptedEdit = ConversationService(
      sessions: sessions,
      ownerWorkspaceDir: sessions.baseDir,
      messages: messages,
      turns: turns,
      mutations: SessionMutationCoordinator(),
      branchFailpoint: (boundary, _) {
        if (!failed && boundary == 'branch_edit_admitted') {
          failed = true;
          throw StateError('simulated edit crash');
        }
      },
    );
    await expectLater(
      interruptedEdit.branchFromMessage(
        sessionId: sessionId,
        sourceMessageId: source.submission.messageId,
        mutationId: 'crash-edit',
        kind: ConversationBranchKind.edit,
        editedMessage: 'Edited once',
      ),
      throwsStateError,
    );
    expect(turns.executeCallCount, dispatchesBeforeEdit + 1);
    final reservedEdit = (await sessions.getConversationState(sessionId)).findBranch('crash-edit')!;
    final recoveredEdit = await conversation.branchFromMessage(
      sessionId: sessionId,
      sourceMessageId: source.submission.messageId,
      mutationId: 'crash-edit',
      kind: ConversationBranchKind.edit,
      editedMessage: 'Edited once',
    );
    expect(recoveredEdit['destinationSessionId'], reservedEdit.destinationSessionId);
    final editState = await sessions.getConversationState(reservedEdit.destinationSessionId);
    expect(editState.submissions.where((claim) => claim.submissionId == 'crash-edit'), hasLength(1));
    expect(
      (await messages.getMessages(reservedEdit.destinationSessionId)).where((item) => item.content == 'Edited once'),
      hasLength(1),
    );
    expect(turns.executeCallCount, dispatchesBeforeEdit + 1);
  });
}
