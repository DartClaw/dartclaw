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
      Future<String> Function(ContextResearchSynthesisRequest) synthesize = _candidateSynthesizer,
      ContextResearchSourceLinker? link,
      TemporalKnowledgeGraphService? overrideGraph,
      WikiSearchSource? wiki,
    }) {
      final authority = KnowledgeReadAuthority(
        kg: overrideGraph ?? graph(),
        wiki: wiki ?? WikiSearchSource(workspaceDir: workspace().path),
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
        synthesizer: ContextResearchSynthesizer.fromText((request) {
          inputs.add(request);
          return synthesize(request);
        }),
      );
    }

    Map<String, dynamic> packet(ToolResult result) => _decodeResult(result)['packet'] as Map<String, dynamic>;
    Iterable<Map<String, dynamic>> refs(ToolResult result) =>
        (packet(result)['sourceList'] as List).cast<Map<String, dynamic>>();

    test('preserves attribution and diagnostics for verified inputs and separates scoped empty answers from incomplete research', () async {
      const request = {'query': 'release'};
      final scoped = research();
      final absent = await scoped.callWithContext(request, client) as ToolResultText;
      fixture.add('hidden', 'release contains a hidden proposal', ['sales']);
      await graph().addFact(
        entity: 'release',
        predicate: 'date',
        value: 'Hidden deadline',
        validFrom: '2026-01-01',
        source: 'hidden private locator',
        domains: DomainLabels.parse(['sales'], field: 'domains'),
      );
      final hiddenOnly = await scoped.callWithContext(request, client) as ToolResultText;
      expect(hiddenOnly.content, absent.content);
      expect(_decodeResult(hiddenOnly)['status'], 'no_sources_found');
      expect(_decodeResult(hiddenOnly)['metrics'], containsPair('sourcesCount', 0));
      expect(inputs, isEmpty);

      fixture.add('admitted', 'release includes an unconfirmed proposal', ['eng']);
      final partial = research(
        toolless: false,
        overrideGraph: _ThrowingKg(fixture),
        synthesize: (input) async {
          expect(input.candidates.map((c) => c.sourceRef.locator), ['wiki/a.md', 'wiki/b.md']);
          Map<String, String> wikiRef(String locator) => {'layer': 'wiki', 'role': 'wiki', 'locator': locator};
          return jsonEncode({
            'statements': [
              {
                'text': 'Supported release schedule.',
                'sourceRefs': [wikiRef('wiki/a.md')],
              },
              {
                'text': 'Separate unsupported claim.',
                'sourceRefs': [wikiRef('wiki/unavailable.md')],
              },
              {
                'text': 'Long trailing statement ${'x' * 1600}',
                'sourceRefs': [wikiRef('wiki/b.md')],
              },
            ],
          });
        },
      );
      final noInput = await partial.callWithContext(request, client) as ToolResultText;
      expect(_decodeResult(noInput)['status'], 'no_sources_found');
      expect(packet(noInput), containsPair('degradedLayers', ['kg']));
      expect(packet(noInput), containsPair('withheldLayers', ['evidence']));
      expect(packet(noInput)['statements'], isEmpty);
      expect(noInput.content, isNot(absent.content));
      expect(inputs, isEmpty);

      writeReleaseWiki('a', 'release present in one healthy layer');
      writeReleaseWiki('b', 'release has an independent citation');
      final result = await partial.callWithContext({...request, 'token_budget': 180}, client);
      expect(_decodeResult(result)['status'], 'ok');
      expect(packet(result), containsPair('degradedLayers', ['kg']));
      expect(packet(result), containsPair('withheldLayers', ['evidence']));
      expect(_decodeResult(result)['metrics'], allOf(containsPair('truncated', true), containsPair('sourcesCount', 2)));
      final statements = (packet(result)['statements'] as List).cast<Map<String, dynamic>>();
      expect(statements, hasLength(2));
      expect(statements.first['text'], 'Supported release schedule.');
      expect((statements.first['sourceRefs'] as List).single, containsPair('locator', 'wiki/a.md'));
      expect(statements.last, {'text': 'Separate unsupported claim.', 'sourceRefs': [], 'unattributed': true});
      expect(refs(result).map((ref) => ref['locator']), ['wiki/a.md']);
      expect(inputs, hasLength(1));
      expect(
        partial.description,
        allOf(contains('degradedLayers'), contains('withheldLayers'), contains('incomplete')),
      );
    });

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
        'sourceTime': '2026-11-01T00:00:00.000Z',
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

    test(
      'withholds the packet when any supplied input fails revalidation and checks the healthy set at its cap',
      () async {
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
          final wiki = _CountingWiki(workspace().path);
          final afterSynthesis = <String>[];
          final result = await research(
            wiki: wiki,
            synthesize: (request) async {
              expect(wiki.reopened, isEmpty);
              fixture.reopened.clear();
              afterSynthesis.addAll(request.candidates.skip(24).map((c) => c.sourceRef.locator));
              // A claim without citations still requires checking every input once.
              return '{"statements":[{"text":"Unattributed claim.","sourceRefs":[]}]}';
            },
          ).callWithContext({'query': 'release'}, caller);
          expect(_decodeResult(result)['status'], 'ok');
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
          expect(wiki.reopened, withEvidence.take(24).map((c) => c.sourceRef.locator));
          expect(fixture.reopened, afterSynthesis);
        }
      },
    );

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

    test('withholds the packet when any supplied input fails revalidation after an evidence tombstone', () async {
      fixture.add('eng', 'release moved to Tuesdays', ['eng']);
      writeReleaseWiki('release', 'release on Fridays');
      final result = await research(
        link: (_, _, _) => fail('The withdrawn packet must not mint a link.'),
        synthesize: (request) {
          expect(request.candidates.map((c) => c.sourceRef.locator), [
            'wiki/release.md',
            evidenceFixtureLocator('eng'),
          ]);
          fixture.records.remove('eng');
          return _candidateSynthesizer(request);
        },
      ).callWithContext({'query': 'release'}, engineering());
      expect((result as ToolResultError).message, 'Error: context_research inputs could not be verified');
      expect(inputs, hasLength(1));
    });
  });
}
