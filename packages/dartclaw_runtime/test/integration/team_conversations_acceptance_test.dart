@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show McpProtocolHandler, initEmbeddedTemplates, resetTemplates;
import 'package:dartclaw_runtime/src/behavior/behavior_file_service.dart';
import 'package:dartclaw_runtime/src/conversation/admitted_exchanges.dart';
import 'package:dartclaw_runtime/src/runtime/channel_turn_attachments.dart';
import 'package:dartclaw_runtime/src/turn_runner.dart';
import 'package:logging/logging.dart';
import 'package:test/test.dart';

import '../../../dartclaw_core/test/storage/postgres_live_support.dart';
import '../conversation/provider_continuity_fixture.dart';
import '../mcp/mcp_test_support.dart';
import 'team_conversations_fixture.dart';

const _decision = 'Öresund launches Monday. Venue undecided.';
const _correction = 'Öresund launches Thursday after the Wednesday dependency. Venue undecided.';
const _sideEvidence = 'SIBLING-581';
const _dmEvidence = 'DM-632';
const _longReference = 'Long reference JETTY-ACK and the exact venue constraint.';
const _question = 'When does Öresund launch?';

void main() {
  setUpAll(initEmbeddedTemplates);
  tearDownAll(resetTemplates);

  // ADR-071 governs the work admission, ADR-072 governs the research packet and delivery.
  test('preserves the team decision through restart review and correction', () async {
    await withPostgresBackend((_, namespace) async {
      final app = await TeamServe.start(namespace);
      try {
        final elapsed = Stopwatch()..start();
        final measures = <Map<String, Object?>>[];
        int reads = app.db.reads;
        int readsFrames = 0;
        int usageRows = 0;
        final diagnostics = <String>[];
        final restoreLog = Logger.root.level;
        Logger.root.level = Level.INFO;
        final log = Logger.root.onRecord.listen((event) {
          if (event.message.startsWith('Conversation recovery: ')) diagnostics.add(event.message);
        });
        addTearDown(() async {
          Logger.root.level = restoreLog;
          await log.cancel();
        });
        Map<String, Object?> measure(String phase, {PromptJobRunDetails? fire}) {
          final usage = File('${app.directory.path}/usage.jsonl');
          final rows = usage.existsSync() ? usage.readAsLinesSync() : const <String>[];
          final current = rows.skip(usageRows).map((row) => jsonDecode(row) as Map).toList();
          final known = current.where((row) => row['token_usage_complete'] == true).toList();
          final frames = app.claude.requests.skip(readsFrames).map((request) => _frameText(request.frame)).toList();
          final row = <String, Object?>{
            'phase': phase,
            'dbReads': app.db.reads - reads,
            'synthesisCalls': frames.where((frame) => frame.contains('context_research request.')).length,
            'recoveryCalls': frames.where((frame) => frame.startsWith('{"previous_summary"')).length,
            'reportedInputTokens': known.isEmpty
                ? 'unavailable'
                : known.fold<int>(0, (sum, row) => sum + (row['input_tokens'] as int)),
            'reportedOutputTokens': known.isEmpty
                ? 'unavailable'
                : known.fold<int>(0, (sum, row) => sum + (row['output_tokens'] as int)),
            'usageRowsReported': known.length,
            'usageRowsUnavailable': current.length - known.length,
            if (fire != null) 'scheduledFindings': fire.toJson(),
            'elapsedMs': elapsed.elapsedMilliseconds,
          };
          measures.add(row);
          reads = app.db.reads;
          usageRows = rows.length;
          readsFrames = app.claude.requests.length;
          elapsed.reset();
          return row;
        }

        final compactions = <CompactionCompletedEvent>[];
        final capture = <CompactionCaptureEvent>[];
        addTearDown(app.runtime.eventBus.on<CompactionCompletedEvent>().listen(compactions.add).cancel);
        addTearDown(app.runtime.eventBus.on<CompactionCaptureEvent>().listen(capture.add).cancel);
        final firstNative = await app.message(_decision);
        await app.claude.waitForNextRequest();
        final queued = 'Queue only this follow-up.';
        await app.message(queued, sender: alexTwo);
        expect(app.claude.requests, hasLength(1));
        final first = await app.reply('Decision recorded.', compact: true);
        expect(first.post.thread, firstThread);
        expect(first.text, contains(alexOne));
        expect(_times(first.text, _decision), 1);
        final second = await app.reply('Queued answer.');
        expect(second.post.thread, firstThread);
        expect(_times(second.text, queued), 1);
        expect(second.text, contains(alexTwo));
        expect(second.text, isNot(contains('Decision recorded.')));
        expect(app.claude.requests.map((request) => request.process).toSet(), hasLength(1));
        final source = await app.session(firstThread);
        expect(compactions.single.sessionId, source.id);
        expect(capture.single.sessionId, source.id);
        expect(capture.single.contextId, compactions.single.contextId);
        expect(capture.single.status, CompactionCaptureStatus.unavailable);
        final capturedTurn = app.claude.contexts.firstWhere(
          (context) => context.provenance?.requestId == '$team:$firstNative',
        );
        expect(capturedTurn.provenance?.senderId, alexOne);
        expect(capturedTurn.provenance?.threadId, '$team:$firstThread');

        final owner = app.callerFor(capturedTurn);
        final bound = toolResult(
          await callTool(
            owner,
            'task_create',
            arguments: {
              'title': 'Existing launch planning task',
              'description': 'Keep the planning state for this thread.',
            },
          ),
        );
        final taskId = resultPayload(bound)['task_id'] as String;
        final since = app.posts.length;
        await app.message('/bind $taskId');
        expect((await app.postMatching(since, (post) => post.text.contains('Bound to task'))).thread, firstThread);

        final oldText = '${List.filled(730, 'earlier').join(' ')}\n$_longReference';
        await app.message(oldText, sender: alexTwo);
        final boundFrame = await app.reply('Exact venue reference recorded.');
        expect(boundFrame.text, contains('this thread is bound to task "$taskId"'));
        await app.message(List.filled(450, 'newer notes').join(' '));
        await app.reply('Newer notes recorded.');

        await app.message('/pause');
        await app.postMatching(2, (post) => post.text.contains('paused'));
        await app.message(_sideEvidence, thread: secondThread, sender: alexTwo);
        final dmEvent = await app.message(_dmEvidence, sender: pat, recipient: 'D0PAT', thread: null);
        expect(app.claude.requests, hasLength(4));
        await app.message('/resume');
        final observed = <String, SlackPost>{};
        for (final answer in ['Other discussion response.', 'Other private response.']) {
          final reply = await app.reply(answer);
          final marker = reply.text.contains(_sideEvidence) ? _sideEvidence : _dmEvidence;
          expect(reply.text, contains(marker));
          expect(reply.text, isNot(contains(_decision)));
          observed[marker] = reply.post;
        }
        expect(observed[_sideEvidence]?.thread, secondThread);
        expect((observed[_dmEvidence]?.recipient, observed[_dmEvidence]?.thread), ('D0PAT', dmEvent));
        final sibling = await app.session(secondThread);
        final originals = await app.runtime.messageService.getMessages(source.id);
        final original = originals.first;
        final long = originals.firstWhere((message) => message.content == oldText);
        expect(original.content, _decision);
        expect(_metadata(original)['senderId'], alexOne);
        expect(_metadata(original)['senderDisplayName'], 'Alex');
        expect(_metadata(originals[2])['senderId'], alexTwo);
        expect(_metadata(originals[2])['senderDisplayName'], 'Alex');
        expect(jsonEncode(_metadata(original)), contains(firstNative));
        expect((_metadata(originals[1])['turnCompletion'] as Map)['requestId'], original.id);
        expect(sibling.id, isNot(source.id));
        measure('interleaved and compacted turns');

        await app.restart();
        reads = app.db.reads;
        readsFrames = 0;
        final cold = await app.session(firstThread);
        expect(cold.id, source.id);
        final sourceCaller = await app.caller(cold, alexOne);
        final lookup = toolResult(
          await callTool(sourceCaller, 'conversation_lookup', arguments: {'query': 'JETTY-ACK'}),
        );
        expect(resultText(lookup), contains(long.id));
        final result = (jsonDecode(resultText(lookup)) as Map)['sources'] as List;
        final citation = result.singleWhere((row) => row['message_id'] == long.id) as Map;
        final exact = toolResult(
          await callTool(
            sourceCaller,
            'conversation_lookup',
            arguments: {'message_id': long.id, 'offset': citation['offset']},
          ),
        );
        expect(citation['offset'], greaterThan(4000));
        expect(
          resultText(exact),
          allOf(
            contains('JETTY-ACK and the exact venue constraint.'),
            contains(alexTwo),
            isNot(contains(_sideEvidence)),
          ),
        );
        final originalDecision = await _call(sourceCaller, 'conversation_lookup', {'message_id': original.id});
        expect(resultText(originalDecision), allOf(contains(_decision), contains(alexOne)));
        final before = await app.runtime.messageService.getMessages(source.id);
        expect(before.map((message) => message.id), originals.map((message) => message.id));

        final coldNative = await app.message('What was decided?');
        await app.claude.waitForNextRequest();
        final request = jsonDecode(_frameText(app.claude.requests.first.frame)) as Map;
        expect(request['previous_summary'], isNull);
        final eligible = (request['originals'] as List);
        expect(eligible.map((item) => item['message_id']), contains(original.id));
        expect(jsonEncode(eligible), isNot(anyOf(contains(_sideEvidence), contains(_dmEvidence))));
        await app.claude.replyNext('', structured: _recovery(original.id), inputTokens: 10, outputTokens: 5);
        final coldText = (await app.reply('We can check the original decision.')).text;
        expect(measure('cold replay and recovery')['recoveryCalls'], 1);
        final recovered = diagnostics.singleWhere((message) => message.contains('session=${source.id}'));
        expect(recovered, allOf(contains('outcome=summarized'), contains('omitted='), isNot(contains(_decision))));
        expect(coldText, contains(_decision));
        expect(_times(coldText, 'What was decided?'), 1);
        expect(coldText, isNot(anyOf(contains(_sideEvidence), contains(_dmEvidence))));
        expect(app.claude.arguments.last, isNot(contains('--resume')));
        expect(coldText, contains('this thread is bound to task "$taskId"'));

        final fire = await _dream(app, source.id, original.id);
        measure('scheduled private findings', fire: fire);
        await _verifyNativeResume(app, sibling, alexTwo);

        // The workflow is launched through the same contextual MCP admission the harness uses.
        final allowed = app.callerFor(
          app.claude.contexts.firstWhere((context) => context.provenance?.requestId == '$team:$coldNative'),
        );
        const launch = {'definition': 'decision-check'};
        final scoped = await _scopedCaller(app, filtered);
        final blocked = toolResult(await callTool(scoped, 'workflow_run', arguments: launch));
        expect(blocked['isError'], isTrue);
        expect(await app.runs.list(), isEmpty);
        final launchPost = app.posts.length;
        final run = toolResult(await callTool(allowed, 'workflow_run', arguments: launch));
        expect(run['isError'], isNot(true), reason: resultText(run));
        final runId = resultPayload(run)['run_id'] as String;
        await app.claude.replyNext('Draft done.', inputTokens: 10, outputTokens: 5);
        final draft = app.claude.contexts.last;
        expect(app.claude.grants[draft], ['file_read']);
        final approval = await app.postMatching(launchPost, (post) => post.blocks.toString().contains('run_approve'));
        expect((approval.recipient, approval.thread), (team, firstThread));
        final pending = (await app.runs.getById(runId))!;
        expect(pending.status, WorkflowRunStatus.awaitingApproval);
        expect((pending.origin.senderId, pending.origin.threadId), (alexOne, '$team:$firstThread'));
        expect(pending.origin.requestId, '$team:$coldNative');
        expect(pending.origin.admittingRow?.id, 'channel:slack:group:$team');
        measure('workflow admission and first approval');

        await app.restart();
        reads = app.db.reads;
        readsFrames = 0;
        await app.click(approval, 'run_approve', thread: secondThread);
        expect((await app.runs.getById(runId))?.status, WorkflowRunStatus.awaitingApproval);
        await app.click(approval, 'run_request_changes');
        final modal = await awaitTeamState(() async => app.changeForms.lastOrNull, 'native Request changes form');
        final revisionPosts = app.posts.length;
        await app.submitChanges(modal, 'Name the Wednesday dependency.');
        final revised = await app.claude.replyNext('Revised draft.', inputTokens: 10, outputTokens: 5);
        expect(revised.text, contains('Name the Wednesday dependency.'));
        await app.submitChanges(modal, 'Replay must not start another revision.');
        final nextApproval = await app.postMatching(
          revisionPosts,
          (post) => post.blocks.toString().contains('run_approve'),
        );
        expect((nextApproval.recipient, nextApproval.thread), (team, firstThread));
        await app.click(nextApproval, 'run_approve');
        await app.claude.replyNext('Decision check recorded.', inputTokens: 10, outputTokens: 5);
        final finalStep = app.claude.contexts.last;
        expect(app.claude.grants[finalStep], ['file_write']);
        expect(finalStep.provenance?.requestId, pending.origin.requestId);
        final done = await awaitTeamState(() async {
          final settled = await app.runs.getById(runId);
          return settled?.status == WorkflowRunStatus.completed ? settled : null;
        }, 'workflow completion');
        expect(done.origin, pending.origin);
        expect(app.claude.requests, hasLength(2));
        final revisionEdits = app.posts.where((post) => post.method == 'chat.update' && post.ts == approval.ts);
        expect(revisionEdits, hasLength(1));
        expect(revisionEdits.single.recipient, team);
        final finished = await app.postMatching(
          revisionPosts,
          (post) => post.method == 'chat.postMessage' && post.text.contains(runId) && post.text.contains('finished.'),
        );
        expect((finished.recipient, finished.thread), (team, firstThread));
        measure('workflow restart, revision and approval');

        String? targetId;
        await _patTurn(app, 'Hold a status check for this thread.', 'Status check saved.', (caller) async {
          final created = await _call(caller, 'task_create', {
            'title': 'Existing Pat status check',
            'description': 'Hold for the team decision.',
          });
          targetId = resultPayload(created)['task_id'] as String;
          return '';
        });
        expect((await app.runtime.taskService.get(targetId!))!.status, TaskStatus.draft);
        final workBefore = (await app.runtime.taskService.list()).length;
        await _patTurn(app, _question, 'The launch decision is unavailable.', (caller) async {
          final empty = await _call(caller, 'context_research', {'query': _question});
          expect(resultText(empty), contains('no_sources_found'));
          return '';
        });
        expect(await app.runtime.taskService.list(), hasLength(workBefore));

        await app.message(_decision);
        await app.reply('Monday reconfirmed.');
        final (id: monday, preview: _) = await _publish(app, _decision, '2026-04-06');
        await _patTurn(app, _question, _decision, (caller) async {
          final packet = await _research(app, caller: caller);
          expect(packet, contains(_decision));
          return _citation(packet, monday).toString();
        });
        expect(await app.runtime.taskService.list(), hasLength(workBefore));
        final namedMonday = await _research(app, token: 'reader-eng');
        expect(namedMonday, allOf(contains(_decision), isNot(contains(_sideEvidence))));
        expect(
          resultText(await app.rpc('context_research', {'query': _question}, token: 'reader-sales')),
          contains('no_sources_found'),
        );
        await app.rpc('kg_invalidate', {'id': monday, 'invalidated_at': '2026-04-08', 'reason': 'Decision corrected'});
        await app.message(_correction, sender: alexTwo);
        await app.reply('Correction recorded.');
        final (id: thursday, preview: approvalPost) = await _publish(app, _correction, '2026-04-09', actor: alexTwo);
        expect(thursday, isNot(monday));
        final timeline = await app.graph.timeline(entity: 'Öresund', predicate: 'launch');
        expect(timeline.map((fact) => fact.value), [_decision, _correction]);
        final current = await _research(app, token: 'reader-eng');
        expect(current, contains(_correction));
        final past = await app.rpc('kg_query', {'entity': 'Öresund', 'as_of': '2026-04-07'}, token: 'reader-eng');
        expect(resultText(past), allOf(contains(_decision), isNot(contains(_correction))));

        final researchOnly = await _scopedCaller(app, filtered);
        final scopedResult = await _research(app, caller: researchOnly);
        expect(scopedResult, contains(_correction));
        final hiddenResult = await _call(await _scopedCaller(app, hidden), 'context_research', {'query': _question});
        final hiddenReply = jsonDecode(resultText(hiddenResult)) as Map;
        expect(hiddenReply['status'], 'no_sources_found');
        expect(hiddenReply['packet'], containsPair('statements', isEmpty));
        expect(hiddenReply['packet'], containsPair('sourceList', isEmpty));
        final writeRefused = await _call(researchOnly, 'task_create', {
          'title': 'Refused cross-domain action',
          'description': 'The read-only row requests development.',
        });
        expect(writeRefused['isError'], isTrue);
        expect(await app.runtime.taskService.list(), hasLength(workBefore));

        late final Uri sourceLink;
        late final String actionId;
        await _patTurn(app, _question, _correction, (caller) async {
          final packet = await _research(app, caller: caller);
          expect(packet, allOf(contains(_correction), isNot(contains(_sideEvidence)), isNot(contains(_dmEvidence))));
          sourceLink = _citation(packet, thursday);
          expect((await app.call('GET', '${sourceLink.path}?${sourceLink.query}')).statusCode, 200);
          final status = await _call(caller, 'task_list', {'status': 'draft'});
          expect(resultText(status), allOf(contains(targetId!), contains('Existing Pat status check')));
          final action = await _call(caller, 'task_create', {
            'title': 'Check the Wednesday dependency before Thursday',
            'description': 'The current prerequisite is still a draft. Keep the venue open.',
          });
          actionId = resultPayload(action)['task_id'] as String;
          return sourceLink.toString();
        });
        final dependent = (await app.runtime.taskService.get(actionId))!;
        expect(dependent.origin.senderId, pat);
        expect(dependent.origin.threadId, '$patGroup:$patThread');
        expect(dependent.origin.requestId, isNotEmpty);
        expect(await app.runtime.taskService.list(), hasLength(workBefore + 1));
        expect(measure('publication, reader checks and first dependent action')['synthesisCalls'], 5);
        await app.restart();
        reads = app.db.reads;
        readsFrames = 0;
        final repeatPosts = app.posts.length;
        await app.click(approvalPost, ThreadPublicationAction.confirm.id, actor: alexTwo);
        final repeat = await app.postMatching(
          repeatPosts,
          (post) => post.text.contains('Published graph fact #$thursday'),
        );
        expect((repeat.recipient, repeat.thread), (team, firstThread));
        expect(app.claude.requests, isEmpty);
        expect((await app.graph.timeline(entity: 'Öresund')).map((fact) => fact.id), [monday, thursday]);
        final mark = app.posts.length;
        await app.message('Acknowledge this fresh thread.', sender: alexTwo, thread: secondThread);
        expect((await app.reply('Sibling still active.')).post.thread, secondThread);
        expect((await app.call('POST', '/api/sessions/${source.id}/reset')).statusCode, 200);
        await app.message('New conversation after reset.');
        final reset = await app.reply('Fresh start.');
        expect(reset.post.thread, firstThread);
        expect(reset.text, isNot(anyOf(contains('Queued answer.'), contains(_decision), contains(_correction))));
        expect((await app.session(firstThread)).id, isNot(source.id));
        expect((await app.session(secondThread)).id, sibling.id);
        expect((await app.runtime.messageService.getMessages(source.id)).first.id, original.id);
        expect((await app.graph.query(entity: 'Öresund')).single.id, thursday);
        expect(app.posts.skip(mark).where((post) => post.text == 'Fresh start.'), hasLength(1));
        measure('receipt retry and thread reset');
        await app.restart(permitPat: false);
        expect((await app.call('GET', '${sourceLink.path}?${sourceLink.query}')).statusCode, 404);
        expect((await app.graph.query(entity: 'Öresund')).single.id, thursday);
        printOnFailure('Team phase measurements ${jsonEncode(measures)}');
        print('Team phase measurements ${jsonEncode(measures)}');
      } finally {
        await app.close();
      }
    });
  }, timeout: const Timeout(Duration(minutes: 2)));
  test('preserves solo and ACP input across worker replacement', () async {
    await withPostgresBackend((_, namespace) async {
      final app = await TeamServe.start(namespace, dreaming: false);
      try {
        final id = await app.newSoloSession();
        const bytes = 'iVBORw0KGgo=';
        final upload = await app.call(
          'POST',
          '/api/sessions/$id/attachments',
          body: {
            'filename': 'solo-marker.png',
            'mediaType': 'image/png',
            'size': base64Decode(bytes).length,
            'contentBase64': bytes,
          },
        );
        expect(upload.statusCode, 201);
        final attachment = jsonDecode(await upload.readAsString()) as Map;
        final scoped = await app.webExchange(id, 'SOLO-105', 'Solo original answer.', attachments: [attachment]);
        expect(scoped.blocks.where((block) => block['type'] == 'image').single['source']['data'], bytes);
        final dm = await app.message(_dmEvidence, sender: pat, recipient: 'D0PAT', thread: null);
        final direct = await app.reply('DM original answer.');
        expect(
          direct.text,
          allOf(contains(_dmEvidence), isNot(contains('SOLO-105')), isNot(contains('solo-marker.png'))),
        );
        expect((direct.post.recipient, direct.post.thread), ('D0PAT', dm));

        await app.restart(dreaming: false);
        final web = await app.webExchange(id, 'Solo cold question', 'Solo cold answer.');
        expect(
          web.text,
          allOf(contains('Solo original answer.'), contains('solo-marker.png'), isNot(contains(_dmEvidence))),
        );
        expect(_times(web.text, 'Solo cold question'), 1);
        expect(web.blocks.where((block) => block['type'] == 'image'), isEmpty);
        final followup = await app.message('DM cold question', sender: pat, recipient: 'D0PAT', thread: dm);
        final warmDm = await app.reply('DM cold answer.');
        expect(warmDm.text, allOf(contains(_dmEvidence), contains('DM original answer.'), isNot(contains('SOLO-105'))));
        expect(_times(warmDm.text, 'DM cold question'), 1);
        expect((warmDm.post.recipient, warmDm.post.thread), ('D0PAT', dm));
        expect(followup, isNot(dm));

        final acp = ContinuityAcpWire(app.directory);
        final harness = acp.harness();
        try {
          await acp.start(harness);
          final runner = TurnRunner(
            harness: harness,
            messages: app.runtime.messageService,
            sessions: app.runtime.sessionService,
            behavior: BehaviorFileService(workspaceDir: app.directory.path, personalMemoryEnabled: false),
            turnLimits: const TurnLimitsConfig.defaults(),
            providerId: 'acp',
          );
          Future<TurnOutcome> request(String text, {String? native}) async {
            final message = await app.runtime.messageService.insertMessage(sessionId: id, role: 'user', content: text);
            final turn = await runner.reserveTurn(
              id,
              providerSessionId: native,
              provenance: const TurnProvenance.web(),
            );
            runner.executeTurn(id, turn, [
              {...admittedUserEntry(message), admittedRequestIdKey: message.id},
            ], source: 'web');
            final outcome = await runner.waitForOutcome(id, turn);
            await runner.waitForExecutionSettled(id, turn);
            return outcome;
          }

          final input = await acp.drive(request('First ACP question.'), 'First ACP answer.');
          expect(input, allOf(contains('Solo cold answer.'), isNot(contains(_dmEvidence))));
          expect(_times(input, 'First ACP question.'), 1);
          final follow = await acp.drive(request('Second ACP question.'), 'Second ACP answer.');
          expect(follow, contains('First ACP answer.'));
          expect(_times(follow, 'Second ACP question.'), 1);
          expect(acp.sessions, ['acp-1', 'acp-2']);
          final frames = acp.process.capturedStdinJson.length;
          expect((await request('Unavailable native resume.', native: acp.sessions.last)).status, TurnStatus.failed);
          expect(acp.process.capturedStdinJson, hasLength(frames));
        } finally {
          await harness.dispose();
        }
      } finally {
        await app.close();
      }
    });
  });
}

