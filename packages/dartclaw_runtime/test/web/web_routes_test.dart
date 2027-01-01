import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide GoogleJwtVerifier, TurnManager, TurnRunner;
import 'package:dartclaw_signal/dartclaw_signal.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/web/dashboard_page.dart' show DashboardPage, PageRouteDeclaration;
import 'package:dartclaw_runtime/src/web/page_registry.dart';
import 'package:dartclaw_runtime/src/turn_wait_status.dart';
import 'package:dartclaw_runtime/src/web/pages/health_page.dart';
import 'package:dartclaw_whatsapp/dartclaw_whatsapp.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show InMemoryTemporalKnowledgeGraphService, openPreparedTaskBackend;
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:test/test.dart';

import '../signal_test_support.dart';
import '../test_utils.dart';
import '../whatsapp_test_support.dart';
import '../helpers/search_index_test_support.dart';

String _sessionCostPayload({
  required int inputTokens,
  required int outputTokens,
  required int totalTokens,
  required double estimatedCostUsd,
  required int turnCount,
  int? costReportedTurnCount,
  String? provider,
  int? cachedInputTokens,
  int? effectiveTokens,
}) {
  final payload = <String, dynamic>{
    'input_tokens': inputTokens,
    'output_tokens': outputTokens,
    'total_tokens': totalTokens,
    'estimated_cost_usd': estimatedCostUsd,
    'cost_reported_turn_count': costReportedTurnCount ?? turnCount,
    'turn_count': turnCount,
  };
  if (provider != null) {
    payload['provider'] = provider;
  }
  if (cachedInputTokens != null) {
    payload['cache_read_tokens'] = cachedInputTokens;
  }
  if (effectiveTokens != null) {
    payload['effective_tokens'] = effectiveTokens;
  }
  return jsonEncode(payload);
}

