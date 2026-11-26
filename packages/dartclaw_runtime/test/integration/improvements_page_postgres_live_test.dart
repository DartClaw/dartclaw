@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/server.dart' show ServerCoreDeps, ServerTurnDeps, ServerWebDeps;
import 'package:dartclaw_runtime/src/server_composition.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowService;
import 'package:dartclaw_workflow/testing.dart' show FakeProviderAuthPreflight, InMemoryWorkflowRunRepository;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../../../dartclaw_core/test/storage/postgres_live_support.dart';

const _injectedDsn = 'postgresql://runtime:PostgresProbeSecretX9@injected.invalid/dartclaw';
const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

void main() {
  setUpAll(initEmbeddedTemplates);
  tearDownAll(resetTemplates);

  test('S01/S11 a composed server refreshes a PR from GitHub, settles a draft and recounts', () async {
    final github = await _FakeGitHub.start({'/repos/acme/website/pulls/212': '{"state":"closed","merged":true}'});
    addTearDown(github.close);
    await withPostgresBackend((backend, namespace) async {
      final dataDir = Directory.systemTemp.createTempSync('improvements_live_');
      addTearDown(() => dataDir.deleteSync(recursive: true));
      final runtime = await _build(namespace, dataDir, github.uri);
      try {
        final empty = await _get(runtime, '/improvements');
        expect(empty, contains('No proposals yet'));
        expect(empty, contains('>Needs review (0)</a>'));

        final proposals = ImprovementProposalRepository(backend);
        final created = DateTime.now().toUtc().subtract(const Duration(hours: 1));
        await proposals.insertProposal(
          _proposal('proposal-a', created, kind: ImprovementProposalKind.pullRequest, remoteStatus: 'open'),
        );
        await proposals.insertProposal(
          _proposal(
            'proposal-b',
            created.subtract(const Duration(minutes: 1)),
            kind: ImprovementProposalKind.issueDraft,
            draftBody: 'Review skill reports style nits as gating findings\n\nBody.',
          ),
        );
        await proposals.insertProposal(
          _proposal(
            'proposal-r',
            created.subtract(const Duration(minutes: 2)),
            kind: ImprovementProposalKind.patchDraft,
            draftBody: '+## Test plan',
            state: ImprovementProposalState.rejected,
            resolvedAt: created,
          ),
        );

        final first = await _get(runtime, '/improvements');
        final workNav = RegExp(r'<nav id="sidebar-work-nav"[\s\S]*?</nav>').firstMatch(first)![0]!;
        final entries = RegExp(r'<a class="sidebar-nav-item[^"]*"[^>]*>')
            .allMatches(workNav)
            .map((m) => m[0]!)
            .toList();
        expect(entries.last, contains('href="/improvements"'));
        expect(entries.last, contains('aria-current="page"'));
        expect(RegExp(r'sidebar-nav-label">([^<]*)<').allMatches(workNav).map((m) => m[1]).last, 'Improvements');
        expect(first, contains('>Needs review (1)</a>'));
        expect(first, contains('>Resolved (2)</a>'));
        expect(first, contains('id="proposal-proposal-b"'));
        expect(first, isNot(contains('id="proposal-proposal-a"')));
        expect(first, contains('<span class="t-metric">50%</span>'));
        expect(first, contains('<span>1 approved ÷ 2 resolved</span>'));

        await _get(runtime, '/improvements');
        final resolved = await _get(runtime, '/improvements?tab=resolved');
        final today = DateTime.now();
        final date = '${today.day} ${_months[today.month - 1]}';
        expect(resolved, contains('PR #212</a><span> merged $date</span>'));
        expect(github.requests, [('GET', '/repos/acme/website/pulls/212', 'Bearer ghp_skeleton')]);

        final filed = await runtime.server!.handler(
          Request(
            'POST',
            Uri.parse('http://localhost/improvements/proposal-b/filed'),
            headers: const {
              'host': 'localhost',
              'origin': 'http://localhost',
              'HX-Request': 'true',
              'content-type': 'application/x-www-form-urlencoded',
            },
            body: 'issue_url=${Uri.encodeQueryComponent('https://github.com/IT-HUSET/andthen/issues/87')}',
          ),
        );
        final filedBody = await filed.readAsString();
        expect(filed.statusCode, 200, reason: filedBody);
        expect(filedBody, contains('>Needs review (0)</a>'));
        expect(filedBody, contains('>Resolved (3)</a>'));
        expect(filedBody, contains('<span class="t-metric">67%</span>'));
        expect(filedBody, contains('<span>2 approved ÷ 3 resolved</span>'));
        expect(jsonDecode(filed.headers['hx-trigger']!), {
          'dc:toast': {'type': 'success', 'message': 'Marked as filed'},
        });

        final after = await _get(runtime, '/improvements?tab=resolved');
        expect(after, contains('<span>Filed as </span>'));
        expect(after, contains('>IT-HUSET/andthen issue 87</a><span> on $date</span>'));
        final b = (await proposals.getProposal('proposal-b'))!;
        expect((b.state, b.url), (ImprovementProposalState.approved, 'https://github.com/IT-HUSET/andthen/issues/87'));
        expect(github.requests, hasLength(1), reason: 'an action re-reads without asking GitHub');
      } finally {
        await runtime.shutdown();
      }
    });
  });

  test('S11 a server whose store keeps no proposals shows no Improvements entry and answers 404', () async {
    final tempDir = Directory.systemTemp.createTempSync('improvements_absent_');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final sessions = SessionService(baseDir: tempDir.path);
    final messages = MessageService(baseDir: tempDir.path);
    final worker = FakeAgentHarness();
    final eventBus = EventBus();
    final tasks = TaskService(InMemoryTaskRepository(), eventBus: eventBus);
    final kv = KvService(filePath: p.join(tempDir.path, 'kv.json'));
    final workflows = WorkflowService.lifecycleOnly(
      repository: InMemoryWorkflowRunRepository(),
      taskService: tasks,
      messageService: messages,
      eventBus: eventBus,
      kvService: kv,
      dataDir: tempDir.path,
    );
    addTearDown(() async {
      await workflows.dispose();
      await tasks.dispose();
      await kv.dispose();
      await worker.dispose();
    });
    final server = composeServer(
      core: ServerCoreDeps(sessions: sessions, messages: messages, worker: worker, assetSource: AssetSource.embedded),
      turn: ServerTurnDeps(
        turns: composeServerTurns(
          sessions: sessions,
          messages: messages,
          worker: worker,
          behavior: BehaviorFileService(workspaceDir: tempDir.path),
        ),
      ),
      web: ServerWebDeps(workflowService: workflows),
    );

    final runs = await server.handler(Request('GET', Uri.parse('http://localhost/runs')));
    final html = await runs.readAsString();
    expect(runs.statusCode, 200, reason: html);
    expect(html, contains('href="/workflows"'));
    expect(html, isNot(contains('Improvements')));
    final improvements = await server.handler(Request('GET', Uri.parse('http://localhost/improvements')));
    expect(improvements.statusCode, 404);
  });
}