int _times(String text, String value) => value.allMatches(text).length;

Map<String, dynamic> _metadata(Message message) => jsonDecode(message.metadata ?? '{}') as Map<String, dynamic>;

String _frameText(Map<String, dynamic> frame) {
  final content = (frame['message'] as Map)['content'];
  return content is String ? content : ((content as List).first as Map)['text'] as String;
}

Map<String, dynamic> _recovery(String source) => {
  'statements': [
    {
      'kind': 'decision',
      'text': _decision,
      'source_ids': [source],
    },
    {
      'kind': 'open_question',
      'text': 'Venue undecided.',
      'source_ids': [source],
    },
  ],
};

Future<McpProtocolHandler> _scopedCaller(TeamServe app, String group) async {
  final session = await app.runtime.sessionService.getOrCreateByKey(
    SessionKey.groupShared(agentId: 'main', channelType: 'slack', groupId: group, threadId: patThread),
    type: SessionType.channel,
  );
  return app.caller(session, pat);
}

Future<void> _verifyNativeResume(TeamServe app, Session source, String sender) async {
  final provenance = app.channels.findingsProvenance(source, sender)!;
  final scope = app.channels.currentReplayScope(provenance)!;
  final wire = ContinuityClaudeWire(app.directory);
  Future<({TurnOutcome outcome, String text, List<Map<String, dynamic>> blocks})> dispatch(
    String request,
    String reply, {
    String? native,
  }) async {
    final harness = wire.harness();
    try {
      final runner = TurnRunner(
        harness: harness,
        sessions: app.runtime.sessionService,
        messages: app.runtime.messageService,
        behavior: BehaviorFileService(workspaceDir: app.directory.path, personalMemoryEnabled: false),
        turnLimits: const TurnLimitsConfig.defaults(),
        providerId: 'claude',
        currentChannelReplayScope: app.channels.currentReplayScope,
      );
      final admitted = await app.runtime.messageService.insertMessage(
        sessionId: source.id,
        role: 'user',
        content: request,
        metadata: channelMessageMetadata(sender, 'Alex', []),
      );
      final turn = await runner.reserveTurn(
        source.id,
        provenance: provenance,
        requestProviderSessionResume: native == null,
        providerSessionId: native,
      );
      final entry = await channelTurnEntry(
        app.runtime.messageService,
        active: admitted,
        staged: [],
        replayScope: scope,
      );
      runner.executeTurn(source.id, turn, [entry], source: 'channel');
      final completed = runner.waitForOutcome(source.id, turn);
      final recorded = await wire.drive(completed, reply, inputTokens: 10, outputTokens: 5);
      await runner.waitForExecutionSettled(source.id, turn);
      return recorded;
    } finally {
      await harness.dispose();
    }
  }

  final first = await dispatch('Retain the sibling context for the native check.', 'Sibling context retained.');
  expect(first.outcome.status, TurnStatus.completed);
  expect(first.text, allOf(contains(_sideEvidence), isNot(contains(_decision))));
  final native = first.outcome.providerSessionId!;
  final next = await dispatch('Native follow-up only.', 'Sibling native reply.', native: native);
  expect(next.outcome.status, TurnStatus.completed, reason: next.outcome.errorMessage);
  expect(wire.arguments.last, containsAllInOrder(['--resume', native]));
  expect(next.text, endsWith('Native follow-up only.'));
  expect(next.text, isNot(anyOf(contains(_sideEvidence), contains(_decision), contains('Sibling context retained.'))));
  expect(wire.requests.map((request) => request.process).toSet(), hasLength(2));
}

