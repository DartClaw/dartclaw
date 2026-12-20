import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show WikiPageStore;
import 'package:dartclaw_runtime/src/auth/source_link_token.dart';
import 'package:dartclaw_runtime/src/conversation/conversation_clear.dart';
import 'package:dartclaw_runtime/src/mcp/context_research_tool.dart';
import 'package:dartclaw_runtime/src/mcp/kg_tools.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_router.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart';
import 'package:dartclaw_runtime/src/mcp/task_tools.dart';
import 'package:dartclaw_runtime/src/mcp/wiki_write_tool.dart';
import 'package:dartclaw_runtime/src/runtime/channel_development_admission.dart';
import 'package:dartclaw_runtime/src/task/task_service.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../mcp/mcp_test_support.dart';
import 'thread_publication_fixture.dart';

Map<String, Object> replacement(String value, {String domain = 'eng', String destination = 'graph'}) => {
  'entity': publicationEntity,
  'predicate': publicationPredicate,
  'value': value,
  'domains': [domain],
  'valid_from': '2026-04-06',
  'destination': destination,
};

const review = ThreadPublicationAction.review;
const open = ThreadPublicationAction.source;
const cancel = ThreadPublicationAction.cancel;
const confirm = ThreadPublicationAction.confirm;

void main() {
  test('Slack DM handoff stays readable without an unverifiable publication button', () async {
    final fixture = ThreadPublicationFixture(ChannelType.slack, InMemoryTemporalKnowledgeGraphService(), slackDm: true);
    await fixture.start();
    await fixture.exchange(sourceDecision);
    final handoff = await fixture.summary();
    expect(handoff.text, contains(sourceDecision));
    expect(handoff.text, contains('Publication is unavailable'));
    expect(handoff.actions, isEmpty);
  });

  test('saved summaries reopen only in their original thread without a new extraction', () async {
    final fixture = ThreadPublicationFixture(ChannelType.googlechat, InMemoryTemporalKnowledgeGraphService());
    await fixture.start();
    await fixture.exchange(sourceDecision);
    final source = fixture.session;
    final prepared = await fixture.channels.sessionFindings.prepare(
      source.id,
      provenance: fixture.channels.findingsProvenance(source, fixture.sender),
      scheduled: true,
    );
    final id = prepared.summary!.id;
    await fixture.close();
    await fixture.start();
    final list = await fixture.askChat('/session-summary saved');
    expect(list.text, contains('/session-summary $id'));
    final note = await fixture.askChat('/session-summary $id');
    expect(note.text, contains('/session-source $id '));
    expect(note.actions, isEmpty);
    final sibling = await fixture.sessionFor(fixture.sibling);
    expect(
      await fixture.channels.sessionFindings.openSummary(
        sibling.id,
        id,
        provenance: fixture.channels.findingsProvenance(sibling, fixture.sender),
      ),
      isNull,
    );
    expect(fixture.harness.inputs, hasLength(1));
  });

  test('a refused Google Chat receipt stays private and can be recovered after restart', () async {
    final graph = InMemoryTemporalKnowledgeGraphService();
    final fixture = ThreadPublicationFixture(ChannelType.googlechat, graph);
    await fixture.start();
    await fixture.exchange(sourceDecision);
    final preview = await fixture.preview();
    final delivered = fixture.posts.length;
    fixture.failReceipt = true;
    await fixture.click(preview, confirm, thread: fixture.thread);
    expect(fixture.refusedGoogleReceipts, [(fixture.thread, fixture.sender)]);
    expect(fixture.posts, hasLength(delivered));
    final fact = (await graph.timeline(entity: publicationEntity)).single;
    await fixture.close();

    fixture.failReceipt = false;
    await fixture.start();
    final receipt = await fixture.action(preview, confirm);
    expect(fixture.posts, hasLength(delivered + 1));
    expect((receipt.viewer, receipt.thread), (fixture.sender, fixture.thread));
    expect(receipt.text, 'Published graph fact #${fact.id} to eng.');
    expect((await graph.timeline(entity: publicationEntity)).single.id, fact.id);
  });

  // ADR-071 keeps knowledge decisions independent of work admission.
  for (final channel in [ChannelType.slack, ChannelType.googlechat]) {
    test('publishes the reviewed fields from their issuing thread on ${channel.name}', () async {
      final graph = InMemoryTemporalKnowledgeGraphService();
      final fixture = ThreadPublicationFixture(channel, graph);
      fixture.harness.prependDraftOnlyCitation = true;
      await fixture.start();
      await fixture.exchange('$sourceDecision $privateDiscussion');
      final handoff = await fixture.summary();
      expect(handoff.actions.keys, [review.id]);
      expect(handoff.thread, fixture.thread);
      final first = await fixture.action(handoff, review);
      expect(first.actions.keys, unorderedEquals([open.id, cancel.id, confirm.id]));
      expect(
        first.text,
        allOf([
          contains('Blair (${fixture.sender})'),
          contains('knowledge graph'),
          contains('Domains: eng'),
          contains('Entity: öresund'),
          contains('Predicate: launch'),
          contains(sourceDecision),
          contains('Effective from: 2026-04-06T00:00:00.000Z'),
          contains('at least one of these domains'),
          isNot(contains(privateDiscussion)),
        ]),
      );
      final original = await fixture.action(first, open);
      expect(original.text, contains(privateDiscussion));
      expect(original.thread, fixture.thread);
      expect(original.viewer, fixture.sender);
      expect(await graph.timeline(entity: publicationEntity), isEmpty);
      expect((await fixture.action(first, cancel)).text, contains('Nothing was published'));
      expect((await fixture.action(first, confirm)).text, contains('expired'));
      expect(await graph.timeline(entity: publicationEntity), isEmpty);

      final copied = await fixture.edit(
        handoff,
        replacement('Read https://publication.example/knowledge/source?t=private'),
      );
      expect(copied.actions, isEmpty);
      expect(copied.text, contains('cannot include private links'));
      final multiline = await fixture.edit(handoff, replacement('Thursday launch.\nVenue is open.'));
      expect(multiline.actions.keys, contains(confirm.id));
      expect(multiline.text, contains(r'Value: "Thursday launch.\nVenue is open."'));
      expect(await graph.timeline(entity: publicationEntity), isEmpty);
      final second = await fixture.action(handoff, review);
      final answer = await fixture.action(second, confirm);
      final fact = (await graph.timeline(entity: publicationEntity)).single;
      expect(answer.text, contains('Published graph fact #${fact.id} to eng.'));
      expect(answer.thread, fixture.thread);
      expect(answer.viewer, fixture.sender);
      expect(fact.value, sourceDecision);
      expect(fact.validFrom, '2026-04-06T00:00:00.000Z');
      expect(fact.domains.values, ['eng']);
      expect(fact.source, 'Confirmed in the originating thread');
      expect(jsonEncode(fact.toJson()), isNot(contains(privateDiscussion)));
      expect(fixture.harness.inputs, hasLength(1), reason: 'Confirmations, edits and source navigation run no model');
      expect(await fixture.storage.messages.getMessages(fixture.session.id), hasLength(2));
    });

    test('refuses foreign or unauthorized handoff writes on ${channel.name}', () async {
      final graph = InMemoryTemporalKnowledgeGraphService();
      final fixture = ThreadPublicationFixture(channel, graph);
      await fixture.start();
      await fixture.exchange('$sourceDecision $privateDiscussion');
      final handoff = await fixture.summary();
      final preview = await fixture.action(handoff, review);
      final count = fixture.harness.inputs.length;
      for (final actor in [fixture.anotherAdmin, fixture.member]) {
        final wrongSender = await fixture.action(preview, confirm, actor: actor);
        expect(wrongSender.viewer, actor);
        expect(wrongSender.text, isNot(contains(sourceDecision)));
        expect(wrongSender.actions, isEmpty);
      }
      final copiedControl = await fixture.action(preview, confirm, clickedPost: handoff.id);
      expect(copiedControl.text, contains('unavailable'));
      final before = fixture.posts.length;
      await fixture.sessionFor(fixture.sibling);
      await fixture.click(preview, confirm, thread: fixture.sibling);
      await fixture.click(preview, confirm);
      await fixture.click(preview, confirm, thread: fixture.thread, signed: false);
      expect(fixture.posts, hasLength(before));
      expect(await graph.timeline(entity: publicationEntity), isEmpty);
      expect(fixture.harness.inputs, hasLength(count));
      final wiki = await fixture.edit(handoff, replacement(sourceDecision, destination: 'wiki'));
      expect(wiki.text, contains('separate graph preview'));
      expect(wiki.actions, isEmpty);
      final filtered = await fixture.filteredSession();
      final reader = fixture.channels.findingsProvenance(filtered, fixture.sender)!;
      final wikiWriter = WikiWriteTool(
        wiki: WikiPageStore(workspaceDir: fixture.directory.path),
        authority: fixture.authority,
        contextualWriteGuard: fixture.writeGate.guardFor('wiki_write'),
      );
      final directWiki = await wikiWriter.callWithContext({
        'slug': 'launch',
        'title': 'Launch',
        'body': sourceDecision,
        'sources': ['fixture'],
      }, McpCallerContext(authorityId: 'filtered-fixture', sourceEvent: 'direct-wiki', turn: reader));
      expect((directWiki as ToolResultError).message, contains('restricted reader'));
      final unauthorized = await fixture.summary(actor: fixture.member);
      expect(unauthorized.actions, isEmpty);
      final noPrivateScope = fixture.channels.sessionFindings;
      final provenance = fixture.channels.findingsProvenance(fixture.session, fixture.sender)!;
      await noPrivateScope.prepare(
        fixture.session.id,
        provenance: provenance,
        scheduled: true,
        publicationReview: true,
      );
      final scheduled = jsonDecode(fixture.harness.inputs.last) as Map;
      expect(scheduled.containsKey('publication_review'), isFalse);
      expect(await graph.timeline(entity: publicationEntity), isEmpty);
      final qualified = await fixture.action(handoff, review);
      expect((await fixture.action(qualified, confirm)).text, contains('Published graph fact'));
      final pending = await fixture.action(handoff, review);
      expect(pending.actions, contains(confirm.id));
      final ordinary = await fixture.askChat('yes');
      expect(ordinary.actions, isEmpty);
      expect(ordinary.text, isNot(contains('Published graph fact')));
      expect(await graph.timeline(entity: publicationEntity), hasLength(1));
    });
  }

  test('invalidates stale previews at canonical admission', () async {
    final graph = InMemoryTemporalKnowledgeGraphService();
    final fixture = ThreadPublicationFixture(ChannelType.googlechat, graph);
    await fixture.start();
    await fixture.exchange(sourceDecision);
    final handoff = await fixture.summary();
    final first = await fixture.action(handoff, review);
    final revised = 'Launch earlier. Venue to be confirmed.';
    final changed = await fixture.edit(handoff, replacement(revised, domain: 'public'));
    expect(
      changed.text,
      allOf(contains('Domains: public'), contains(revised), contains('All authorized knowledge readers')),
    );
    expect((await fixture.action(first, confirm)).text, contains('expired'));
    final unsupported = await fixture.edit(handoff, replacement(revised, destination: 'wiki'));
    expect(unsupported.actions, isEmpty);
    expect((await fixture.action(changed, confirm)).text, contains('expired'));
    final old = await fixture.action(handoff, review);
    final competing = await graph.addFact(
      entity: publicationEntity,
      predicate: publicationPredicate,
      value: 'Unrelated competing decision',
      validFrom: '2026-02-01',
      source: 'fixture',
      domains: DomainLabels.parse(['eng'], field: 'domains'),
    );
    expect((await fixture.action(old, confirm)).text, contains('could not proceed'));
    expect((await graph.timeline(entity: publicationEntity)).map((row) => row.id), [competing]);
    final conflict = await fixture.action(handoff, review);
    expect((await fixture.action(conflict, confirm)).text, contains('could not proceed'));
    await graph.invalidate(id: competing, invalidatedAt: '2026-04-05', reason: 'Withdrawn');
    final cancelledDecision = await fixture.action(handoff, review);
    await fixture.exchange('Withdraw the launch without a replacement');
    expect((await fixture.action(cancelledDecision, confirm)).text, contains('could not proceed'));
    expect((await graph.timeline(entity: publicationEntity)).map((row) => row.id), [competing]);
    fixture.harness.kind = 'cancellation';
    expect((await fixture.summary()).actions, isEmpty);
    fixture.harness.kind = 'correction';
    fixture.harness.fact = correctedDecision;
    await fixture.exchange(correctedDecision);
    final fresh = await fixture.preview();
    await fixture.exchange('unrelated release discussion', target: await fixture.sessionFor(fixture.sibling));
    final callCount = fixture.harness.inputs.length;
    expect((await fixture.action(fresh, confirm)).text, contains('Published graph fact'));
    expect((await graph.query(entity: publicationEntity)).single.value, correctedDecision);
    expect(fixture.harness.inputs, hasLength(callCount));
    final other = await fixture.preview();
    await fixture.storage.sessions.updateSessionType(fixture.session.id, SessionType.archive);
    final recorded = fixture.posts.length;
    await fixture.click(other, confirm, thread: fixture.thread);
    expect(
      fixture.posts.skip(recorded).map((post) => post.text),
      everyElement('Publication is unavailable in this conversation.'),
    );
    expect((await graph.timeline(entity: publicationEntity)), hasLength(2));
  });

  test('invalidates stale previews when replacement delivery fails', () async {
    final graph = InMemoryTemporalKnowledgeGraphService();
    final fixture = ThreadPublicationFixture(ChannelType.googlechat, graph);
    await fixture.start();
    await fixture.exchange(sourceDecision);
    final handoff = await fixture.summary();
    final original = await fixture.action(handoff, review);
    fixture.failPreview = true;
    final unavailable = await fixture.edit(handoff, replacement(correctedDecision, domain: 'public'));
    expect(unavailable.viewer, fixture.sender);
    expect(unavailable.actions, isEmpty);
    expect(unavailable.text, contains('preview unavailable'));

    final finalReceipt = await fixture.action(original, confirm);
    expect(await graph.timeline(entity: publicationEntity), isEmpty);
    expect(finalReceipt.text, contains('expired'));
  });

  for (final change in ['replaced original', 'cleared lifetime', 'deleted session', 'removed admin grant']) {
    test('invalidates stale previews at canonical admission after $change', () async {
      final graph = InMemoryTemporalKnowledgeGraphService();
      final fixture = ThreadPublicationFixture(ChannelType.googlechat, graph);
      await fixture.start();
      await fixture.exchange(sourceDecision);
      final preview = await fixture.preview();
      final sessionId = fixture.session.id;
      final sourceMessages = fixture.storage.messages;
      final sessions = fixture.storage.sessions;
      switch (change) {
        case 'replaced original':
          final original = (await sourceMessages.getMessages(sessionId)).first;
          await sourceMessages.replaceMessageWithIdentity(
            sessionId: sessionId,
            messageId: original.id,
            content: correctedDecision,
            metadata: original.metadata,
          );
        case 'cleared lifetime':
          await fixture.channels.sessionFindings.mutations.run(
            sessionId,
            () => clearConversation(
              sessions: sessions,
              messages: sourceMessages,
              sessionId: sessionId,
              now: DateTime.utc(2026, 4, 10),
            ),
          );
        case 'deleted session':
          await sessions.updateSessionType(sessionId, SessionType.archive);
          await sessions.deleteSession(sessionId);
          expect(await sessions.getSession(sessionId), isNull);
        case 'removed admin grant':
          await fixture.close();
          await fixture.start(permitSender: false);
      }
      final receiptCount = fixture.posts.length;
      final modelCalls = fixture.harness.inputs.length;
      await fixture.click(preview, confirm, thread: fixture.thread);
      expect(await graph.timeline(entity: publicationEntity), isEmpty);
      expect(fixture.harness.inputs, hasLength(modelCalls));
      expect(fixture.posts.skip(receiptCount).map((post) => post.text), everyElement(isNot(contains(sourceDecision))));
    });
  }

  test('uses visible published evidence before dependent work', () async {
    final graph = InMemoryTemporalKnowledgeGraphService();
    final fixture = ThreadPublicationFixture(ChannelType.googlechat, graph);
    final clients = [
      for (final domain in ['eng', 'sales'])
        McpClientConfig(
          name: domain,
          tokenReference: domain,
          token: 'reader-$domain',
          domains: DomainLabels.parse([domain], field: 'domains'),
        ),
    ];
    await fixture.start(clients: clients);
    await fixture.exchange('$sourceDecision $privateDiscussion');
    final requests = <ContextResearchSynthesisRequest>[];
    final research = ContextResearchTool(
      scopeResolver: (_) async => const ContextResearchScope.sharedOnly(),
      authority: fixture.authority,
      synthesisToolless: true,
      sourceLinker: (_, locator, reader) =>
          'https://publication.example$sourceLinkPath?t=${createSourceLinkToken(layer: 'kg', locator: locator, reader: reader.id)}',
      synthesizer: ContextResearchSynthesizer.fromText((request) async {
        requests.add(request);
        final candidate = request.candidates.first;
        return jsonEncode({
          'statements': [
            {
              'text': candidate.text,
              'sourceRefs': [
                {'layer': 'kg', 'role': 'kg', 'locator': candidate.sourceRef.locator},
              ],
            },
          ],
        });
      }),
    );
    final tools = McpProtocolHandler()
      ..registerTool(fixture.writer)
      ..registerTool(research)
      ..registerTool(KgTimelineTool(authority: fixture.authority))
      ..registerTool(KgQueryTool(authority: fixture.authority));
    final route = mcpRoute(tools, clients: clients, gatewayToken: 'steward-token');
    Future<Map<String, dynamic>> rpc(String domain, String method, Map<String, Object?> params) async {
      final response = await route(
        Request(
          'POST',
          Uri.parse('http://localhost/mcp'),
          headers: {'authorization': 'Bearer reader-$domain', 'content-type': 'application/json'},
          body: jsonEncode({'jsonrpc': '2.0', 'id': 42, 'method': method, 'params': params}),
        ),
      );
      expect(response.statusCode, 200);
      return jsonDecode(await response.readAsString()) as Map<String, dynamic>;
    }

    Future<String> ask(String domain) async => resultText(
      toolResult(
        await rpc(domain, 'tools/call', {
          'name': 'context_research',
          'arguments': {'query': 'When does Öresund launch?'},
        }),
      ),
    );
    final list = await rpc('eng', 'tools/list', {});
    expect(
      (list['result']['tools'] as List).map((tool) => tool['name']),
      unorderedEquals(['context_research', 'kg_query', 'kg_timeline']),
    );
    expect(await ask('eng'), contains('no_sources_found'));
    expect(requests, isEmpty);
    final admitted = await fixture.sessionFor(fixture.sibling);
    final filtered = await fixture.filteredSession();
    TurnProvenance asPat(Session session) => fixture.channels.findingsProvenance(session, fixture.member)!;
    final admission = ChannelDevelopmentAdmission(fixture.channels.currentRowFor);
    final tasks = TaskService(InMemoryTaskRepository(), workRefusal: admission.workRefusal);
    addTearDown(tasks.dispose);
    final taskCreate = TaskCreateTool(tasks: tasks);
    Future<ToolResult> askAsPat(Session session) => research.callWithContext(
      {'query': 'When does Öresund launch?'},
      McpCallerContext(
        authorityId: 'pat',
        sourceEvent: 'explicit-question',
        sessionId: session.id,
        turn: asPat(session),
      ),
    );
    final absent = await askAsPat(admitted) as ToolResultText;
    expect(absent.content, contains('no_sources_found'));
    expect(requests, isEmpty);
    expect(await tasks.list(), isEmpty);
    final first = await fixture.preview();
    await fixture.action(first, confirm);
    final monday = (await graph.query(entity: publicationEntity)).single.id;
    expect(await ask('eng'), contains(sourceDecision));
    expect(await ask('sales'), contains('no_sources_found'));
    final namedWrite = await rpc('eng', 'tools/call', {'name': 'kg_add', 'arguments': replacement('Forged')});
    expect(namedWrite['error']['message'], 'Tool not available: kg_add');

    final invalidator = KgInvalidateTool(kg: graph, authority: fixture.authority);
    expect(
      await invalidator.callWithContext({
        'id': monday,
        'invalidated_at': '2026-04-08',
        'reason': 'Decision corrected',
      }, const McpCallerContext(authorityId: 'steward', sourceEvent: 'fixture', deployment: true)),
      isA<ToolResultText>(),
    );
    await fixture.exchange(correctedDecision);
    fixture.harness.fact = correctedDecision;
    fixture.harness.validFrom = '2026-04-09';
    final second = await fixture.preview();
    await fixture.action(second, confirm);
    final packet = await ask('eng');
    expect(
      packet,
      allOf(
        contains(correctedDecision),
        contains('https://publication.example$sourceLinkPath'),
        isNot(contains(privateDiscussion)),
      ),
    );
    expect(await ask('sales'), contains('no_sources_found'));
    expect(requests, hasLength(2));
    final timeline = await rpc('eng', 'tools/call', {
      'name': 'kg_timeline',
      'arguments': {'entity': publicationEntity},
    });
    final versions = resultPayload(toolResult(timeline))['facts'] as List;
    expect(versions.map((fact) => fact['value']), [sourceDecision, correctedDecision]);
    expect(versions.first['invalidated_at'], '2026-04-08T00:00:00.000Z');
    final history = await rpc('eng', 'tools/call', {
      'name': 'kg_query',
      'arguments': {'entity': publicationEntity, 'as_of': '2026-04-07'},
    });
    expect((resultPayload(toolResult(history))['facts'] as List).single['value'], sourceDecision);

    final destinationAnswer = await askAsPat(admitted) as ToolResultText;
    final restrictedAnswer = await askAsPat(filtered) as ToolResultText;
    for (final answer in [destinationAnswer, restrictedAnswer]) {
      expect(answer.content, allOf(contains(correctedDecision), isNot(contains(privateDiscussion))));
    }
    final link = RegExp(r'https://publication.example/knowledge/source\?t=([a-zA-Z0-9_-]+)')
        .firstMatch(restrictedAnswer.content)!
        .group(1)!;
    final target = validateSourceLinkToken(link)!;
    expect(target.reader, asPat(filtered).admittingRow!.id);
    expect(await fixture.authority.openSourceLink(target), isNotNull);
    final prepare = {
      'title': 'Prepare the Thursday launch',
      'description': 'Confirm the Wednesday dependency before scheduling the launch.',
    };
    final denied = await taskCreate.callWithContext(
      prepare,
      McpCallerContext(authorityId: 'pat', sourceEvent: 'filtered-action', turn: asPat(filtered)),
    );
    expect((denied as ToolResultError).message, contains('development: true'));
    expect(await tasks.list(), isEmpty);
    await taskCreate.callWithContext(
      prepare,
      McpCallerContext(authorityId: 'pat', sourceEvent: 'permitted-action', turn: asPat(admitted)),
    );
    final prepared = (await tasks.list()).single;
    expect(prepared.description, contains('Wednesday dependency'));
    expect(prepared.origin.threadId, asPat(admitted).threadId);
    expect(prepared.origin.senderId, fixture.member);
    fixture.manager.revokeGroup(fixture.type, fixture.filteredGroup);
    expect(await fixture.authority.openSourceLink(target), isNull);
  });
}