ImprovementProposal _proposal(
  String id,
  DateTime createdAt, {
  required ImprovementProposalKind kind,
  String? draftBody,
  String? remoteStatus,
  ImprovementProposalState state = ImprovementProposalState.open,
  DateTime? resolvedAt,
}) => ImprovementProposal(
  id: id,
  projectId: 'website',
  runId: 'run-proposer',
  pattern: 'pattern $id',
  problem: 'Problem $id',
  fix: 'Fix $id',
  target: const ProposalTarget(kind: ProposalTargetKind.projectFile, value: 'workflows/implement-story.yaml'),
  citedRuns: [
    for (final run in ['task-1', 'task-2', 'task-3']) CitedRun(id: run, kind: CitedRunKind.task, signalAt: createdAt),
  ],
  evidenceCount: 3,
  kind: kind,
  url: kind == ImprovementProposalKind.pullRequest ? 'https://github.com/acme/website/pull/212' : null,
  draftBody: draftBody,
  state: state,
  remoteStatus: remoteStatus,
  stateRefreshedAt: remoteStatus == null ? null : createdAt,
  createdAt: createdAt,
  resolvedAt: resolvedAt,
);

Future<String> _get(DartclawRuntime runtime, String path) async {
  final response = await runtime.server!.handler(
    Request('GET', Uri.parse('http://localhost$path'), headers: const {'host': 'localhost'}),
  );
  final body = await response.readAsString();
  expect(response.statusCode, 200, reason: body);
  return body;
}

