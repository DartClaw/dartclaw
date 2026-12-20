import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/conversation/turn_completion.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../conversation/admitted_history_fixture.dart';

const _asset = '11111111-1111-4111-8111-111111111111';

void main() {
  for (final viaCommand in [false, true]) {
    test('clears web work and fences its old lifetime after restart (${viaCommand ? 'command' : 'HTTP'})', () async {
      final waiting = Completer<void>();
      final unblock = Completer<void>();
      var holdObserver = false;
      final fixture = AdmittedHistoryFixture(
        resetRoutes: true,
        afterOutcome: (_) async {
          if (!holdObserver) return;
          if (!waiting.isCompleted) waiting.complete();
          await unblock.future;
        },
      )..open();
      addTearDown(() async {
        if (!unblock.isCompleted) unblock.complete();
        await fixture.dispose();
      });
      Future<Response> request(String method, String path, {Map<String, dynamic>? body}) async => fixture.handler(
        Request(
          method,
          Uri.parse('http://localhost$path'),
          headers: const {'content-type': 'application/json'},
          body: body == null ? null : jsonEncode(body),
        ),
      );
      Future<Map<String, dynamic>> body(Response response) async =>
          jsonDecode(await response.readAsString()) as Map<String, dynamic>;

      final workspace = AgentWorkspace.pinned(agentId: 'ana', directory: fixture.root.path);
      final session = await fixture.sessions.createSession(provider: 'claude', workspace: workspace);
      final id = session.id;
      final sibling = await fixture.sessions.createSession();
      await fixture.messages.insertMessage(sessionId: sibling.id, role: 'user', content: 'sibling original');

      await fixture.stage(id, _asset, 'old.png', [1, 2, 3]);
      final first = await body(await fixture.send(id, 'old prompt', 'first', attachmentId: _asset));
      await fixture.harness.turnInvoked;
      final active = (await fixture.sessions.getConversationState(id)).findSubmission('first')!;
      await fixture.conversation.recordToolTransition(
        sessionId: id,
        attemptId: active.attemptId!,
        turnId: active.turnId!,
        toolId: 'old-tool',
        toolName: 'Read',
        state: ConversationRecordState.succeeded,
        result: 'old output',
      );
      await fixture.send(id, 'held old input', 'held');
      fixture.harness.completeSuccess(TurnResult(stopReason: 'error', error: 'failed answer'));
      expect((await fixture.turns.waitForOutcome(id, first['turn_id'] as String)).status, TurnStatus.failed);
      await fixture.conversation.drain();
      var state = await fixture.sessions.getConversationState(id);
      expect(state.findSubmission('held')!.workState, ConversationWorkState.held);
      expect(state.findRecord('old-tool')!.result, contains('old output'));
      expect(Directory('${fixture.root.path}/$id/conversation/attempts').listSync(), isNotEmpty);

      final retryUrl = '/api/sessions/$id/attempts/${active.attemptId}/retry';
      holdObserver = true;
      final retried = await request('POST', retryUrl, body: {'mutation_id': 'held-retry'});
      expect(retried.statusCode, 202);
      final turn = (await body(retried))['turn_id'] as String;
      await fixture.harness.turnInvoked;
      fixture.harness.completeSuccess(TurnResult(finalText: 'old late answer'));
      await waiting.future;
      await fixture.runner.waitForExecutionSettled(id, turn);

      final catalog = await request('GET', '/api/command-catalog?session_id=$id');
      expect(catalog.statusCode, 200);
      final commandCatalog = await body(catalog);
      final resetEntry = (commandCatalog['entries'] as List).cast<Map<String, dynamic>>().singleWhere(
        (entry) => entry['id'] == 'built-in:reset',
      );
      expect(resetEntry['confirmation'], contains('Remove the messages, queued work and attachments'));
      expect(resetEntry['confirmation'], contains('Saved memory stays'));
      expect(resetEntry['confirmation'], contains('reverse'));
      final command = {
        'session_id': id,
        'command_id': 'built-in:reset',
        'confirmed': true,
        'identity_token': commandCatalog['identity_token'],
      };
      final cleared = viaCommand
          ? await request('POST', '/api/command-actions', body: command)
          : await request('POST', '/api/sessions/$id/reset');
      expect(cleared.statusCode, 200);
      if (viaCommand) {
        expect(await body(cleared), containsPair('href', '/sessions/$id'));
      }
      unblock.complete();
      holdObserver = false;
      await fixture.conversation.drain();

      await fixture.restart();
      state = await fixture.sessions.getConversationState(id);
      expect(state.submissions, isEmpty);
      expect(state.queue, isEmpty);
      expect(state.records, isEmpty);
      expect(await fixture.messages.getMessages(id), isEmpty);
      expect(Directory('${fixture.root.path}/$id/conversation').existsSync(), isFalse);
      expect(Directory('${fixture.root.path}/$id/attachments').existsSync(), isFalse);
      expect(state.lifetime, 1);
      final preserved = (await fixture.sessions.getSession(id))!;
      expect(preserved.provider, 'claude');
      expect(preserved.workspace, workspace);
      expect(await fixture.sessions.listSessions(type: SessionType.archive), isEmpty);
      expect((await fixture.messages.getMessages(sibling.id)).single.content, 'sibling original');

      expect((await request('POST', retryUrl, body: {'mutation_id': 'obsolete'})).statusCode, 404);
      expect(
        (await request(
          'POST',
          '/api/sessions/$id/queue/release',
          body: {'conversation_revision': state.revision},
        )).statusCode,
        404,
      );

      final fresh = await fixture.send(id, 'fresh request', 'fresh');
      expect(fresh.statusCode, 202);
      await fixture.harness.turnInvoked;
      expect(fixture.harness.lastMessages!.map((entry) => entry['content']), ['fresh request']);
      await fixture.finish(id, (await body(fresh))['turn_id'] as String, 'fresh answer');
      expect((await request('POST', '/api/command-actions', body: command)).statusCode, 409);
      final freshMessages = await fixture.messages.getMessages(id);
      expect(freshMessages.map((message) => message.content), ['fresh request', 'fresh answer']);
      expect(TurnCompletion.decode(freshMessages.last.metadata)?.position, 1);
    }, timeout: const Timeout(Duration(seconds: 10)));
  }
  for (final operation in ['send', 'attachments']) {
    test('rejects a $operation body that crosses a clear', () async {
      final fixture = AdmittedHistoryFixture(resetRoutes: true)..open();
      addTearDown(fixture.dispose);
      final id = (await fixture.sessions.createSession(provider: 'claude')).id;
      final reading = Completer<void>();
      final unblock = Completer<void>();
      Stream<List<int>> delayedBody() async* {
        reading.complete();
        await unblock.future;
        yield utf8.encode(
          jsonEncode(
            operation == 'send'
                ? {'message': 'previous lifetime draft'}
                : {'filename': 'draft.md', 'mediaType': 'text/markdown', 'size': 3, 'contentBase64': 'b2xk'},
          ),
        );
      }

      final pending = fixture.handler(
        Request(
          'POST',
          Uri.parse('http://localhost/api/sessions/$id/$operation'),
          headers: const {'content-type': 'application/json', 'accept': 'application/json'},
          body: delayedBody(),
        ),
      );
      await reading.future;
      final reset = await fixture.handler(Request('POST', Uri.parse('http://localhost/api/sessions/$id/reset')));
      unblock.complete();
      expect(reset.statusCode, 200);
      final response = await pending;
      if (operation == 'send' && response.statusCode == 202) {
        await fixture.harness.turnInvoked;
        fixture.harness.completeSuccess(TurnResult(finalText: 'unexpected old reply'));
        await fixture.conversation.drain();
      }
      expect(response.statusCode, 409);
      expect(await fixture.messages.getMessages(id), isEmpty);
      expect(Directory('${fixture.root.path}/$id/attachments').existsSync(), isFalse);
    });
  }
  test('resumes a persisted clear after restart before admitting new input', () async {
    final fixture = AdmittedHistoryFixture(resetRoutes: true)..open();
    addTearDown(fixture.dispose);
    final id = (await fixture.sessions.createSession(provider: 'claude')).id;
    await fixture.messages.insertMessage(sessionId: id, role: 'user', content: 'retired input');
    await fixture.stage(id, _asset, 'interrupted.png', [4, 5, 6]);
    final previous = await fixture.sessions.getConversationState(id);
    await fixture.sessions.updateConversationState(id, previous.beginClear(DateTime.utc(2026, 12, 15)));
    await fixture.restart();

    final response = await fixture.send(id, 'current input', 'after-clear');
    expect(response.statusCode, 202);
    await fixture.harness.turnInvoked;
    expect(fixture.harness.lastMessages!.map((entry) => entry['content']), ['current input']);
    final turn = (jsonDecode(await response.readAsString()) as Map)['turn_id'] as String;
    await fixture.finish(id, turn, 'current answer');
    expect(Directory('${fixture.root.path}/$id/attachments').existsSync(), isFalse);
    expect((await fixture.sessions.getConversationState(id)).lifetime, 1);
    expect((await fixture.messages.getMessages(id)).map((message) => message.content), [
      'current input',
      'current answer',
    ]);
  });
}
