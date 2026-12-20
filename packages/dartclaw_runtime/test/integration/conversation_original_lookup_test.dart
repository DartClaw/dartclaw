@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/conversation/turn_completion.dart';
import 'package:dartclaw_runtime/src/mcp/conversation_lookup_tool.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart' show McpCallerContext;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../api/api_test_helpers.dart';
import '../mcp/mcp_test_support.dart';
import '_fixtures/conversation_search_fixture.dart';

void main() {
  test('finds an original after a failed index write and an empty healthy read across restart', () async {
    final missed = Completer<void>();
    final fixture = await ConversationSearchFixture.create(
      beforeUpsert: () async {
        if (!missed.isCompleted) {
          missed.complete();
          throw StateError('lost projection write');
        }
      },
    );
    final session = await fixture.sessions.createSession();
    final original = await fixture.messages.insertMessage(
      sessionId: session.id,
      role: 'user',
      content: 'Jetty decision',
    );
    await missed.future;
    final answer = await TurnCompletion.persistSuccess(
      fixture.messages,
      sessionId: session.id,
      requestId: original.id,
      turnId: 'original',
      answer: 'Confirmed decision.',
    );
    Future<List<String>> lookup(String query) async {
      final admitted = fixture.runtime.server!.mcpHandler.forCaller(
        harnessRunning(() => const TurnProvenance.web(), sessionId: session.id),
      );
      final result = await callTool(admitted, 'conversation_lookup', arguments: {'query': query});
      final payload = resultPayload(toolResult(result));
      expect(payload['status'], 'ok');
      return [for (final item in payload['sources'] as List) (item as Map)['message_id'] as String];
    }

    final before = await lookup('Jetty');
    await fixture.restart();
    expect(await fixture.index.search('Jetty', userId: SessionService.persistedPrincipal(session)), isEmpty);
    final after = await lookup('Jetty');
    expect(
      [before, after],
      [
        [original.id],
        [original.id],
      ],
    );
    expect(await lookup('decision'), [answer.id, original.id]);
    expect(await lookup('confirmed-decision'), [answer.id]);
  });

  test('opens only authorized originals beyond the replay window', () async {
    final fixture = await ConversationSearchFixture.create();
    final own = await fixture.sessions.createSession();
    final sibling = await fixture.sessions.createSession();
    final archived = await fixture.sessions.createSession();
    var position = 0;
    Future<Message> exchange(Session source, String text, TurnStatus status) async {
      final original = await fixture.messages.insertMessage(
        sessionId: source.id,
        role: 'user',
        content: text,
        metadata: '{"senderId":"alex","senderDisplayName":"Alex"}',
      );
      await fixture.messages.insertMessage(
        sessionId: source.id,
        role: 'assistant',
        content: 'Recorded result.',
        metadata: TurnCompletion.encode(original.id, 'attempt-${++position}', status, position: position),
      );
      return original;
    }

    final retained = await exchange(own, 'Thursday decision retained', TurnStatus.completed);
    final blocked = await exchange(own, 'Thursday decision blocked', TurnStatus.failed);
    final foreign = await exchange(sibling, 'Thursday decision sibling', TurnStatus.completed);
    final former = await exchange(archived, 'Thursday decision archived', TurnStatus.completed);
    await exchange(own, 'A' * 144000, TurnStatus.completed);
    await fixture.sessions.updateSessionType(archived.id, SessionType.archive);
    await fixture.rebuild();
    const tool = 'conversation_lookup';
    final mcp = fixture.runtime.server!.mcpHandler;
    final admitted = mcp.forCaller(harnessRunning(() => const TurnProvenance.web(), sessionId: own.id));

    final listed = jsonDecode((await admitted.handleRequest('{"jsonrpc":"2.0","id":1,"method":"tools/list"}'))!) as Map;
    expect((listed['result']['tools'] as List).map((entry) => (entry as Map)['name']), contains(tool));
    Future<Map<String, dynamic>> lookup(Map<String, dynamic> args) async =>
        resultPayload(toolResult(await callTool(admitted, tool, arguments: args)));

    final normal = await lookup({'query': 'Thursday decision'});
    expect(normal['status'], 'ok');
    expect((normal['sources'] as List).single, containsPair('message_id', retained.id));
    expect((normal['sources'] as List).single, containsPair('sender_id', 'alex'));
    expect((normal['sources'] as List).single, containsPair('text', retained.content));

    fixture.indexUnavailable = true;
    final degraded = await lookup({'query': 'Thursday decision'});
    expect(degraded['status'], 'index_unavailable');
    expect((degraded['sources'] as List).single, containsPair('message_id', retained.id));
    expect((await lookup({'message_id': retained.id}))['sources'], hasLength(1));

    final unavailable = await lookup({'message_id': blocked.id});
    expect(unavailable, {'status': 'unavailable', 'sources': []});
    for (final id in [foreign.id, former.id, '00000000-0000-4000-8000-000000000082']) {
      expect(await lookup({'message_id': id}), unavailable);
    }
    for (var index = 0; index < 506; index++) {
      await fixture.messages.insertMessage(sessionId: own.id, role: 'system', content: 'internal marker');
    }
    final beyond = await exchange(own, 'Jetty moved beyond replay', TurnStatus.completed);
    final denied = await exchange(own, 'Jetty moved too soon', TurnStatus.failed);
    fixture.indexUnavailable = false;
    await fixture.rebuild();
    for (final degraded in [true, false]) {
      fixture.indexUnavailable = degraded;
      final query = await lookup({'query': 'Jetty'});
      expect(query['status'], degraded ? 'index_unavailable' : 'ok');
      expect(query['source_range_complete'], isTrue);
      expect((query['sources'] as List).single, containsPair('message_id', beyond.id));
      expect((await lookup({'message_id': beyond.id}))['sources'], query['sources']);
      expect(await lookup({'message_id': denied.id}), unavailable);
    }

    final transcript = File(p.join(fixture.messages.baseDir, own.id, 'messages.ndjson'));
    final padding = ' ' * (4 * 1024 * 1024);
    await transcript.writeAsString('$padding\nmalformed outside the byte window\n$padding\n', mode: FileMode.append);
    final latest = await exchange(own, 'Latest eligible answer', TurnStatus.completed);
    await fixture.index.upsert([
      ConversationIndexProjection.document(message: latest, originType: own.type)!,
    ], userId: SessionService.persistedPrincipal(own));
    fixture.indexUnavailable = true;
    final warnings = <LogRecord>[];
    final logs = Logger.root.onRecord.listen(warnings.add);
    try {
      final bounded = await lookup({'query': 'Thursday decision'});
      expect(bounded['status'], 'index_unavailable');
      expect(bounded['source_range_complete'], isFalse);
      expect((bounded['sources'] as List).single, containsPair('message_id', retained.id));
      final tail = await lookup({'message_id': latest.id});
      expect((tail['sources'] as List).single, containsPair('text', latest.content));
      expect(tail['source_range_complete'], isFalse);

      fixture.indexUnavailable = false;
      final indexed = await lookup({'query': 'Thursday decision'});
      expect(indexed['status'], 'ok');
      expect(indexed['source_range_complete'], isFalse);
      expect((indexed['sources'] as List).single, containsPair('message_id', retained.id));
      final recent = await lookup({'query': 'Latest'});
      expect(recent['status'], 'ok');
      expect(recent['sources'], tail['sources']);
      expect(warnings.where((entry) => entry.message.contains('Malformed NDJSON')), isEmpty);
    } finally {
      await logs.cancel();
    }
    await fixture.messages.clearMessages(own.id);
    expect(await lookup({'message_id': retained.id}), unavailable);

    final named = ApiRouteTestClient(
      (request) => fixture.runtime.server!.handler(
        request.change(
          headers: {...request.headers, 'authorization': 'Bearer ${ConversationSearchFixture.namedClient.token}'},
        ),
      ),
    );
    final list = await named.expectJsonObject(
      'POST',
      '/mcp',
      json: {'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list'},
    );
    expect((list['result']['tools'] as List).map((entry) => (entry as Map)['name']), isNot(contains(tool)));
    final direct = await named.expectJsonObject(
      'POST',
      '/mcp',
      json: {
        'jsonrpc': '2.0',
        'id': 2,
        'method': 'tools/call',
        'params': {
          'name': tool,
          'arguments': {'query': 'Thursday decision'},
        },
      },
    );
    expect((direct['error'] as Map)['code'], -32601);
  });

  test('a changed channel grant closes its original before tool disclosure', () async {
    final fixture = await ConversationSearchFixture.create();
    final key = SessionKey.groupShared(channelType: 'slack', groupId: 'C1', threadId: 'native-thread');
    final conversation = await fixture.sessions.createSession(
      type: SessionType.channel,
      channelKey: key,
      executionMode: ExecutionMode.host,
    );
    final parts = [for (var i = 0; i < 12; i++) 'Unrelated $i', 'Thursday'];
    final source = await fixture.messages.insertMessage(
      sessionId: conversation.id,
      role: 'user',
      content: parts.join('\n'),
      metadata: jsonEncode({
        'senderId': 'U1',
        'senderDisplayName': 'Alex',
        'channelSources': [
          for (final text in parts) {'id': 'native-$text', 'text': text, 'senderId': 'U1'},
        ],
      }),
    );
    const ref = AllowlistRowRef(ChannelType.slack, AllowlistKind.group, 'C1');
    const original = GroupEntry(id: 'C1', development: true);
    await TurnCompletion.persistSuccess(
      fixture.messages,
      sessionId: conversation.id,
      requestId: source.id,
      turnId: 'channel-original-attempt',
      answer: 'Confirmed.',
      channelReplayScope: channelReplayScope(ref, original, mode: ExecutionMode.host, profile: null),
    );
    await fixture.rebuild();
    final context = McpCallerContext(
      authorityId: 'channel-harness',
      sourceEvent: 'fixture-call',
      sessionId: conversation.id,
      turn: TurnProvenance.channel(
        channelType: ChannelType.slack,
        recipientId: 'C1',
        sessionKey: key,
        threadId: 'native-thread',
        senderId: 'U1',
        admittingRow: ref,
      ),
    );
    var rowReads = 0;
    var changeOnReturn = false;
    final tool = ConversationLookupTool(
      sessions: fixture.sessions,
      messages: fixture.messages,
      search: ConversationSearchService(index: fixture.index),
      currentChannelRow: (_) => ++rowReads == 2 && changeOnReturn ? const GroupEntry(id: 'C1') : original,
    );

    Future<Map<String, dynamic>> open(Map<String, dynamic> args) async {
      final result = await tool.callWithContext(args, context) as ToolResultText;
      return jsonDecode(result.content) as Map<String, dynamic>;
    }

    final citation = {'message_id': source.id};
    final parent = ((await open(citation))['sources'] as List).single;
    expect(parent, containsPair('sender_id', 'U1'));
    expect(parent, containsPair('text', source.content));
    for (final degraded in [false, true]) {
      fixture.indexUnavailable = degraded;
      final result = await open({'query': 'Thursday'});
      expect(result['status'], degraded ? 'index_unavailable' : 'ok');
      final part = (result['sources'] as List).single as Map;
      expect(part['text'], 'Thursday');
      expect(part['message_id'], isNot(source.id));
      expect((await open({'message_id': part['message_id']}))['sources'], [part]);
    }
    rowReads = 0;
    changeOnReturn = true;
    expect(await open(citation), {'status': 'unavailable', 'sources': []});
    expect(rowReads, 2);
  });
}