Future<PromptJobRunDetails> _dream(TeamServe app, String sourceId, String originalId) async {
  final queued = app.claude.drove;
  await app.message('Continue $_sideEvidence during the review.', sender: alexTwo, thread: secondThread);
  await app.claude.waitForNextRequest();
  expect((await app.call('POST', '/api/scheduling/jobs/dreaming/run')).statusCode, 202);
  await awaitTeamState(
    () async => app.claude.requests.length >= queued + 2 ? true : null,
    'evidence call while the sibling turn is still active',
  );
  expect((await app.reply('Sibling reply during review.')).post.thread, secondThread);
  final scheduler = app.runtime.scheduleService!;
  var reviewed = false;
  final inputs = <String>[];
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (scheduler.isJobRunning('dreaming') || app.claude.requests.length > app.claude.drove) {
    if (DateTime.now().isAfter(deadline)) fail('Dreaming did not settle');
    if (app.claude.requests.length <= app.claude.drove) {
      await Future<void>.delayed(const Duration(milliseconds: 8));
      continue;
    }
    final input = _frameText(app.claude.requests[app.claude.drove].frame);
    inputs.add(input);
    final rows = (jsonDecode(input) as Map)['new_originals'] as List;
    final includesOriginal = rows.any((row) => row['message_id'] == originalId);
    if (includesOriginal) {
      reviewed = true;
      expect(input, allOf(contains(_decision), isNot(contains(_dmEvidence)), isNot(contains(_sideEvidence))));
    } else {
      expect(input, isNot(contains(_decision)));
    }
    await app.claude.replyNext(
      '',
      inputTokens: 10,
      outputTokens: 5,
      structured: {
        'findings': [
          if (includesOriginal)
            {
              'kind': 'decision',
              'text': _decision,
              'sources': [originalId],
            },
        ],
        'changes': [],
      },
    );
  }
  expect(reviewed, isTrue);
  final details = (await scheduler.latestFireFor('dreaming'))!.details!;
  expect(details.reviewed, greaterThan(0));
  expect(details.calls, inputs.length);
  expect(
    jsonEncode(details.toJson()),
    isNot(anyOf(contains(_decision), contains(_sideEvidence), contains(_dmEvidence))),
  );
  expect(await app.graph.timeline(entity: 'Öresund'), isEmpty);
  final source = (await app.runtime.sessionService.getSession(sourceId))!;
  final state = await app.runtime.sessionService.getConversationState(sourceId);
  final stored = await app.runtime.sessionService.readConversationArtifact(
    sourceId,
    state.lifetime,
    ConversationArtifact.conversationFindings,
  );
  final summaries = (stored!['summaries'] as Map<String, dynamic>).values.cast<Map<String, dynamic>>();
  final decisionSummary = summaries.singleWhere((record) {
    final summary = record['summary'] as Map;
    return (summary['findings'] as List).any((finding) => finding['text'] == _decision);
  });
  final summaryId = (decisionSummary['summary'] as Map)['id'] as String;
  final sourceProvenance = app.channels.findingsProvenance(source, alexOne);
  final cited = await app.channels.sessionFindings.openSource(
    sourceId,
    summaryId,
    originalId,
    provenance: sourceProvenance,
  );
  expect(cited, isNotNull);
  final sibling = await app.session(secondThread);
  expect(
    await app.channels.sessionFindings.openSource(
      sourceId,
      summaryId,
      originalId,
      provenance: app.channels.findingsProvenance(sibling, alexTwo),
    ),
    isNull,
  );
  expect(await app.channels.sessionFindings.scheduledPosition(sourceId, provenance: sourceProvenance), greaterThan(0));
  return details;
}

