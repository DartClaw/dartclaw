import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide GoogleJwtVerifier, TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/auth/hmac_signature.dart';
import 'package:dartclaw_runtime/src/auth/session_token.dart' show createSessionToken, sessionTtl;
import 'package:dartclaw_runtime/src/auth/source_link_token.dart';
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show InMemoryTemporalKnowledgeGraphService;
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:test/test.dart';

import '../test_utils.dart';

void main() {
  setUpAll(() async => initTemplates(await resolveTemplatesDir()));
  tearDownAll(() => resetTemplates());

  late Directory tempDir;
  late KvService kvService;
  late SessionService sessions;
  late MessageService messages;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_source_route_test_');
    kvService = KvService(filePath: '${tempDir.path}/kv.json');
    sessions = SessionService(baseDir: tempDir.path);
    messages = MessageService(baseDir: tempDir.path);
  });

  tearDown(() async {
    await kvService.dispose();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  group('GET /knowledge/source', () {
    final key = 'a' * 64;
    late InMemoryTemporalKnowledgeGraphService kg;

    setUp(() {
      kg = InMemoryTemporalKnowledgeGraphService();
      File('${tempDir.path}/workspace/wiki/onboarding.md')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('# Onboarding\n\nShared `team` knowledge.');
    });

    Router sourceRouter({
      String? gatewayToken,
      String authMode = 'token',
      EventBus? eventBus,
      AuthRateLimiter? rateLimiter,
      List<McpClientConfig> clients = const [],
      bool withAuthority = true,
      KnowledgeReadAuthority? authorityOverride,
    }) {
      final authority =
          authorityOverride ??
          (withAuthority
              ? KnowledgeReadAuthority(
                  kg: kg,
                  mcpClients: clients,
                  wiki: WikiSearchSource(workspaceDir: '${tempDir.path}/workspace'),
                )
              : null);
      return webRoutes(
        sessions,
        messages,
        kvService: kvService,
        knowledgeReadAuthorityGetter: () => authority,
        gatewayToken: gatewayToken,
        eventBus: eventBus,
        rateLimiter: rateLimiter,
        config: DartclawConfig(
          server: ServerConfig(dataDir: tempDir.path),
          gateway: GatewayConfig(authMode: authMode),
        ),
        dataDir: tempDir.path,
      );
    }

    /// The route behind the real auth middleware, so a request with no credential proves the exemption.
    Handler sourceHandler({
      String? gatewayToken,
      String authMode = 'token',
      EventBus? eventBus,
      AuthRateLimiter? rateLimiter,
      List<McpClientConfig> clients = const [],
      bool withAuthority = true,
      KnowledgeReadAuthority? authorityOverride,
    }) {
      final router = sourceRouter(
        gatewayToken: gatewayToken,
        authMode: authMode,
        eventBus: eventBus,
        rateLimiter: rateLimiter,
        clients: clients,
        withAuthority: withAuthority,
        authorityOverride: authorityOverride,
      );
      if (authMode == 'none') return router.call;
      return const Pipeline()
          .addMiddleware(
            authMiddleware(
              tokenService: TokenService(token: gatewayToken!),
              gatewayToken: gatewayToken,
            ),
          )
          .addHandler(router.call);
    }

    String wikiToken(String locator, {String? signedWith = 'a', DateTime? now, String reader = 'owner'}) =>
        createSourceLinkToken(
          layer: 'wiki',
          locator: locator,
          reader: reader,
          key: signedWith == null ? null : signedWith * 64,
          now: now,
        );

    String legacyWikiToken(String locator) {
      final payload = base64Url
          .encode(
            utf8.encode(
              jsonEncode({'layer': 'wiki', 'locator': locator, 'iat': DateTime.now().millisecondsSinceEpoch}),
            ),
          )
          .replaceAll('=', '');
      return '$payload.${hmacSign('source-link\u0000$payload', key)}';
    }

    final eng = McpClientConfig(
      name: 'eng',
      tokenReference: 'ENG',
      token: 'eng',
      domains: DomainLabels.parse(['eng'], field: 'domains'),
    );

    Request get(String? token) =>
        Request('GET', Uri.parse('http://localhost/knowledge/source${token == null ? '' : '?t=$token'}'));

    Request wikiViewGet(String locator) => Request('GET', Uri.parse('http://localhost/knowledge/wiki/$locator'));

    test('reauthorizes published links after revoking the reader during an in-flight fact open', () async {
      final graph = _PausedFactLookup(kg);
      var active = true;
      const row = AllowlistRowRef(ChannelType.slack, AllowlistKind.group, 'CENG');
      final authority = KnowledgeReadAuthority(
        kg: graph,
        mcpClients: const [],
        readerRowAllowed: (_) => active,
        allowlistRows: GroupConfigResolver.fromChannelEntries({
          ChannelType.slack: [GroupEntry(id: row.rowId, domains: eng.domains)],
        }),
      );
      final id = await kg.addFact(
        entity: 'release',
        predicate: 'day',
        value: 'Monday',
        source: 'fixture',
        validFrom: '2026-01-01',
        domains: eng.domains!,
      );
      final handler = sourceHandler(gatewayToken: key, authorityOverride: authority);
      final token = createSourceLinkToken(layer: 'kg', locator: '$id', reader: row.id, key: key);
      final pending = handler(get(token));
      await graph.entered.future;
      active = false;
      graph.released.complete();
      final response = await pending;
      expect(response.statusCode, 404);
      expect(await response.readAsString(), await (await handler(get(token))).readAsString());
    });

    test('reauthorizes published links across source changes and reader restart', () async {
      final page = File('${tempDir.path}/workspace/wiki/release.md');
      void writeWiki(String label) => page.writeAsStringSync('---\ndomains: [$label]\n---\n# Release\nRelease wiki');
      final origin = await sessions.createSession(type: SessionType.user);
      final original = await messages.insertMessage(sessionId: origin.id, role: 'user', content: 'PRIVATE-THREAD');
      Future<int> publish(String value, String from) => kg.addFact(
        entity: 'release',
        predicate: 'day',
        value: value,
        validFrom: from,
        source: 'PRIVATE-THREAD/${origin.id}/${original.id}',
        domains: eng.domains!,
      );
      final monday = await publish('Monday', '2026-01-01');
      writeWiki('eng');
      var issueAt = DateTime.now();
      final authority = KnowledgeReadAuthority(
        kg: kg,
        mcpClients: [eng],
        wiki: WikiSearchSource(workspaceDir: '${tempDir.path}/workspace'),
      );
      final research = ContextResearchTool(
        authority: authority,
        scopeResolver: (_) async => const ContextResearchScope.sharedOnly(),
        synthesisToolless: true,
        sourceLinker: (layer, locator, reader) =>
            'http://localhost$sourceLinkPath?t=${createSourceLinkToken(layer: layer.wireName, locator: locator, reader: reader.id, key: key, now: issueAt)}',
        synthesizer: ContextResearchSynthesizer.fromText(
          (input) async => jsonEncode({
            'statements': [
              for (final candidate in input.candidates)
                {
                  'text': candidate.text,
                  'sourceRefs': [
                    {
                      'layer': candidate.sourceRef.layer.wireName,
                      'role': candidate.sourceRef.role,
                      'locator': candidate.sourceRef.locator,
                    },
                  ],
                },
            ],
          }),
        ),
      );
      Future<Map<String, String>> mint({String? asOf}) async {
        final result = await research.callWithContext(
          {'query': 'release', 'as_of': ?asOf},
          const McpCallerContext(
            authorityId: 'mcp-client:eng',
            sourceEvent: 'test',
            knowledgeScope: McpKnowledgeScope.sharedOnly,
          ),
        ) as ToolResultText;
        final refs = ((jsonDecode(result.content) as Map)['packet'] as Map)['sourceList'] as List;
        return {
          for (final ref in refs.cast<Map<String, dynamic>>())
            ref['locator'] as String: Uri.parse(ref['url'] as String).queryParameters['t']!,
        };
      }

      final links = await mint();
      final oldWiki = links['wiki/release.md']!;
      final oldFact = links['$monday']!;
      final handler = sourceHandler(gatewayToken: key, clients: [eng]);
      expect(await (await handler(get(oldWiki))).readAsString(), contains('Release wiki'));
      expect(await (await handler(get(oldFact))).readAsString(), contains('Monday'));

      writeWiki('sales');
      final narrowed = await handler(get(oldWiki));
      expect(narrowed.statusCode, 404);
      final refusal = await narrowed.readAsString();
      writeWiki('eng');
      final publicOnly = sourceHandler(
        gatewayToken: key,
        clients: const [McpClientConfig(name: 'eng', tokenReference: 'ENG', token: 'eng', domains: DomainLabels.empty)],
      );
      for (final token in [oldWiki, oldFact]) {
        final denied = await publicOnly(get(token));
        expect(denied.statusCode, 404);
        expect(await denied.readAsString(), refusal);
      }
      writeWiki('public');
      expect(await (await publicOnly(get(oldWiki))).readAsString(), contains('Release wiki'));
      writeWiki('eng');
      issueAt = issueAt.subtract(sessionTtl + const Duration(days: 1));
      final expired = (await mint())['wiki/release.md']!;
      expect(await (await handler(get(expired))).readAsString(), refusal);
      page.deleteSync();
      expect(await (await handler(get(oldWiki))).readAsString(), refusal);

      expect(await kg.invalidate(id: monday, invalidatedAt: '2026-01-05', reason: 'Corrected'), isTrue);
      final thursday = await publish('Thursday', '2026-01-05');
      await sessions.deleteSession(origin.id);
      expect(await sessions.getSession(origin.id), isNull);
      issueAt = DateTime.now();
      final corrected = await mint();
      final prior = await mint(asOf: '2026-01-02');
      expect(corrected.keys, ['$thursday']);
      expect(prior.keys, ['$monday']);
      for (final token in [oldFact, prior['$monday']]) {
        final history = await handler(get(token));
        expect(history.statusCode, 200);
        expect(
          await history.readAsString(),
          allOf(contains('Monday'), contains('Invalidated'), isNot(contains('PRIVATE-THREAD'))),
        );
      }
      final current = await handler(get(corrected['$thursday']));
      expect(current.statusCode, 200);
      expect(await current.readAsString(), allOf(contains('Thursday'), isNot(contains(origin.id))));
      final restarted = sourceHandler(gatewayToken: key);
      for (final token in [oldFact, prior['$monday'], corrected['$thursday']]) {
        final revoked = await restarted(get(token));
        expect(revoked.statusCode, 404);
        expect(await revoked.readAsString(), refusal);
      }
    });

    test('a link opens the cited wiki page read-only with no session and sets no cookie', () async {
      final res = await sourceHandler(gatewayToken: key)(get(wikiToken('wiki/onboarding.md')));
      final body = await res.readAsString();

      expect(res.statusCode, 200);
      expect(res.headers['content-type'], contains('text/html'));
      expect(res.headers.keys.map((name) => name.toLowerCase()), isNot(contains('set-cookie')));
      expect(body, contains('data-markdown'));
      expect(body, isNot(contains('# Onboarding')), reason: 'the title heading is shown once, as the page title');
      expect(body, contains('<h1 class="t-display">Onboarding</h1>'));
      expect(body, contains('Shared `team` knowledge.'));
      expect(body, isNot(contains('class="sidebar"')));
      expect(body, isNot(contains('id="topbar"')));
      expect(body, isNot(contains('<div class="shell"')));
      expect(body, isNot(contains('restart-banner')));
    });

    test('a filtered wiki or graph source link never reveals its labels', () async {
      File('${tempDir.path}/workspace/wiki/release.md')
          .writeAsStringSync('---\ndomains: [eng, ops]\n---\n# Release\nRelease notes.');
      final id = await kg.addFact(
        entity: 'Release',
        predicate: 'owner',
        value: 'Engineering',
        validFrom: '2026-01-01T00:00:00Z',
        source: 'wiki/release.md',
        domains: DomainLabels.parse(['eng'], field: 'domains'),
      );
      final handler = sourceHandler(gatewayToken: key, clients: [eng]);
      for (final token in [
        wikiToken('wiki/release.md', reader: 'mcp-client:eng'),
        createSourceLinkToken(layer: 'kg', locator: '$id', reader: 'mcp-client:eng', key: key),
      ]) {
        final response = await handler(get(token));
        expect(response.statusCode, 200);
        final html = await response.readAsString();
        expect(html.toLowerCase(), contains('release'));
        expect(html, isNot(contains('ops')));
        expect(html, isNot(contains('class="chip')));
        expect(html, isNot(contains('Unlabelled')));
      }
    });

    test('a signed link whose reader is gone returns the source refusal', () async {
      final handler = sourceHandler(gatewayToken: key);
      final response = await handler(get(wikiToken('wiki/onboarding.md', reader: 'mcp-client:ghost')));
      expect(response.statusCode, 404);
      expect(await response.readAsString(), contains('This source is no longer available.'));
    });

    test('frontmatter shows as a metadata line, never as body text, and sources stay private', () async {
      File('${tempDir.path}/workspace/wiki/deploy-window.md').writeAsStringSync(
        '---\nprovenance: llm-authored\nsources:\n  - "owner:PRIVATE-SOURCE-MARKER"\nconfidence: medium\n'
        'last_updated: "2026-11-04T09:05:37.519274Z"\ncontradicts: []\n---\n'
        '# Qualification Deploy Window\n\nDeploys happen on Thursdays.',
      );

      final res = await sourceHandler(gatewayToken: key)(get(wikiToken('wiki/deploy-window.md')));
      final body = await res.readAsString();
      final markdown = body.substring(
        body.indexOf('data-markdown'),
        body.indexOf('</div>', body.indexOf('data-markdown')),
      );
      final meta = body.substring(body.indexOf('class="source-meta'), body.indexOf('</dl>'));

      expect(res.statusCode, 200);
      for (final key in ['provenance:', 'confidence:', 'last_updated', 'sources:', 'contradicts', '---']) {
        expect(markdown, isNot(contains(key)), reason: key);
      }
      expect(markdown, contains('Deploys happen on Thursdays.'));
      expect(markdown, isNot(contains('# Qualification Deploy Window')), reason: 'the title is not rendered twice');
      expect(body, contains('<h1 class="t-display">Qualification Deploy Window</h1>'));
      expect(meta, allOf(contains('Confidence'), contains('medium'), contains('llm-authored'), contains('2026-11-04')));
      expect(meta, isNot(contains('09:05')));
      expect(body, isNot(contains('PRIVATE-SOURCE-MARKER')));
      expect(body, allOf(contains('Read-only source'), contains('Wiki page')));
    });

    test('a page with no title heading is titled by its humanized slug', () async {
      File('${tempDir.path}/workspace/wiki/rollback-policy.md').writeAsStringSync('Roll back with care.');

      final res = await sourceHandler(gatewayToken: key)(get(wikiToken('wiki/rollback-policy.md')));
      final body = await res.readAsString();

      expect(body, contains('<h1 class="t-display">Rollback policy</h1>'));
      expect(body, isNot(contains('rollback-policy.md')));
      expect(body, isNot(contains('class="source-meta')));
    });

    test('unparseable frontmatter is dropped, not shown', () async {
      File('${tempDir.path}/workspace/wiki/broken.md').writeAsStringSync('---\nkey: [unclosed\n---\n# Broken\n\nBody.');

      final body = await (await sourceHandler(gatewayToken: key)(get(wikiToken('wiki/broken.md')))).readAsString();

      expect(body, isNot(contains('unclosed')));
      expect(body, contains('Body.'));
    });

    test('hostile markdown stays escaped text inside the data-markdown container', () async {
      File('${tempDir.path}/workspace/wiki/evil.md').writeAsStringSync('<script>alert(1)</script>');

      final res = await sourceHandler(gatewayToken: key)(get(wikiToken('wiki/evil.md')));
      final body = await res.readAsString();
      final start = body.indexOf('data-markdown');
      final container = body.substring(start, body.indexOf('</div>', start));

      expect(container, contains('&lt;script&gt;alert(1)&lt;/script&gt;'));
      expect(container, isNot(contains('<script')));
    });

    test('a link opens the cited graph fact and never shows its private source', () async {
      final id = await kg.addFact(
        entity: 'Billing service',
        predicate: 'owned by',
        value: 'Payments team',
        validFrom: '2026-01-01T00:00:00Z',
        validTo: '2026-12-31T00:00:00Z',
        source: 'PRIVATE-SOURCE-MARKER /home/operator/notes.md',
      );
      final token = createSourceLinkToken(layer: 'kg', locator: '$id', reader: 'owner', key: key);

      final res = await sourceHandler(gatewayToken: key)(get(token));
      final body = await res.readAsString();

      final stored = (await kg.factById(id))!;
      expect(res.statusCode, 200);
      expect(body, allOf(contains(stored.entity), contains(stored.predicate), contains(stored.value)));
      expect(body, allOf(contains('Knowledge graph fact'), contains('Valid from'), contains('Valid to')));
      expect(body, allOf(contains('2026-01-01'), contains('2026-12-31'), isNot(contains('T00:00'))));
      expect(body, isNot(contains('PRIVATE-SOURCE-MARKER')));
      expect(body, isNot(contains('/home/operator')));
      expect(body, isNot(contains('<div class="shell"')));
    });

    test('a fact with no end date reads as ongoing and an invalidated one says so', () async {
      final open = await kg.addFact(
        entity: 'Cache',
        predicate: 'ttl',
        value: '5m',
        validFrom: '2026-01-01T00:00:00Z',
        source: 's',
      );
      final closed = await kg.addFact(
        entity: 'Cache',
        predicate: 'ttl',
        value: '1m',
        validFrom: '2026-01-01T00:00:00Z',
        source: 's',
      );
      await kg.invalidate(id: closed, invalidatedAt: '2026-03-01T00:00:00Z', reason: 'PRIVATE-REASON');
      final handler = sourceHandler(gatewayToken: key);

      final openBody = await (await handler(
        get(createSourceLinkToken(layer: 'kg', locator: '$open', reader: 'owner', key: key)),
      )).readAsString();
      final closedBody = await (await handler(
        get(createSourceLinkToken(layer: 'kg', locator: '$closed', reader: 'owner', key: key)),
      )).readAsString();

      expect(openBody, contains('ongoing'));
      expect(openBody, isNot(contains('Invalidated')));
      expect(closedBody, contains('Invalidated'));
      expect(closedBody, allOf(contains('Invalidated'), contains('2026-03-01')));
      expect(closedBody, isNot(contains('PRIVATE-REASON')));
    });

    test('every refusal is the same 404', () async {
      final id = await kg.addFact(
        entity: 'e',
        predicate: 'p',
        value: 'v',
        validFrom: '2026-01-01T00:00:00Z',
        source: 's',
      );
      File('${tempDir.path}/workspace/wiki/gone.md').writeAsStringSync('soon deleted');
      final valid = wikiToken('wiki/onboarding.md');
      final parts = valid.split('.');
      final goneToken = wikiToken('wiki/gone.md');
      File('${tempDir.path}/workspace/wiki/gone.md').deleteSync();
      File('${tempDir.path}/workspace/wiki/relabelled.md')
          .writeAsStringSync('---\ndomains: [sales]\n---\nVisible elsewhere.');
      File('${tempDir.path}/workspace/wiki/unreadable.md').writeAsBytesSync([0xff]);
      final handler = sourceHandler(gatewayToken: key, clients: [eng]);

      final refusals = <String, Request>{
        'altered signature': get('${parts[0]}.${parts[1].substring(1)}'),
        'altered locator': get('${wikiToken('wiki/secret.md').split('.').first}.${parts[1]}'),
        'expired': get(
          wikiToken('wiki/onboarding.md', now: DateTime.now().subtract(sessionTtl + const Duration(days: 1))),
        ),
        'deleted page': get(goneToken),
        'relabelled page': get(wikiToken('wiki/relabelled.md', reader: 'mcp-client:eng')),
        'unreadable page': get(wikiToken('wiki/unreadable.md', reader: 'mcp-client:eng')),
        'removed reader': get(wikiToken('wiki/onboarding.md', reader: 'mcp-client:ghost')),
        'legacy unlabelled': get(legacyWikiToken('wiki/onboarding.md')),
        'removed fact': get(createSourceLinkToken(layer: 'kg', locator: '${id + 100}', reader: 'owner', key: key)),
        'no token': get(null),
        'rotated gateway token': get(wikiToken('wiki/onboarding.md', signedWith: 'b')),
        'session cookie': get(createSessionToken(key)),
        'unknown layer': get(createSourceLinkToken(layer: 'memory', locator: 'entry-1', reader: 'owner', key: key)),
        'locator outside the wiki root': get(wikiToken('wiki/../secret.md')),
      };
      final reference = await handler(get(goneToken));
      final referenceBody = await reference.readAsString();

      expect(reference.statusCode, 404);
      expect(referenceBody, contains('This source is no longer available.'));
      for (final entry in refusals.entries) {
        final res = await handler(entry.value);
        expect(res.statusCode, reference.statusCode, reason: entry.key);
        expect(res.headers['content-type'], reference.headers['content-type'], reason: entry.key);
        expect(await res.readAsString(), referenceBody, reason: entry.key);
        expect(res.headers.keys.map((name) => name.toLowerCase()), isNot(contains('set-cookie')), reason: entry.key);
      }
    });

    test('the authenticated wiki view retains its own missing response', () async {
      final res = await sourceRouter(gatewayToken: key).call(wikiViewGet('wiki/absent.md'));
      expect(res.statusCode, 404);
      expect(await res.readAsString(), contains('Wiki source not found'));
    });

    test('a valid link is unavailable before the read authority is bound', () async {
      final res = await sourceHandler(gatewayToken: key, withAuthority: false)(get(wikiToken('wiki/onboarding.md')));
      expect(res.statusCode, 404);
      expect(await res.readAsString(), contains('This source is no longer available.'));
    });

    group('failed authentication', () {
      late EventBus eventBus;
      late List<FailedAuthEvent> failures;

      setUp(() {
        eventBus = EventBus();
        failures = [];
        final subscription = eventBus.on<FailedAuthEvent>().listen(failures.add);
        addTearDown(() async {
          await subscription.cancel();
          await eventBus.dispose();
        });
      });

      test('a forged token fires one failed-auth event and still answers the one 404', () async {
        final res = await sourceHandler(gatewayToken: key, eventBus: eventBus)(
          get(wikiToken('wiki/onboarding.md', signedWith: 'b')),
        );
        await pumpEventQueue();

        expect(res.statusCode, 404);
        expect(failures, hasLength(1));
        expect(
          (failures.single.source, failures.single.path, failures.single.reason, failures.single.limited),
          ('source_link', '/knowledge/source', 'invalid_source_token', false),
        );
      });

      test('a request with no token is a failed authentication too', () async {
        await sourceHandler(gatewayToken: key, eventBus: eventBus)(get(null));
        await pumpEventQueue();

        expect(failures.single.reason, 'missing_source_token');
      });

      test('a valid link, and a valid link whose page is gone, fire nothing', () async {
        final goneToken = wikiToken('wiki/gone.md');
        final limiter = AuthRateLimiter(maxAttempts: 1);
        final handler = sourceHandler(gatewayToken: key, eventBus: eventBus, rateLimiter: limiter, clients: [eng]);

        final open = await handler(get(wikiToken('wiki/onboarding.md')));
        final gone = await handler(get(goneToken));
        final unadmitted = await handler(get(wikiToken('wiki/onboarding.md', reader: 'mcp-client:eng')));
        final unknown = await handler(get(wikiToken('wiki/onboarding.md', reader: 'mcp-client:ghost')));
        await pumpEventQueue();

        expect((open.statusCode, gone.statusCode, unadmitted.statusCode, unknown.statusCode), (200, 404, 404, 404));
        expect(limiter.shouldLimit('unknown'), isFalse);
        expect(failures, isEmpty, reason: 'a signed link is not a failed credential, whatever it points at');
      });

      test('forged, expired and missing tokens share the limiter while a valid link still opens', () async {
        final limiter = AuthRateLimiter(maxAttempts: 2);
        final handler = sourceHandler(gatewayToken: key, eventBus: eventBus, rateLimiter: limiter);
        final forged = get(wikiToken('wiki/onboarding.md', signedWith: 'b'));
        final expired = get(
          wikiToken('wiki/onboarding.md', now: DateTime.now().subtract(sessionTtl + const Duration(days: 1))),
        );

        final statuses = [
          for (final request in [forged, expired, get(null), forged]) (await handler(request)).statusCode,
        ];
        final open = await handler(get(wikiToken('wiki/onboarding.md')));
        await pumpEventQueue();

        expect(statuses, [404, 404, 429, 429]);
        expect(open.statusCode, 200);
        expect(failures.map((event) => event.limited), [false, false, true, true]);
        expect(failures[1].reason, 'invalid_source_token');
        expect(limiter.shouldLimit('unknown'), isTrue, reason: 'a valid link does not reset the shared window');
      });
    });

    test('the standalone page carries no command palette and no shell or HTMX scripts', () async {
      final handler = sourceHandler(gatewayToken: key);
      final wiki = await (await handler(get(wikiToken('wiki/onboarding.md')))).readAsString();
      final id = await kg.addFact(
        entity: 'e',
        predicate: 'p',
        value: 'v',
        validFrom: '2026-01-01T00:00:00Z',
        source: 's',
      );
      final fact = await (await handler(
        get(createSourceLinkToken(layer: 'kg', locator: '$id', reader: 'owner', key: key)),
      )).readAsString();

      for (final page in [wiki, fact]) {
        expect(page, isNot(contains('global-command-dialog')));
        expect(page, isNot(contains('id="nav-progress"')));
        expect(page, isNot(contains('data-controller')));
        expect(page, isNot(contains('/controllers/index.js')));
        expect(page, isNot(contains('stimulus.min.js')));
        expect(page, isNot(contains('htmx.min.js')));
        expect(page, isNot(contains('sse.js')));
        expect(page, contains('/source_view.js'));
      }
      expect(wiki, allOf(contains('marked.min.js'), contains('purify.min.js')));
    });

    test('only the exact path is auth-exempt, so a sibling path still needs a session', () async {
      final res = await sourceHandler(gatewayToken: key)(
        Request('GET', Uri.parse('http://localhost/knowledge/source/extra?t=${wikiToken('wiki/onboarding.md')}')),
      );

      expect(res.statusCode, 401);
    });

    test('under auth_mode none a link carries no signature and opens, outside the wiki root still 404s', () async {
      final handler = sourceHandler(authMode: 'none');
      final open = await handler(get(wikiToken('wiki/onboarding.md', signedWith: null)));
      final outside = await handler(get(wikiToken('wiki/../secret.md', signedWith: null)));

      expect(wikiToken('wiki/onboarding.md', signedWith: null), isNot(contains('.')));
      expect(open.statusCode, 200);
      expect(await open.readAsString(), contains('Shared `team` knowledge.'));
      expect(outside.statusCode, 404);
      expect(await outside.readAsString(), contains('This source is no longer available.'));
    });

    test('a signed token is no credential under auth_mode none and a missing key refuses every link', () async {
      expect((await sourceHandler(authMode: 'none')(get(wikiToken('wiki/onboarding.md')))).statusCode, 404);
      final keyless = webRoutes(
        sessions,
        messages,
        kvService: kvService,
        config: DartclawConfig(server: ServerConfig(dataDir: tempDir.path)),
      ).call;
      expect((await keyless(get(wikiToken('wiki/onboarding.md', signedWith: null)))).statusCode, 404);
    });
  });
}

final class _PausedFactLookup(final TemporalKnowledgeGraphService graph) implements TemporalKnowledgeGraphService {
  final entered = Completer<void>();
  final released = Completer<void>();

  @override
  Future<KnowledgeFact?> factById(int id, {DomainLabels? anyLabelOf}) async {
    final fact = await graph.factById(id, anyLabelOf: anyLabelOf);
    entered.complete();
    await released.future;
    return fact;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
