part of 'context_research_tool_test.dart';

void _evidenceCases(Directory Function() workspace, TemporalKnowledgeGraphService Function() graph) {
  group('evidence in research', () {
    const owner = McpCallerContext(authorityId: 'owner', sourceEvent: 'test', deployment: true);
    const client = McpCallerContext(
      authorityId: 'mcp-client:eng-ide',
      sourceEvent: 'test',
      knowledgeScope: McpKnowledgeScope.sharedOnly,
    );
    McpCallerContext engineering({bool delegated = false}) => McpCallerContext(
      authorityId: 'agent:eng-helper',
      sourceEvent: 'test',
      turn: TurnProvenance.channel(
        channelType: ChannelType.slack,
        sessionKey: 'agent:eng-helper:slack:group:C0ENG',
        admittingRow: const AllowlistRowRef(ChannelType.slack, AllowlistKind.group, 'C0ENG'),
        delegated: delegated,
      ),
    );

    late EvidenceReadFixture fixture;
    late List<ContextResearchSynthesisRequest> inputs;
    setUp(() {
      fixture = EvidenceReadFixture();
      inputs = [];
    });

    void writeReleaseWiki(String file, String text) =>
        File('${workspace().path}/wiki/$file.md').writeAsStringSync('---\ndomains: [eng]\n---\n$text');

    ContextResearchTool research({
      bool toolless = true,
      ContextResearchSynthesizer synthesize = _candidateSynthesizer,
      ContextResearchSourceLinker? link,
    }) {
      final authority = KnowledgeReadAuthority(
        kg: graph(),
        wiki: WikiSearchSource(workspaceDir: workspace().path),
        mcpClients: [
          McpClientConfig(
            name: 'eng-ide',
            tokenReference: 'fixture',
            token: 'test',
            domains: DomainLabels.parse(['eng'], field: 'domains'),
          ),
        ],
        allowlistRows: GroupConfigResolver.fromChannelEntries({
          ChannelType.slack: [
            GroupEntry(
              id: 'C0ENG',
              domains: DomainLabels.parse(['eng'], field: 'domains'),
            ),
          ],
        }),
        evidence: EvidenceStore(fixture),
        evidenceSearch: fixture.search,
      );
      return ContextResearchTool(
        synthesisToolless: toolless,
        authority: authority,
        scopeResolver: (_) async => const ContextResearchScope.sharedOnly(),
        sourceLinker: link,
        synthesizer: (request) {
          inputs.add(request);
          return synthesize(request);
        },
      );
    }

    Map<String, dynamic> packet(ToolResult result) => _decodeResult(result)['packet'] as Map<String, dynamic>;
    Iterable<Map<String, dynamic>> refs(ToolResult result) =>
        (packet(result)['sourceList'] as List).cast<Map<String, dynamic>>();

    test('keeps conflicting layers separate and attaches only the stored evidence URL', () async {
      writeReleaseWiki('release', 'release runs on Fridays');
      fixture.add('eng', 'release moved to Tuesdays', ['eng']);
      await graph().addFact(
        entity: 'release',
        predicate: 'day',
        value: 'Friday',
        validFrom: '2026-01-01',
        source: 'test',
      );
      final linked = <CitationLayer>[];
      final tool = research(
        link: (layer, locator, _) {
          linked.add(layer);
          return 'https://dartclaw.example/knowledge/source/$locator';
        },
      );
      final result = await tool.callWithContext({'query': 'release'}, owner);
      final request = inputs.single;
      final evidence = request.candidates.singleWhere(
        (candidate) => candidate.sourceRef.layer == CitationLayer.evidence,
      );
      expect(evidence.text, 'release moved to Tuesdays');
      expect(
        request.candidates.singleWhere((candidate) => candidate.sourceRef.layer == CitationLayer.wiki).text,
        contains('release runs on Fridays'),
      );
      expect(evidence.sourceRef.toJson(), {
        'layer': 'evidence',
        'role': 'evidence',
        'locator': evidenceFixtureLocator('eng'),
        'label': evidenceFixtureSource,
        'url': evidenceFixtureUrl('eng'),
        'author': 'kim',
        'provenance': 'third-party',
      });
      expect(refs(result).singleWhere((ref) => ref['layer'] == 'evidence'), evidence.sourceRef.toJson());
      expect(linked, unorderedEquals([CitationLayer.wiki, CitationLayer.kg]));
      for (final ref in refs(result).where((ref) => ref['layer'] != 'evidence')) {
        expect(ref['url'], startsWith('https://dartclaw.example/knowledge/source/'));
      }
      expect(tool.description, allOf(contains('Evidence references'), contains('withheldLayers')));
    });

    test('a reply carrying a forged URL on an evidence reference fails the closed schema', () async {
      fixture.add('eng', 'release moved to Tuesdays', ['eng']);
      const forged = 'https://attacker.example/forged';
      final result = await research(
        link: (_, _, _) => fail('An invalid reply must never reach the linker.'),
        synthesize: (_) async => jsonEncode({
          'statements': [
            {
              'text': 'release moved to Tuesdays',
              'sourceRefs': [
                {'layer': 'evidence', 'locator': evidenceFixtureLocator('eng'), 'role': 'evidence', 'url': forged},
              ],
            },
          ],
        }),
      ).callWithContext({'query': 'release'}, owner);
      expect(result, isA<ToolResultError>());
      expect(
        (result as ToolResultError).message,
        allOf(startsWith('Error: context_research synthesis failed:'), contains('sourceRefs'), isNot(contains(forged))),
      );
    });

    test('appends eight admitted hits after the unchanged capped list for live and delegated turns', () async {
      for (var i = 0; i < 30; i++) {
        fixture.add('sales-$i', 'release release release', ['sales']);
        writeReleaseWiki('release-$i', 'release on Fridays');
      }
      for (var i = 0; i < 10; i++) {
        fixture.add('eng-$i', 'release on Tuesday', ['eng']);
      }
      fixture.add('public', 'release near noon', ['public']);
      for (final delegated in [false, true]) {
        final caller = engineering(delegated: delegated);
        await research(toolless: false).callWithContext({'query': 'release'}, caller);
        final without = inputs.last.candidates;
        await research().callWithContext({'query': 'release'}, caller);
        final withEvidence = inputs.last.candidates;
        expect(without, hasLength(24));
        expect(
          withEvidence.take(without.length).map((c) => c.sourceRef.toJson()),
          without.map((c) => c.sourceRef.toJson()),
        );
        expect(withEvidence.skip(without.length).map((c) => c.sourceRef.locator), [
          for (var i = 0; i < 8; i++) evidenceFixtureLocator('eng-$i'),
        ]);
        expect(withEvidence.any((c) => c.sourceRef.layer == CitationLayer.memory), isFalse);
      }
    });

    test('hidden and tombstoned-only answers equal an absent query for a filtered client', () async {
      fixture.add('sales', 'pricing', ['sales']);
      fixture.add('retired', 'pricing', ['eng']);
      fixture.records.remove('retired');
      final tool = research();
      final hidden = (await tool.callWithContext({'query': 'pricing'}, client) as ToolResultText).content;
      final absent = (await tool.callWithContext({'query': 'quarterly-forecast'}, client) as ToolResultText).content;
      expect(hidden, absent);
      final json = jsonDecode(hidden) as Map<String, dynamic>;
      expect(json['status'], 'no_sources_found');
      expect(json['packet'], isNot(contains('withheldLayers')));
      expect(json['metrics'], containsPair('sourcesCount', 0));
      expect(json['metrics'], containsPair('inputTokens', 0));
      expect(inputs, isEmpty);
      expect(
        refs(await tool.callWithContext({'query': 'pricing'}, owner)).single['locator'],
        evidenceFixtureLocator('sales'),
      );
    });

    test('withholds visible evidence and ignores citations the model never received', () async {
      writeReleaseWiki('release', 'release runs on Fridays');
      fixture.add('eng', 'release moved to tuesdays', ['eng']);
      final tool = research(
        toolless: false,
        synthesize: (_) async => jsonEncode({
          'statements': [
            {
              'text': 'Unverified evidence claim.',
              'sourceRefs': [
                {'layer': 'evidence', 'locator': evidenceFixtureLocator('eng'), 'role': 'evidence'},
              ],
            },
          ],
        }),
      );
      final release = await tool.callWithContext({'query': 'release'}, owner);
      expect(inputs.single.candidates.map((candidate) => candidate.sourceRef.layer), [CitationLayer.wiki]);
      expect(packet(release)['withheldLayers'], ['evidence']);
      expect(packet(release)['statements'], [
        {'text': 'Unverified evidence claim.', 'sourceRefs': [], 'unattributed': true},
      ]);
      final evidenceOnly = await tool.callWithContext({'query': 'tuesdays'}, owner);
      expect(_decodeResult(evidenceOnly)['status'], 'no_sources_found');
      expect(packet(evidenceOnly)['withheldLayers'], ['evidence']);
      const absent = {'query': 'quarterly-forecast'};
      for (final caller in [owner, client]) {
        expect(
          (await tool.callWithContext(absent, caller) as ToolResultText).content,
          (await research().callWithContext(absent, caller) as ToolResultText).content,
        );
      }
      expect(inputs, hasLength(1));
    });

    test('drops evidence tombstoned between retrieval and citation assembly', () async {
      fixture.add('eng', 'release moved to Tuesdays', ['eng']);
      final result = await research(
        synthesize: (request) {
          expect(request.candidates.single.sourceRef.locator, evidenceFixtureLocator('eng'));
          fixture.records.remove('eng');
          return _candidateSynthesizer(request);
        },
      ).callWithContext({'query': 'release'}, engineering());
      expect(refs(result), isEmpty);
      expect(packet(result)['statements'], [
        {'text': 'release moved to Tuesdays', 'sourceRefs': [], 'unattributed': true},
      ]);
    });
  });
}