void main() {
  setUpAll(() async => initTemplates(await resolveTemplatesDir()));
  tearDownAll(() => resetTemplates());

  late Directory tempDir;
  late KvService kvService;
  late SessionService sessions;
  late MessageService messages;
  late Handler handler;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_web_test_');
    kvService = KvService(filePath: '${tempDir.path}/kv.json');
    sessions = SessionService(baseDir: tempDir.path);
    messages = MessageService(baseDir: tempDir.path);
    handler = webRoutes(sessions, messages, kvService: kvService).call;
  });

  tearDown(() async {
    await kvService.dispose();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  // -------------------------------------------------------------------------
  group('GET /', () {
    test('redirects to existing session when sessions exist', () async {
      final session = await sessions.createSession();
      final res = await handler(Request('GET', Uri.parse('http://localhost/')));
      expect(res.statusCode, equals(302));
      expect(res.headers['location'], contains('/sessions/${session.id}'));
    });

    test('returns 200 with empty state when no sessions exist', () async {
      final res = await handler(Request('GET', Uri.parse('http://localhost/')));
      expect(res.statusCode, equals(200));
    });

    test('GET / with no sessions contains "No chats yet" text', () async {
      final res = await handler(Request('GET', Uri.parse('http://localhost/')));
      final body = await res.readAsString();
      expect(body, contains('No chats yet'));
    });
  });

  group('GET /health-dashboard', () {
    test('registers core Health UI and renders degraded fallback without runtime services', () async {
      final res = await handler(Request('GET', Uri.parse('http://localhost/health-dashboard')));
      final body = await res.readAsString();

      expect(res.statusCode, equals(200));
      expect(body, contains('href="/health-dashboard"'));
      expect(body, contains('aria-current="page"'));
      expect(body, contains('Running degraded'));
      expect(body, contains('>Degraded<'));
      expect(body, contains('>unknown<'));
    });
  });

  group('GET /knowledge/wiki/<source>', () {
    /// Builds the wiki handler. A null [dataDirPath] reproduces the
    /// unconfigured-workspace rejection.
    Future<Handler> wikiHandler({String? dataDirPath}) async {
      final taskBackend = await openPreparedTaskBackend();
      addTearDown(() async {
        await taskBackend.close();
      });
      return webRoutes(
        sessions,
        messages,
        kvService: kvService,
        memoryIndex: await prepareMemoryIndex(),
        kgService: InMemoryTemporalKnowledgeGraphService(),
        config: dataDirPath == null ? null : DartclawConfig(server: ServerConfig(dataDir: dataDirPath)),
        dataDir: dataDirPath,
      ).call;
    }

    Request wikiGet(String locator) => Request('GET', Uri.parse('http://localhost/knowledge/wiki/$locator'));

    /// Asserts the one opaque rejection: 404, HTML, fixed body, and nothing
    /// about what was asked for or where it resolved to.
    Future<String> expectOpaque404(Response res, {String? probed}) async {
      expect(res.statusCode, 404);
      expect(res.headers['content-type'], contains('text/html'));
      final body = await res.readAsString();
      expect(body, contains('Wiki source not found'));
      expect(body, isNot(contains(tempDir.path)));
      if (probed != null) expect(body, isNot(contains(probed)));
      return body;
    }

    // The served URL carries the segment twice: the route guard requires the
    // `wiki/` locator prefix and knowledge_hub_service emits hrefs that already
    // start with it. A single-segment path hits the reject branch instead.
    test('renders the document inside the app shell instead of raw text/plain', () async {
      File('${tempDir.path}/workspace/wiki/onboarding.md')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('# Wiki\n\nMerge `source` material.');

      final res = await (await wikiHandler(dataDirPath: tempDir.path))(wikiGet('wiki/onboarding.md'));
      final body = await res.readAsString();

      expect(res.statusCode, 200);
      expect(res.headers['content-type'], contains('text/html'));
      expect(res.headers['content-type'], isNot(contains('text/plain')));
      expect(body, contains('<div class="shell"'));
      expect(body, contains('class="sidebar"'));
      expect(body, contains('id="topbar"'));
      // A way back to the hub, and the page's own title (its H1) in the topbar.
      expect(body, contains('href="/knowledge"'));
      expect(body, contains('>Wiki<'));
      expect(body, isNot(contains('onboarding.md')));
      // Source reaches the page as escaped text for the shared markdown
      // pipeline, never as pre-rendered markup.
      expect(body, contains('data-markdown'));
      expect(body, isNot(contains('# Wiki')), reason: 'the title heading is not repeated in the body');
      expect(body, contains('Merge `source` material.'));
    });

    test('shows frontmatter as the metadata line, not as body text', () async {
      File('${tempDir.path}/workspace/wiki/onboarding.md')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          '---\nprovenance: llm-authored\nsources:\n  - "owner:seed"\nconfidence: medium\n'
          'last_updated: "2026-11-04T09:05:37Z"\n---\n# Wiki\n\nMerge material.',
        );

      final body = await (await (await wikiHandler(dataDirPath: tempDir.path))(wikiGet('wiki/onboarding.md')))
          .readAsString();
      final start = body.indexOf('data-markdown');
      final markdown = body.substring(start, body.indexOf('</div>', start));
      final meta = body.substring(body.indexOf('class="source-meta'), body.indexOf('</dl>'));

      expect(markdown, contains('Merge material.'));
      for (final key in ['provenance', 'confidence', 'sources', 'last_updated', '---']) {
        expect(markdown, isNot(contains(key)), reason: key);
      }
      expect(meta, allOf(contains('medium'), contains('llm-authored'), contains('2026-11-04')));
      expect(body, isNot(contains('owner:seed')));
    });

    // Wiki content is workspace-writable (agents author it), so the document
    // body is untrusted. It must reach the browser as escaped text inside the
    // data-markdown container and be rendered client-side by marked+DOMPurify —
    // never as server-emitted markup. Switching the slot to tl:utext would keep
    // every other wiki test green, so this pins it directly.
    test('escapes hostile markdown instead of emitting it as markup', () async {
      File('${tempDir.path}/workspace/wiki/evil.md')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('# Title\n\n<script>alert(1)</script>\n\n<img src=x onerror="alert(2)">\n');

      final res = await (await wikiHandler(dataDirPath: tempDir.path))(wikiGet('wiki/evil.md'));
      final body = await res.readAsString();

      expect(res.statusCode, 200);
      expect(body, contains('data-markdown'));

      // Scope the negatives to the document container — the surrounding layout
      // legitimately contains its own <script> tags.
      final start = body.indexOf('data-markdown');
      final container = body.substring(start, body.indexOf('</div>', start));

      // Angle brackets are escaped, so neither payload can form a tag. Quotes
      // are left as-is, which is correct inside a text node: the payload is
      // inert because `<` never opens an element.
      expect(container, contains('&lt;script&gt;alert(1)&lt;/script&gt;'));
      expect(container, contains('&lt;img src=x onerror='));
      expect(container, isNot(contains('<script')));
      expect(container, isNot(contains('<img')));
    });

    test('rejects a missing workspace', () async {
      await expectOpaque404(await (await wikiHandler())(wikiGet('wiki/onboarding.md')));
    });

    test('rejects a locator missing the wiki/ prefix', () async {
      File('${tempDir.path}/workspace/wiki/onboarding.md')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('reachable only through the prefixed locator');

      await expectOpaque404(
        await (await wikiHandler(dataDirPath: tempDir.path))(wikiGet('onboarding.md')),
        probed: 'onboarding.md',
      );
    });

    test('rejects a valid prefix with a non-md locator', () async {
      File('${tempDir.path}/workspace/wiki/notes.txt')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('not markdown');

      await expectOpaque404(
        await (await wikiHandler(dataDirPath: tempDir.path))(wikiGet('wiki/notes.txt')),
        probed: 'notes.txt',
      );
    });

    test('rejects a missing file', () async {
      Directory('${tempDir.path}/workspace/wiki').createSync(recursive: true);

      await expectOpaque404(
        await (await wikiHandler(dataDirPath: tempDir.path))(wikiGet('wiki/absent.md')),
        probed: 'absent.md',
      );
    });

    test('rejects path traversal outside the workspace', () async {
      File('${tempDir.path}/secret.md').writeAsStringSync('outside wiki');

      await expectOpaque404(
        await (await wikiHandler(dataDirPath: tempDir.path))(wikiGet('wiki/%2E%2E/secret.md')),
        probed: 'secret.md',
      );
    });

    test('rejects wiki symlinks that resolve outside the wiki root', () async {
      File('${tempDir.path}/secret.md').writeAsStringSync('outside wiki');
      Link('${tempDir.path}/workspace/wiki/linked.md')
        ..parent.createSync(recursive: true)
        ..createSync('../../secret.md');

      await expectOpaque404(
        await (await wikiHandler(dataDirPath: tempDir.path))(wikiGet('wiki/linked.md')),
        probed: 'linked.md',
      );
    });

    test('rejects a FileSystemException on read', () async {
      final locked = File('${tempDir.path}/workspace/wiki/locked.md')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('unreadable');
      Process.runSync('chmod', ['000', locked.path]);
      addTearDown(() => Process.runSync('chmod', ['644', locked.path]));

      await expectOpaque404(
        await (await wikiHandler(dataDirPath: tempDir.path))(wikiGet('wiki/locked.md')),
        probed: 'locked.md',
      );
    }, testOn: 'mac-os || linux');

    test('all rejection paths return byte-identical responses', () async {
      File('${tempDir.path}/secret.md').writeAsStringSync('outside wiki');
      Directory('${tempDir.path}/workspace/wiki').createSync(recursive: true);
      File('${tempDir.path}/workspace/wiki/notes.txt').writeAsStringSync('not markdown');
      Link('${tempDir.path}/workspace/wiki/linked.md').createSync('../../secret.md');

      final configured = await wikiHandler(dataDirPath: tempDir.path);
      final unconfigured = await wikiHandler();

      final responses = <String, Response>{
        'missing workspace': await unconfigured(wikiGet('wiki/onboarding.md')),
        'malformed prefix': await configured(wikiGet('onboarding.md')),
        'non-md locator': await configured(wikiGet('wiki/notes.txt')),
        'missing file': await configured(wikiGet('wiki/absent.md')),
        'traversal': await configured(wikiGet('wiki/%2E%2E/secret.md')),
        'symlink escape': await configured(wikiGet('wiki/linked.md')),
      };

      final bodies = <String, String>{};
      for (final entry in responses.entries) {
        expect(entry.value.statusCode, 404, reason: entry.key);
        expect(entry.value.headers['content-type'], responses.values.first.headers['content-type'], reason: entry.key);
        bodies[entry.key] = await entry.value.readAsString();
      }
      final reference = bodies.values.first;
      for (final entry in bodies.entries) {
        expect(entry.value, reference, reason: '${entry.key} is distinguishable from the other rejections');
      }
    });
  });

  group('GET /settings/channels/<type>', () {
    // An uninjected channel used to fall back to an ad-hoc `Not configured` /
    // `warn` pair that matched no badge rule. It now resolves through the
    // shared disabled presentation like every other status.
    test('a null channel renders the disabled presentation exactly', () async {
      for (final entry in const {
        'whatsapp': 'channels.whatsapp.enabled: true',
        'signal': 'channels.signal.enabled: true',
        'google_chat': 'channels.google_chat.enabled: true',
      }.entries) {
        final type = entry.key;
        final res = await handler(Request('GET', Uri.parse('http://localhost/settings/channels/$type')));
        final body = await res.readAsString();

        expect(res.statusCode, 200, reason: type);
        expect(body, contains('class="status-badge status-badge-muted"'), reason: type);
        expect(body, contains('class="status-dot status-dot--muted"'), reason: type);
        expect(body, contains('>Disabled<'), reason: type);
        // Neither the retired fallbacks nor a state it is not in.
        expect(body, isNot(contains('Not configured')), reason: type);
        expect(body, isNot(contains('status-badge-warn"')), reason: type);
        expect(body, isNot(contains('Policy changes apply when it starts.')), reason: type);
        expect(body, isNot(contains('DM allowlist changes')), reason: type);
        expect(body, contains(entry.value), reason: type);
        expect(body, contains('href="/settings#channels"'), reason: type);
        if (type == 'google_chat') {
          expect(body, contains('service account, audience, and webhook'), reason: type);
          expect(body, isNot(contains('Pairing / Registration')), reason: type);
        } else {
          expect(body, contains('href="/$type/pairing"'), reason: type);
          expect(body, contains('Pairing / Registration'), reason: type);
        }
      }
    });

    test('google chat emits no pairing anchor', () async {
      final res = await handler(Request('GET', Uri.parse('http://localhost/settings/channels/google_chat')));

      expect(await res.readAsString(), isNot(contains('Pairing / Registration')));
    });

    test('each channel page exposes exactly one h1, from the topbar', () async {
      for (final type in ['whatsapp', 'signal', 'google_chat']) {
        final body = await (await handler(Request('GET', Uri.parse('http://localhost/settings/channels/$type'))))
            .readAsString();

        expect(RegExp('<h1').allMatches(body), hasLength(1), reason: type);
        expect(body, contains('class="session-title-static t-page-title"'), reason: type);
        // The hero title kept its prominence, at a lower heading rank.
        expect(body, contains('class="t-display"'), reason: type);
      }
    });
  });

  group('GET /health-dashboard/audit', () {
    late Directory dataDir;

    /// Builds the audit handler over [entryCount] seeded guard events, with the
    /// health page registered so the non-fragment branch can render inline.
    Handler auditHandler({int entryCount = 30}) {
      dataDir = Directory('${tempDir.path}/data')..createSync(recursive: true);
      final lines = [
        for (var i = 0; i < entryCount; i++)
          jsonEncode({
            'timestamp': DateTime.utc(2026, 1, 1).add(Duration(minutes: i)).toIso8601String(),
            'guard': i.isEven ? 'file' : 'command',
            'hook': 'preToolUse',
            'verdict': 'block',
            'reason': 'entry-$i',
          }),
      ];
      File('${dataDir.path}/audit.ndjson').writeAsStringSync('${lines.join('\n')}\n');

      final registry = PageRegistry();
      registry.register(HealthDashboardPage(auditReader: AuditLogReader(dataDir: dataDir.path)));
      return webRoutes(sessions, messages, kvService: kvService, dataDir: dataDir.path, pageRegistry: registry).call;
    }

    Request auditGet(String query, {Map<String, String> headers = const {}}) =>
        Request('GET', Uri.parse('http://localhost/health-dashboard/audit$query'), headers: headers);

    // The plan rules this route S10's and the response an inline full page: a
    // redirect to /health-dashboard would drop page, verdict and guard.
    test('direct navigation renders the full page inline with page and filters kept', () async {
      // 60 seeded events, 30 of them guard=file, pageSize 25 -> the filtered
      // set spans two pages, so page 2 is a real page of rows.
      final res = await auditHandler(entryCount: 60)(auditGet('?page=2&verdict=block&guard=file'));
      final body = await res.readAsString();

      expect(res.statusCode, 200);
      expect(res.headers['location'], isNull);
      expect(body, contains('<div class="shell"'));
      expect(body, contains('Guard Activity'));
      // Newest first: entry-58 heads page 1, entry-8..entry-0 are page 2.
      expect(body, contains('Page 2 of 2'));
      expect(body, contains('entry-8'));
      expect(body, contains('entry-0'));
      expect(body, isNot(contains('entry-58')));
      expect(body, contains('Showing 26–30 of 30 events'));
      // Page and both filters survive the hand-off into the poll URL, which is
      // what a redirect to /health-dashboard would have dropped.
      expect(body, contains('hx-get="/health-dashboard/audit?guard=file&amp;verdict=block&amp;page=2" hx-trigger'));
    });

    test('direct navigation shows the second page of rows when the filter spans two pages', () async {
      final res = await auditHandler(entryCount: 30)(auditGet('?page=2'));
      final body = await res.readAsString();

      expect(res.statusCode, 200);
      expect(body, contains('<div class="shell"'));
      // Newest first: entry-29 heads page 1, entry-4 heads page 2.
      expect(body, contains('entry-4'));
      expect(body, isNot(contains('entry-29')));
    });

    test('HTMX request still returns the bare audit fragment', () async {
      final res = await auditHandler()(auditGet('?page=2&verdict=block&guard=file', headers: {'HX-Request': 'true'}));
      final body = await res.readAsString();

      expect(res.statusCode, 200);
      expect(body, isNot(contains('<div class="shell"')));
      expect(body, isNot(contains('<html')));
      expect(res.headers['vary'], contains('HX-Request'));
    });

    test('an HTMX history restore gets the full page, not the fragment', () async {
      final res = await auditHandler()(
        auditGet('?page=2', headers: {'HX-Request': 'true', 'HX-History-Restore-Request': 'true'}),
      );

      expect(res.statusCode, 200);
      expect(await res.readAsString(), contains('<div class="shell"'));
    });
  });

  // -------------------------------------------------------------------------
  group('GET /sessions/<id>', () {
    test('returns 200 with HTML content-type', () async {
      final session = await sessions.createSession();
      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}')));
      expect(res.statusCode, equals(200));
      expect(res.headers['content-type'], contains('text/html'));
    });

    test('returns 404 for unknown session id', () async {
      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/nonexistent')));
      expect(res.statusCode, equals(404));
    });

    test('response body contains session structure', () async {
      final session = await sessions.createSession();
      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}')));
      final body = await res.readAsString();
      expect(body, anyOf(contains('class="shell"'), contains('class="sidebar"'), contains('class="chat-area"')));
    });

    test('main workspace renders the fixed Agent identity instead of its persisted title', () async {
      final session = await sessions.createSession(type: SessionType.main, channelKey: 'main');
      await sessions.updateTitle(session.id, 'Renamed Session E2E');

      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}')));
      final body = await res.readAsString();

      expect(body, contains('<title>Agent - DartClaw</title>'));
      expect(body, contains('<h1 class="session-title-static t-page-title">Agent</h1>'));
      expect(body, isNot(contains('id="session-title"')));

      final infoRes = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}/info')));
      final infoBody = await infoRes.readAsString();
      expect(infoBody, contains('<h2 class="t-page-title">Agent</h2>'));
      expect(infoBody, isNot(contains('Renamed Session E2E')));

      final fragmentRes = await handler(
        Request('GET', Uri.parse('http://localhost/sessions/${session.id}'), headers: {'HX-Request': 'true'}),
      );
      final fragmentBody = await fragmentRes.readAsString();
      expect(fragmentBody, contains('<title>Agent - DartClaw</title>'));
      expect(fragmentBody, isNot(contains('<!DOCTYPE html>')));
    });

    test('main workspace opts out of automatic chat-title mutation', () async {
      final session = await sessions.createSession(type: SessionType.main, channelKey: 'main');

      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}')));
      final body = await res.readAsString();

      expect(body, contains('data-session-id="${session.id}"'));
      expect(body, contains('data-has-title="true"'));
    });

    test('response body escapes XSS in session title', () async {
      final session = await sessions.createSession();
      await sessions.updateTitle(session.id, '<script>alert(1)</script>');
      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}')));
      final body = await res.readAsString();
      // Title in <title> tag and sidebar tl:text are fully entity-escaped.
      expect(body, contains('&lt;script&gt;'));
      // Ensure <script>alert does NOT appear in text content (outside attributes).
      // In properly-quoted attribute values (e.g. input value="..."), <> are
      // safe per HTML5 spec and do not execute.
      expect(body, isNot(RegExp(r'>[^<]*<script>alert')));
    });

    test('response body contains messages section', () async {
      final session = await sessions.createSession();
      await messages.insertMessage(sessionId: session.id, role: 'user', content: 'Hello');
      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}')));
      final body = await res.readAsString();
      expect(body, anyOf(contains('msg-user'), contains('msg-assistant')));
    });

    test('blank chats emit autofocus while established chats do not', () async {
      final blank = await sessions.createSession();
      final blankResponse = await handler(Request('GET', Uri.parse('http://localhost/sessions/${blank.id}')));
      final blankBody = await blankResponse.readAsString();
      final blankTextarea = RegExp(r'<textarea id="message-input"[^>]*>').firstMatch(blankBody)!.group(0)!;
      expect(blankTextarea, contains('autofocus'));

      await messages.insertMessage(sessionId: blank.id, role: 'user', content: 'Existing thread');
      final establishedResponse = await handler(Request('GET', Uri.parse('http://localhost/sessions/${blank.id}')));
      final establishedBody = await establishedResponse.readAsString();
      final establishedTextarea = RegExp(r'<textarea id="message-input"[^>]*>').firstMatch(establishedBody)!.group(0)!;
      expect(establishedTextarea, isNot(contains('autofocus')));
    });

    test('response contains data-session-id attribute', () async {
      final session = await sessions.createSession();
      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}')));
      final body = await res.readAsString();
      expect(body, contains('data-session-id'));
    });

    test('crash banner uses icon system dismiss button', () async {
      handler = webRoutes(sessions, messages, kvService: kvService, workerStateGetter: () => WorkerState.crashed).call;
      final session = await sessions.createSession();

      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}')));
      final body = await res.readAsString();

      expect(body, contains('Agent interrupted'));
      expect(body, contains('class="dismiss" aria-label="Dismiss" data-icon="x"'));
      expect(body, isNot(contains('&#10005;')));
    });

    test('recovery banner uses icon system dismiss button', () async {
      final session = await sessions.createSession();
      handler = webRoutes(sessions, messages, kvService: kvService, turns: _RecoveryNoticeTurns({session.id})).call;

      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}')));
      final body = await res.readAsString();

      expect(body, contains('recovered from an interrupted turn'));
      expect(body, contains('class="dismiss" aria-label="Dismiss" data-icon="x"'));
      expect(body, isNot(contains('&#10005;')));
    });

    test('main chat surface renders active turn status and cancel affordance', () async {
      final session = await sessions.createSession();
      handler = webRoutes(
        sessions,
        messages,
        kvService: kvService,
        turns: _StatusTurns(
          TurnStatusSnapshot(
            sessionId: session.id,
            turnId: 'turn-456',
            provider: 'codex',
            state: TurnWaitState.waiting,
            waitReason: TurnWaitReason.sessionLock,
            waitingSince: DateTime.parse('2026-03-10T10:00:00Z'),
            globalTimeoutAt: DateTime.parse('2026-03-10T10:02:00Z'),
            canCancel: true,
          ),
        ),
      ).call;

      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}')));
      final body = await res.readAsString();

      expect(res.statusCode, equals(200));
      expect(body, contains('data-controller="dc-chat dc-tasks"'));
      expect(body, contains('data-turn-status-session-id="${session.id}"'));
      expect(body, contains('data-turn-status-turn-id="turn-456"'));
      expect(body, contains('data-turn-cancel'));
      expect(body, contains('session lock'));
    });

    test('main chat surface keeps cached terminal status inert for live updates', () async {
      final session = await sessions.createSession();
      handler = webRoutes(
        sessions,
        messages,
        kvService: kvService,
        turns: _StatusTurns(
          TurnStatusSnapshot(
            sessionId: session.id,
            turnId: 'turn-completed',
            provider: 'codex',
            state: TurnWaitState.completed,
            canCancel: false,
          ),
        ),
      ).call;

      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}')));
      final body = await res.readAsString();

      expect(res.statusCode, equals(200));
      expect(body, contains('class="turn-status-panel" hidden=""'));
      expect(body, contains('data-turn-status-session-id="${session.id}"'));
      expect(body, contains('data-turn-cancel'));
      expect(body, contains('disabled="disabled"'));
    });

    test('initial session page renders tail-window pagination state', () async {
      final session = await sessions.createSession();
      for (var i = 1; i <= 250; i++) {
        await messages.insertMessage(
          sessionId: session.id,
          role: 'user',
          content: 'Message ${i.toString().padLeft(3, '0')}',
        );
      }

      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}')));
      final body = await res.readAsString();

      expect(body, contains('Load earlier messages'));
      expect(body, contains('data-earliest-cursor="51"'));
      expect(body, contains('<p>Message 250</p>'));
    });
  });

  // -------------------------------------------------------------------------
  group('GET /sessions/<id>/messages-html', () {
    test('returns 200 with HTML content-type', () async {
      final session = await sessions.createSession();
      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}/messages-html')));
      expect(res.statusCode, equals(200));
      expect(res.headers['content-type'], contains('text/html'));
    });

    test('returns 404 for unknown session id', () async {
      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/nonexistent/messages-html')));
      expect(res.statusCode, equals(404));
    });

    test('returns prompt-hero greeting for no messages', () async {
      final session = await sessions.createSession();
      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}/messages-html')));
      final body = await res.readAsString();
      expect(body, contains('prompt-hero'));
      expect(body, contains('Ready when you are'));
      // The suggestion chips belong to the empty state, so they arrive and
      // leave with it rather than standing in the composer toolbar.
      expect(body, contains('id="chat-empty-state"'));
      expect(body, contains('class="suggest-row"'));
    });

    test('returns message list when messages exist', () async {
      final session = await sessions.createSession();
      await messages.insertMessage(sessionId: session.id, role: 'user', content: 'Hello');
      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}/messages-html')));
      final body = await res.readAsString();
      expect(body, contains('msg-user'));
    });

    test('assistant message has data-markdown attribute', () async {
      final session = await sessions.createSession();
      await messages.insertMessage(sessionId: session.id, role: 'assistant', content: 'Hi there');
      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}/messages-html')));
      final body = await res.readAsString();
      expect(body, contains('data-markdown'));
    });

    test('default load returns only the last 200 messages', () async {
      final session = await sessions.createSession();
      for (var i = 1; i <= 250; i++) {
        await messages.insertMessage(
          sessionId: session.id,
          role: 'user',
          content: 'Message ${i.toString().padLeft(3, '0')}',
        );
      }

      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}/messages-html')));
      final body = await res.readAsString();

      expect(body, isNot(contains('<p>Message 001</p>')));
      expect(body, contains('<p>Message 051</p>'));
      expect(body, contains('<p>Message 250</p>'));
    });

    test('before query returns earlier messages without duplicates', () async {
      final session = await sessions.createSession();
      for (var i = 1; i <= 60; i++) {
        await messages.insertMessage(
          sessionId: session.id,
          role: 'user',
          content: 'Message ${i.toString().padLeft(3, '0')}',
        );
      }

      final res = await handler(
        Request('GET', Uri.parse('http://localhost/sessions/${session.id}/messages-html?before=51')),
      );
      final body = await res.readAsString();

      expect(body, contains('<p>Message 001</p>'));
      expect(body, contains('<p>Message 050</p>'));
      expect(body, isNot(contains('<p>Message 051</p>')));
      expect(res.headers['x-dartclaw-earliest-cursor'], '1');
      expect(res.headers['x-dartclaw-has-earlier-messages'], 'false');
    });

    test('paged history places a move marker in only its message window', () async {
      final session = await sessions.createSession();
      DateTime? movedAt;
      for (var i = 1; i <= 260; i++) {
        final message = await messages.insertMessage(sessionId: session.id, role: 'user', content: 'Message $i');
        if (i == 30) movedAt = message.createdAt;
      }
      await sessions.updateConversationState(
        session.id,
        ConversationState(
          records: [
            ConversationDisplayRecord(
              id: 'move-1',
              attemptId: '',
              turnId: '',
              kind: ConversationRecordKind.contextChange,
              state: ConversationRecordState.succeeded,
              label: 'Moved to project',
              createdAt: movedAt!,
              updatedAt: movedAt,
            ),
          ],
        ),
      );

      Future<String> load([String suffix = '']) async {
        final res = await handler(
          Request('GET', Uri.parse('http://localhost/sessions/${session.id}/messages-html$suffix')),
        );
        expect(res.statusCode, 200);
        return res.readAsString();
      }

      expect(await load(), isNot(contains('id="record-move-1"')));
      final middle = await load('?before=61');
      expect(middle, contains('id="record-move-1"'));
      expect(middle.indexOf('Message 29'), lessThan(middle.indexOf('record-move-1')));
      expect(middle.indexOf('record-move-1'), lessThan(middle.indexOf('Message 31')));
      expect(await load('?before=11'), isNot(contains('id="record-move-1"')));
    });
  });

  group('GET /sessions/<id>/info', () {
    test('renders stored per-session token totals when usage exists', () async {
      final session = await sessions.createSession();
      await messages.insertMessage(sessionId: session.id, role: 'user', content: 'hello');
      await messages.insertMessage(sessionId: session.id, role: 'assistant', content: 'world');
      await kvService.set(
        'session_cost:${session.id}',
        '{"input_tokens":3,"output_tokens":7,"total_tokens":10,"estimated_cost_usd":0.1,"turn_count":1}',
      );

      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}/info')));
      final body = await res.readAsString();

      expect(res.statusCode, equals(200));
      expect(body, contains('>3<'));
      expect(body, contains('>7<'));
      expect(body, contains('>10<'));
      expect(body, contains('cost unavailable'));
    });

    test('renders Claude cost totals and cached token data from session usage records', () async {
      final session = await sessions.createSession();
      await messages.insertMessage(sessionId: session.id, role: 'user', content: 'hello');
      await messages.insertMessage(sessionId: session.id, role: 'assistant', content: 'world');
      await kvService.set(
        'session_cost:${session.id}',
        _sessionCostPayload(
          inputTokens: 14,
          outputTokens: 6,
          totalTokens: 20,
          estimatedCostUsd: 0.42,
          turnCount: 1,
          provider: 'claude',
          cachedInputTokens: 12,
        ),
      );

      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}/info')));
      final body = await res.readAsString();

      expect(res.statusCode, equals(200));
      expect(body, contains(r'$0.42'));
      expect(body, contains('Cached Input'));
      expect(body, contains('12'));
      expect(body, isNot(contains('cost unavailable')));
    });

    test('renders Codex cost fallback with cached token data and explanatory tooltip', () async {
      final session = await sessions.createSession();
      await messages.insertMessage(sessionId: session.id, role: 'user', content: 'hello');
      await messages.insertMessage(sessionId: session.id, role: 'assistant', content: 'world');
      await kvService.set(
        'session_cost:${session.id}',
        _sessionCostPayload(
          inputTokens: 24,
          outputTokens: 9,
          totalTokens: 33,
          estimatedCostUsd: 0.0,
          turnCount: 2,
          costReportedTurnCount: 0,
          provider: 'codex',
          cachedInputTokens: 17,
          effectiveTokens: 34,
        ),
      );

      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}/info')));
      final body = await res.readAsString();

      expect(res.statusCode, equals(200));
      expect(body, contains('cost unavailable'));
      expect(body, contains('Input (fresh)'));
      expect(body, contains('Fresh input tokens only. Cached input is tracked separately below.'));
      expect(
        body,
        contains('No USD cost was recorded for this session. Token counts are tracked for governance budgets.'),
      );
      expect(body, contains('Cached Input'));
      expect(body, contains('Effective Tokens'));
      expect(body, contains('34'));
      expect(body, contains('17'));
    });

    test('shows a reported zero cost as zero', () async {
      final session = await sessions.createSession();
      await messages.insertMessage(sessionId: session.id, role: 'user', content: 'hello');
      await kvService.set(
        'session_cost:${session.id}',
        _sessionCostPayload(inputTokens: 1, outputTokens: 1, totalTokens: 2, estimatedCostUsd: 0, turnCount: 1),
      );

      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}/info')));
      expect(await res.readAsString(), allOf(contains(r'$0.00'), isNot(contains('cost unavailable'))));
    });

    test('shows the cost recorded so far as partial when some turns reported none', () async {
      final session = await sessions.createSession();
      await messages.insertMessage(sessionId: session.id, role: 'user', content: 'hello');
      await kvService.set(
        'session_cost:${session.id}',
        jsonEncode({
          'provider': 'claude',
          'input_tokens': 14,
          'output_tokens': 6,
          'estimated_cost_usd': 0.42,
          'cost_reported_turn_count': 2,
          'turn_count': 3,
        }),
      );

      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}/info')));
      final body = await res.readAsString();

      expect(body, contains(r'$0.42 partial'));
      expect(body, contains('2 of 3 turns reported a cost.'));
      expect(body, isNot(contains('cost unavailable')));
      expect(body, contains('Recent Messages'));
    });

    test('defaults legacy session usage records without provider data to Claude-style cost display', () async {
      final session = await sessions.createSession();
      await messages.insertMessage(sessionId: session.id, role: 'user', content: 'hello');
      await messages.insertMessage(sessionId: session.id, role: 'assistant', content: 'world');
      await kvService.set(
        'session_cost:${session.id}',
        _sessionCostPayload(inputTokens: 4, outputTokens: 6, totalTokens: 10, estimatedCostUsd: 0.10, turnCount: 1),
      );

      final res = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}/info')));
      final body = await res.readAsString();

      expect(res.statusCode, equals(200));
      expect(body, contains(r'$0.10'));
      expect(body, isNot(contains('cost unavailable')));
      expect(body, isNot(contains('Cached Input')));
    });

    test('uses the configured default provider for legacy session usage records', () async {
      final handlerWithCodexDefault = webRoutes(
        sessions,
        messages,
        kvService: kvService,
        config: const DartclawConfig(agent: AgentConfig(provider: 'codex')),
      ).call;
      final session = await sessions.createSession();
      await messages.insertMessage(sessionId: session.id, role: 'user', content: 'hello');
      await messages.insertMessage(sessionId: session.id, role: 'assistant', content: 'world');
      await kvService.set(
        'session_cost:${session.id}',
        _sessionCostPayload(inputTokens: 4, outputTokens: 6, totalTokens: 10, estimatedCostUsd: 0.10, turnCount: 1),
      );

      final res = await handlerWithCodexDefault(
        Request('GET', Uri.parse('http://localhost/sessions/${session.id}/info')),
      );
      final body = await res.readAsString();

      expect(res.statusCode, equals(200));
      expect(body, contains('Input (fresh)'));
    });
  });

  group('GET /settings/channels/<type>', () {
    test('renders WhatsApp detail page when pairing is still needed', () async {
      final handler = webRoutes(
        sessions,
        messages,
        whatsAppChannel: WhatsAppChannel(
          gowa: FakeGowaManager(running: true),
          config: const WhatsAppConfig(enabled: true),
          dmAccess: DmAccessController(mode: DmAccessMode.open),
          mentionGating: MentionGating(requireMention: false, mentionPatterns: [], ownJid: ''),
        ),
      ).call;

      final res = await handler(Request('GET', Uri.parse('http://localhost/settings/channels/whatsapp')));
      final body = await res.readAsString();

      expect(res.statusCode, equals(200));
      expect(body, contains('Pairing needed'));
      expect(body, contains('Pairing / Registration'));
      expect(body, isNot(contains('Disconnect')));
    });

    test('renders WhatsApp detail page when connected', () async {
      final handler = webRoutes(
        sessions,
        messages,
        whatsAppChannel: WhatsAppChannel(
          gowa: FakeGowaManager(
            running: true,
            status: (isConnected: true, isLoggedIn: true, deviceId: '15551234567:4@s.whatsapp.net'),
            pairedJid: '15551234567:4@s.whatsapp.net',
          ),
          config: const WhatsAppConfig(enabled: true),
          dmAccess: DmAccessController(mode: DmAccessMode.pairing),
          mentionGating: MentionGating(requireMention: false, mentionPatterns: [], ownJid: ''),
        ),
      ).call;

      final res = await handler(Request('GET', Uri.parse('http://localhost/settings/channels/whatsapp')));
      final body = await res.readAsString();

      expect(res.statusCode, equals(200));
      expect(body, contains('WhatsApp'));
      expect(body, contains('Pairing / Registration'));
      expect(body, isNot(contains('This page covers access policy and routing')));
    });

    test('renders Signal detail page when pairing is still needed', () async {
      final handler = webRoutes(
        sessions,
        messages,
        signalChannel: SignalChannel(
          sidecar: FakeSignalCliManager(fakeHealthy: true),
          config: const SignalConfig(enabled: true),
          dmAccess: DmAccessController(mode: DmAccessMode.open),
          mentionGating: MentionGating(requireMention: false, mentionPatterns: const [], ownJid: ''),
          dataDir: tempDir.path,
        ),
      ).call;

      final res = await handler(Request('GET', Uri.parse('http://localhost/settings/channels/signal')));
      final body = await res.readAsString();

      expect(res.statusCode, equals(200));
      expect(body, contains('Pairing needed'));
      expect(body, contains('Pairing / Registration'));
      expect(body, isNot(contains('Disconnect')));
    });
  });

  test('settings page reflects configured Google Chat even when channel is not connected', () async {
    final handler = webRoutes(
      sessions,
      messages,
      config: const DartclawConfig(
        channels: ChannelConfig(
          channelConfigs: {
            'google_chat': {'enabled': true, 'require_mention': true, 'dm_access': 'open', 'group_access': 'disabled'},
          },
        ),
      ),
    ).call;

    final res = await handler(Request('GET', Uri.parse('http://localhost/settings')));
    final body = await res.readAsString();

    expect(res.statusCode, equals(200));
    expect(body, contains('Google Chat Channel'));
    expect(body, contains('Configured'));
  });

  test(
    'Google Chat detail page reports Configured (not Not configured) when enabled in config but not connected',
    () async {
      final handler = webRoutes(
        sessions,
        messages,
        config: const DartclawConfig(
          channels: ChannelConfig(
            channelConfigs: {
              'google_chat': {
                'enabled': true,
                'require_mention': true,
                'dm_access': 'open',
                'group_access': 'disabled',
              },
            },
          ),
        ),
      ).call;

      final res = await handler(Request('GET', Uri.parse('http://localhost/settings/channels/google_chat')));
      final body = await res.readAsString();

      expect(res.statusCode, equals(200));
      expect(body, contains('Google Chat'));
      // Consistent with the settings overview card: enabled-in-config-but-no-live-channel is "Configured".
      expect(body, contains('Configured'));
      expect(body, isNot(contains('Not configured')));
    },
  );

  group('login routes', () {
    test('GET /login preserves next path and token hint in the form', () async {
      final res = await handler(Request('GET', Uri.parse('http://localhost/login?next=%2Ftasks&token=abc123')));
      final body = await res.readAsString();

      expect(res.statusCode, equals(200));
      expect(body, contains('name="next"'));
      expect(body, contains('value="/tasks"'));
      expect(body, contains('value="abc123"'));
    });

    test('POST /login redirects to provided next path on success', () async {
      final handler = webRoutes(
        sessions,
        messages,
        tokenService: TokenService(token: 'a' * 64),
        gatewayToken: 'a' * 64,
      ).call;

      final res = await handler(
        Request(
          'POST',
          Uri.parse('http://localhost/login'),
          headers: {'content-type': 'application/x-www-form-urlencoded'},
          body: 'token=${'a' * 64}&next=%2Ftasks%3Fstatus%3Dreview',
        ),
      );

      expect(res.statusCode, equals(302));
      expect(res.headers['location'], '/tasks?status=review');
      expect(res.headers['set-cookie'], contains('dart_session='));
    });

    test('POST /login refuses an oversized body before validating the token', () async {
      final handler = webRoutes(
        sessions,
        messages,
        tokenService: TokenService(token: 'a' * 64),
        gatewayToken: 'a' * 64,
      ).call;

      final res = await handler(
        Request(
          'POST',
          Uri.parse('http://localhost/login'),
          headers: {'content-type': 'application/x-www-form-urlencoded'},
          body: 'token=${'a' * 64}&pad=${'x' * 9000}',
        ),
      );

      expect(res.statusCode, equals(413));
      expect(res.headers['set-cookie'], isNull);
    });

    test('POST /login can set Secure cookie flag', () async {
      final handler = webRoutes(
        sessions,
        messages,
        tokenService: TokenService(token: 'a' * 64),
        gatewayToken: 'a' * 64,
        cookieSecure: true,
      ).call;

      final res = await handler(
        Request(
          'POST',
          Uri.parse('http://localhost/login'),
          headers: {'content-type': 'application/x-www-form-urlencoded'},
          body: 'token=${'a' * 64}',
        ),
      );

      expect(res.statusCode, equals(302));
      expect(res.headers['set-cookie'], contains('Secure'));
    });

    test('POST /login fires FailedAuthEvent on invalid token', () async {
      final eventBus = EventBus();
      addTearDown(eventBus.dispose);
      final events = <FailedAuthEvent>[];
      final sub = eventBus.on<FailedAuthEvent>().listen(events.add);
      addTearDown(sub.cancel);

      final handler = webRoutes(
        sessions,
        messages,
        tokenService: TokenService(token: 'a' * 64),
        gatewayToken: 'a' * 64,
        eventBus: eventBus,
      ).call;

      final res = await handler(
        Request(
          'POST',
          Uri.parse('http://localhost/login'),
          headers: {'content-type': 'application/x-www-form-urlencoded'},
          body: 'token=wrong',
        ),
      );

      expect(res.statusCode, equals(200));
      await Future<void>.delayed(Duration.zero);
      expect(events, hasLength(1));
      expect(events.single.source, 'login');
      expect(events.single.reason, 'invalid_login_token');
      expect(events.single.limited, isFalse);
    });

    test('POST /login refuses further wrong tokens past the limit, and still accepts the right one', () async {
      final handler = webRoutes(
        sessions,
        messages,
        tokenService: TokenService(token: 'a' * 64),
        gatewayToken: 'a' * 64,
        rateLimiter: AuthRateLimiter(maxAttempts: 2),
      ).call;
      Future<Response> login(String token) async => handler(
        Request(
          'POST',
          Uri.parse('http://localhost/login'),
          headers: {'content-type': 'application/x-www-form-urlencoded'},
          body: 'token=$token',
        ),
      );

      expect((await login('wrong')).statusCode, 200);
      expect((await login('wrong')).statusCode, 200);
      final refused = await login('wrong');
      expect(refused.statusCode, 429);
      expect(await refused.readAsString(), allOf(contains('Too many wrong tokens'), contains('name="token"')));

      expect((await login('a' * 64)).statusCode, 302);
      expect((await login('wrong')).statusCode, 200, reason: 'signing in clears the count');
    });
  });

  // -------------------------------------------------------------------------
  group('Security headers and SPA fragment behaviour', () {
    test('Vary: HX-Request header present on responses', () async {
      final pipeline = const Pipeline()
          .addMiddleware(securityHeadersMiddleware())
          .addHandler(webRoutes(sessions, messages).call);
      final res = await pipeline(Request('GET', Uri.parse('http://localhost/')));
      expect(res.headers['vary'], contains('HX-Request'));
    });

    test('HX-Request: true returns fragment without DOCTYPE', () async {
      final session = await sessions.createSession();
      await sessions.updateTitle(session.id, 'Editable conversation');
      final res = await handler(
        Request('GET', Uri.parse('http://localhost/sessions/${session.id}'), headers: {'HX-Request': 'true'}),
      );
      expect(res.statusCode, equals(200));
      final body = await res.readAsString();
      expect(body, isNot(contains('<!DOCTYPE html>')));
      expect(body, contains('<title>Editable conversation - DartClaw</title>'));
      expect(body, contains('id="main-content"'));
    });
  });

  // -------------------------------------------------------------------------
  group('page-declared routes', () {
    Handler handlerFor(DashboardPage page) {
      final registry = PageRegistry()..register(page);
      return webRoutes(sessions, messages, kvService: kvService, pageRegistry: registry).call;
    }

    test('a declared POST sub-route is served through the page handler with its path parameter', () async {
      final page = _DeclaringStubPage();
      final res = await handlerFor(page)(Request('POST', Uri.parse('http://localhost/stub/abc-1/act')));

      expect(res.statusCode, equals(200));
      expect(await res.readAsString(), equals('acted on abc-1'));
      expect(page.seenMethods, equals(['POST']));
    });

    test('the page GET keeps working alongside its declared routes', () async {
      final res = await handlerFor(_DeclaringStubPage())(Request('GET', Uri.parse('http://localhost/stub')));

      expect(res.statusCode, equals(200));
      expect(await res.readAsString(), equals('page'));
    });

    test('a throw inside a declared route answers exactly as a throwing page GET does', () async {
      final handler = handlerFor(_ThrowingStubPage());

      final fromGet = await handler(Request('GET', Uri.parse('http://localhost/stub')));
      final fromDeclared = await handler(Request('POST', Uri.parse('http://localhost/stub/abc-1/act')));

      final getBody = await fromGet.readAsString();
      expect(fromDeclared.statusCode, equals(fromGet.statusCode));
      expect(fromDeclared.headers['content-type'], equals(fromGet.headers['content-type']));
      expect(await fromDeclared.readAsString(), equals(getBody));
      expect(getBody, contains('Failed to load Stub: Exception: boom'));
    });
  });
}

