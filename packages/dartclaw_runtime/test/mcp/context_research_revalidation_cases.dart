part of 'context_research_tool_test.dart';

void _revalidationCases(
  Directory Function() workspace,
  TemporalKnowledgeGraphService Function() graph,
  MemoryCorpusService Function() corpus,
  _RecordingSearchBackend Function() search,
  List<ContextResearchMetrics> Function() metrics,
) {
  group('withholds the packet when any supplied input fails revalidation', () {
    for (final change in [
      'fact invalidation',
      'memory revision',
      'private scope',
      'scope during reopen',
      'reader',
      'unreadable wiki',
      'failed synthesis',
    ]) {
      test(change, () async {
        const row = AllowlistRowRef(ChannelType.slack, AllowlistKind.group, 'CENG');
        final eng = DomainLabels.parse(['eng'], field: 'domains');
        final isMemory = const {'memory revision', 'private scope', 'scope during reopen'}.contains(change);
        var canRead = true;
        var private = isMemory;
        final pauseWiki = _PausedWikiRead(workspace().path);
        final authority = KnowledgeReadAuthority(
          kg: graph(),
          mcpClients: const [],
          wiki: change == 'scope during reopen' ? pauseWiki : WikiSearchSource(workspaceDir: workspace().path),
          readerRowAllowed: (_) => canRead,
          allowlistRows: GroupConfigResolver.fromChannelEntries({
            ChannelType.slack: [GroupEntry(id: row.rowId, domains: eng)],
          }),
        );
        final caller = isMemory
            ? _agentCaller
            : McpCallerContext(
                authorityId: 'agent:main',
                sourceEvent: 'test',
                turn: TurnProvenance.channel(channelType: row.channelType, sessionKey: 'fixture', admittingRow: row),
              );
        final wiki = File('${workspace().path}/wiki/support.md')
          ..writeAsStringSync('---\ndomains: [eng]\n---\nrelease supporting source');
        final factId = await graph().addFact(
          entity: 'release',
          predicate: 'status',
          value: 'release sensitive fact',
          validFrom: '2026-01-01',
          source: 'fixture',
          domains: eng,
        );
        final apply = MemoryApplyService(corpus: corpus(), reconcileIndex: (_, _, _, _, _) async {});
        final provenance = MemorySourceRef(sourceLocator: 'test', audiencePrincipal: 'owner');
        var revision = (await corpus().readCorpus()).index.metadata.revision;
        if (isMemory) {
          await apply.apply(
            {
              'expectedRevision': revision,
              'operations': [
                {'kind': 'add', 'correlationId': 'memory', 'topic': 'release', 'content': 'private-memory-marker'},
              ],
            },
            userId: 'owner',
            provenance: provenance,
          );
          await _projectMemory(corpus(), search());
          expect(search().results.single.text, 'private-memory-marker');
          revision = (await corpus().readCorpus()).index.metadata.revision;
        }

        final entered = Completer<ContextResearchSynthesisRequest>();
        final completed = Completer<void>();
        final tool = ContextResearchTool(
          authority: authority,
          scopeResolver: (_) async => private
              ? ContextResearchScope.private(principal: 'owner', memorySearch: search(), memoryCorpus: corpus())
              : const ContextResearchScope.sharedOnly(),
          synthesisToolless: true,
          sourceLinker: (_, _, _) => fail('a refused call must mint no links'),
          metricsSink: (event) async => metrics().add(event),
          synthesizer: ContextResearchSynthesizer.fromText((request) async {
            entered.complete(request);
            await completed.future;
            if (change == 'failed synthesis') throw StateError('provider detail with private-marker');
            return _candidateSynthesizer(request);
          }),
        );
        final pending = tool.callWithContext({'query': 'release'}, caller);
        final input = await entered.future;
        expect(input.candidates.map((candidate) => candidate.sourceRef.locator), [
          if (isMemory) search().results.single.locator,
          '$factId',
          'wiki/support.md',
        ]);
        switch (change) {
          case 'fact invalidation':
            expect(await graph().invalidate(id: factId, invalidatedAt: '2026-01-02', reason: 'Corrected'), isTrue);
          case 'memory revision':
            final id = search().results.single.locator;
            await apply.apply(
              {
                'expectedRevision': revision,
                'operations': [
                  {
                    'kind': 'revise',
                    'correlationId': 'memory',
                    'targetId': id,
                    'expectedEntryRevision': 1,
                    'topic': 'release',
                    'state': 'active',
                    'content': 'updated memory',
                  },
                ],
              },
              userId: 'owner',
              provenance: provenance,
            );
            await _projectMemory(corpus(), search());
            expect(search().results.single.text, 'updated memory');
          case 'private scope':
            private = false;
          case 'reader' || 'failed synthesis':
            canRead = false;
          case 'unreadable wiki':
            wiki.writeAsBytesSync([0xff]);
        }
        completed.complete();
        if (change == 'scope during reopen') {
          await pauseWiki.entered.future;
          private = false;
          pauseWiki.released.complete();
        }
        final result = await pending as ToolResultError;
        expect(result.message, 'Error: context_research inputs could not be verified');
        expect(metrics().single.sourcesCount, input.candidates.length);
        expect(metrics().single.outputTokens, change == 'failed synthesis' ? 0 : greaterThan(0));
      });
    }
  });
}

final class _PausedWikiRead extends WikiSearchSource {
  new(String workspaceDir) : super(workspaceDir: workspaceDir);

  final entered = Completer<void>();
  final released = Completer<void>();

  @override
  Future<MemorySearchResult?> resolve(String locator, {DomainLabels? anyLabelOf}) async {
    entered.complete();
    await released.future;
    return super.resolve(locator, anyLabelOf: anyLabelOf);
  }
}