Future<({int id, SlackPost preview})> _publish(
  TeamServe app,
  String value,
  String from, {
  String actor = alexOne,
}) async {
  final count = app.posts.length;
  await app.message('/session-summary', sender: actor);
  await app.claude.waitForNextRequest();
  final request = jsonDecode(_frameText(app.claude.requests[app.claude.drove].frame)) as Map;
  final source = (request['new_originals'] as List).lastWhere((row) => row['role'] == 'user') as Map;
  expect(source['text'], contains(value));
  await app.claude.replyNext(
    '',
    inputTokens: 10,
    outputTokens: 5,
    structured: {
      'findings': [
        {
          'kind': 'decision',
          'text': value,
          'sources': [source['message_id']],
        },
      ],
      'changes': [],
      'publication': {
        'entity': 'Öresund',
        'predicate': 'launch',
        'value': value,
        'valid_from': from,
        'domains': ['eng'],
        'sources': [source['message_id']],
      },
    },
  );
  final handoff = await app.postMatching(
    count,
    (post) => post.blocks.toString().contains(ThreadPublicationAction.review.id),
  );
  await app.click(handoff, ThreadPublicationAction.review.id, actor: actor);
  final preview = await app.postMatching(
    count,
    (post) => post.blocks.toString().contains(ThreadPublicationAction.confirm.id),
  );
  expect(preview.text, allOf(contains(value), contains('Domains: eng')));
  expect((preview.recipient, preview.thread), (team, firstThread));
  await app.click(preview, ThreadPublicationAction.confirm.id, actor: actor);
  final receipt = await app.postMatching(count, (post) => post.text.contains('Published graph fact #'));
  final fact = (await app.graph.query(entity: 'Öresund')).single;
  expect(receipt.text, contains('Published graph fact #${fact.id}'));
  expect(receipt.thread, firstThread);
  return (id: fact.id, preview: preview);
}