class _DeclaringStubPage extends DashboardPage {
  final seenMethods = <String>[];

  @override
  String get route => '/stub';

  @override
  String get title => 'Stub';

  @override
  String get navGroup => 'test';

  @override
  List<PageRouteDeclaration> get declaredRoutes => const [(method: 'POST', path: '/stub/<id>/act')];

  @override
  Future<Response> handler(Request request, PageContext context) async {
    final id = request.params['id'];
    if (id == null) return Response.ok('page');
    seenMethods.add(request.method);
    return Response.ok('acted on $id');
  }
}

class _ThrowingStubPage extends DashboardPage {
  @override
  String get route => '/stub';

  @override
  String get title => 'Stub';

  @override
  String get navGroup => 'test';

  @override
  List<PageRouteDeclaration> get declaredRoutes => const [(method: 'POST', path: '/stub/<id>/act')];

  @override
  Future<Response> handler(Request request, PageContext context) async => throw Exception('boom');
}

class _RecoveryNoticeTurns implements TurnManager {
  new(this._sessionIds);

  final Set<String> _sessionIds;

  @override
  bool consumeRecoveryNotice(String sessionId) => _sessionIds.remove(sessionId);

  @override
  TurnStatusSnapshot turnStatus(String sessionId) => TurnStatusSnapshot.idle(sessionId);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName} not implemented in _RecoveryNoticeTurns');
}

class _StatusTurns implements TurnManager {
  new(this._status);

  final TurnStatusSnapshot _status;

  @override
  TurnStatusSnapshot turnStatus(String sessionId) => _status;

  @override
  bool consumeRecoveryNotice(String sessionId) => false;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName} not implemented in _StatusTurns');
}