/// A loopback GitHub REST API answering each path in [_answers] with 200, recording method, path and bearer token.
final class _FakeGitHub {
  new _(this._server, this._answers) {
    _server.listen((request) async {
      requests.add((request.method, request.uri.path, request.headers.value(HttpHeaders.authorizationHeader)));
      final answer = _answers[request.uri.path];
      request.response
        ..statusCode = answer == null ? 404 : 200
        ..headers.contentType = ContentType.json
        ..write(answer ?? '{"message":"Not Found"}');
      await request.response.close();
    });
  }

  static Future<_FakeGitHub> start(Map<String, String> answers) async =>
      _FakeGitHub._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0), answers);

  final HttpServer _server;
  final Map<String, String> _answers;
  final requests = <(String, String, String?)>[];

  Uri get uri => Uri.parse('http://127.0.0.1:${_server.port}');

  Future<void> close() => _server.close(force: true);
}

/// `dartclaw serve` on its own backend in [namespace], with project `website` on record and [github] as the GitHub API.
Future<DartclawRuntime> _build(String namespace, Directory dataDir, Uri github) async {
  final uri = Uri.parse(Platform.environment['DARTCLAW_TEST_POSTGRES_URL']!);
  final dsn = uri.replace(queryParameters: {...uri.queryParameters, 'sslmode': 'disable'}).toString();
  final backend = await PostgresBackend.open(dsn: dsn, poolSize: 3, namespace: namespace);
  const credentials = CredentialsConfig(
    entries: {
      'anthropic': CredentialEntry(apiKey: 'anthropic-key'),
      'gh': CredentialEntry.githubToken(token: 'ghp_skeleton'),
    },
  );
  final config = DartclawConfig(
    agent: const AgentConfig(provider: 'claude'),
    credentials: credentials,
    providers: ProvidersConfig(
      entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)},
    ),
    gateway: const GatewayConfig(authMode: 'none'),
    database: const DatabaseConfig(url: _injectedDsn, urlEnvVars: ['DARTCLAW_TEST_POSTGRES_URL'], poolSize: 3),
    server: ServerConfig(dataDir: dataDir.path, claudeExecutable: Platform.resolvedExecutable),
    scheduling: const SchedulingConfig(heartbeatEnabled: false),
  );
  await seedCanonicalMemory(config.workspaceDir);
  final website = Project(
    id: 'website',
    name: 'Website',
    remoteUrl: 'https://github.com/acme/website.git',
    localPath: p.join(dataDir.path, 'projects', 'website'),
    defaultBranch: 'main',
    credentialsRef: 'gh',
    status: ProjectStatus.ready,
    createdAt: DateTime.now(),
  );
  File(p.join(dataDir.path, 'projects.json')).writeAsStringSync(jsonEncode({'website': website.toJson()}));
  final configFile = File(p.join(dataDir.path, 'dartclaw.yaml'))..writeAsStringSync('# improvements probe\n');
  return DartclawRuntime.build(
    config,
    dataDir: dataDir.path,
    port: 0,
    harnessFactory: HarnessFactory()..register('claude', (_) => FakeAgentHarness()),
    taskBackendFactory: (_) async => backend,
    stderrLine: (_) {},
    exitFn: (code) => throw StateError('Unexpected serve exit($code)'),
    resolvedConfigPath: configFile.path,
    messageRedactor: MessageRedactor(),
    resolvedAssets: const ResolvedAssets.embedded(),
    postgresInterlockFactory: () => PostgresInterlock(key: 1000000 + Random.secure().nextInt(1000000000)),
    runWorkflowSkillsBootstrap: false,
    providerAuthPreflight: FakeProviderAuthPreflight(),
    prCreator: PrCreator(credentials: credentials, apiBaseUri: github),
  );
}
