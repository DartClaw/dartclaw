import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/auth/auth_middleware.dart';
import 'package:dartclaw_runtime/src/auth/token_service.dart';
import 'package:dartclaw_runtime/src/memory/memory_admin_service.dart';
import 'package:dartclaw_runtime/src/memory/memory_status_service.dart';
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_runtime/src/web/page_registry.dart';
import 'package:dartclaw_runtime/src/web/pages/memory_page.dart';
import 'package:dartclaw_runtime/src/web/web_routes.dart';
import 'package:dartclaw_runtime/src/workspace/workspace_service.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show InMemoryFullTextIndex, openPreparedTaskBackend, seedCanonicalMemory;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../../integration/memory_review_fixture.dart';

Future<ReviewMemoryPage> wireReviewMemoryPage(
  ReviewFixture fixture, {
  StorageWiring? existingStorage,
  DatabaseBackend? preparedBackend,
}) async {
  final storage = existingStorage ?? await _openReviewStorage(fixture, preparedBackend);
  final config = storage.config;
  final admin = MemoryAdminService(storage: storage, findings: fixture.service);
  final status = MemoryStatusService(workspaceDir: config.workspaceDir, config: config, kvService: storage.kvService);
  final inventory = await admin.inventory();
  final selector =
      (inventory['corpora'] as List).cast<Map<String, Object?>>().singleWhere(
            (corpus) => corpus['principal'] == 'agent:a',
          )['selector']
          as String;
  final page = MemoryPage(memoryStatusServiceGetter: () => status, memoryAdminServiceGetter: () => admin);
  final router = webRoutes(
    fixture.sessions,
    fixture.messages,
    pageRegistry: PageRegistry()..register(page),
    config: config,
    dataDir: fixture.root.path,
  );
  final handler = const Pipeline()
      .addMiddleware(
        authMiddleware(
          tokenService: TokenService(token: ReviewFixture.token),
          gatewayToken: ReviewFixture.token,
        ),
      )
      .addHandler(router.call);
  fixture.projection = () async {
    final context = storage.ownerMemoryContext;
    final manifest = await context.corpus.manifest();
    final health = await context.health.read(
      canonicalRevision: manifest.collectionRevision,
      canonicalFingerprint: manifest.fingerprint,
    );
    return health.isCurrent(manifest.collectionRevision, manifest.fingerprint);
  };
  return ReviewMemoryPage(handler, selector, admin, status, storage);
}

Future<StorageWiring> _openReviewStorage(ReviewFixture fixture, DatabaseBackend? preparedBackend) async {
  final managed = AgentWorkspace.managed(
    agentId: 'a',
    dataDir: fixture.root.path,
    ownerWorkspaceDir: fixture.corpus.workspaceDir,
  );
  await WorkspaceService(dataDir: fixture.root.path).prepareManagedAgents([managed]);
  await seedCanonicalMemory(
    managed.directory,
    topics: const {
      'general': ['Agent A baseline'],
    },
  );
  final config = DartclawConfig(
    server: ServerConfig(dataDir: fixture.root.path),
    agent: AgentConfig(
      definitions: [
        AgentDefinition(
          id: 'a',
          description: 'Agent A',
          prompt: '',
          allowedTools: const {'memory_read', 'memory_search', 'memory_apply'},
          workspace: managed,
        ),
      ],
    ),
  );
  final indices = <PostgresFtsTable, InMemoryFullTextIndex>{};
  final storage = StorageWiring(
    config: config,
    eventBus: EventBus(),
    taskBackendFactory: (_) async => preparedBackend ?? await openPreparedTaskBackend(),
    taskBackendIsPrepared: true,
    searchIndexFactory: (_, table, {required withinTransaction}) =>
        indices.putIfAbsent(table, InMemoryFullTextIndex.new),
    exitFn: (code) => throw StateError('unexpected exit $code'),
  );
  await storage.wire();
  addTearDown(() async {
    await storage.messages.dispose();
    await storage.dispose();
  });
  return storage;
}

final class const ReviewMemoryPage(
  final Handler handler,
  final String agentSelector,
  final MemoryAdminService admin,
  final MemoryStatusService status,
  final StorageWiring storage,
) {
  Future<String> get(String path) async {
    final response = await handler(Request('GET', Uri.parse('http://localhost$path'), headers: _headers));
    expect(response.statusCode, 200);
    return response.readAsString();
  }

  Future<Response> decide(String source, String review, String decision, {String selector = 'owner'}) async => handler(
    Request(
      'POST',
      Uri.http('localhost', '/memory/reviews/decision', {'source': source, 'review': review, 'corpus': selector}),
      headers: _headers,
      body: '{"action":"approve","decision":"$decision"}',
    ),
  );

  static const _headers = {'authorization': 'Bearer ${ReviewFixture.token}', 'content-type': 'application/json'};
}

Uri reversalUri(ReviewFixture fixture, String reviewId, {String selector = 'owner'}) => Uri.http(
  'localhost',
  '/memory/reviews/reversal',
  {'source': fixture.sessionId, 'review': reviewId, 'corpus': selector},
);

Future<Map<String, dynamic>> reversalRequest(ReviewMemoryPage page, Uri uri, {String? decision}) async {
  final response = await page.handler(
    Request(
      decision == null ? 'GET' : 'POST',
      uri,
      headers: {
        'authorization': 'Bearer ${ReviewFixture.token}',
        if (decision != null) 'content-type': 'application/json',
      },
      body: decision == null ? null : jsonEncode({'decision': decision}),
    ),
  );
  expect(response.headers, containsPair('cache-control', 'no-store'), reason: 'HTTP ${response.statusCode}');
  final result = jsonDecode(await response.readAsString()) as Map<String, dynamic>;
  expect(response.statusCode, result['status'] == 'unavailable' ? 404 : 200);
  return result;
}