Future<String> _research(TeamServe app, {String? token, McpProtocolHandler? caller}) async {
  final arguments = {'query': _question};
  final pending = caller == null
      ? app.rpc('context_research', arguments, token: token!)
      : _call(caller, 'context_research', arguments);
  await app.claude.waitForNextRequest();
  final request = _frameText(app.claude.requests[app.claude.drove].frame);
  final fact = (await app.graph.query(entity: 'Öresund')).single;
  expect(request, allOf(contains(fact.value), isNot(contains(_dmEvidence)), isNot(contains(_sideEvidence))));
  await app.claude.replyNext(
    '',
    inputTokens: 10,
    outputTokens: 5,
    structured: {
      'statements': [
        {
          'text': fact.value,
          'sourceRefs': [
            {'layer': 'kg', 'role': 'kg', 'locator': '${fact.id}'},
          ],
        },
      ],
    },
  );
  return resultText(await pending);
}

Uri _citation(String packet, int factId) {
  final listed = ((jsonDecode(packet) as Map)['packet'] as Map)['sourceList'] as List;
  final source = listed.singleWhere((value) => value['layer'] == 'kg' && value['locator'] == '$factId') as Map;
  return Uri.parse(source['url'] as String);
}

Future<Map<String, dynamic>> _call(McpProtocolHandler caller, String name, Map<String, dynamic> arguments) async =>
    toolResult(await callTool(caller, name, arguments: arguments));

Future<void> _patTurn(
  TeamServe app,
  String question,
  String answer,
  Future<String> Function(McpProtocolHandler) tools,
) async {
  final since = app.posts.length;
  final native = await app.message(question, sender: pat, recipient: patGroup, thread: patThread);
  final delivery = app.postMatching(since, (post) => post.text.startsWith(answer));
  late final String expectedReply;
  final proof = await app.codex.drive(
    delivery,
    answer,
    replyFor: () async {
      final context = app.codex.contexts.last;
      expect(context.provenance?.requestId, '$patGroup:$native');
      expect(context.provenance?.senderId, pat);
      expect(context.provenance?.threadId, '$patGroup:$patThread');
      final link = await tools(app.callerFor(context));
      return expectedReply = link.isEmpty ? answer : '$answer $link';
    },
  );
  expect(_times(proof.text, question), 1);
  expect(proof.text, isNot(anyOf(contains(_dmEvidence), contains(_sideEvidence))));
  final post = proof.outcome;
  expect((post.recipient, post.thread), (patGroup, patThread));
  expect(post.text, expectedReply);
}
