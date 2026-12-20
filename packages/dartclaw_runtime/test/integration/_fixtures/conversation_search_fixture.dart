import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:dartclaw_workflow/testing.dart' show FakeProviderAuthPreflight;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../api/api_test_helpers.dart';

final class ConversationSearchFixture {
  new _(this._runtime, this.index, this._indexState, this._open, this._harnesses);

  final _IndexState _indexState;
  set indexUnavailable(bool value) => _indexState.unavailable = value;
  set retirementUnavailable(bool value) => _indexState.retirementUnavailable = value;

  DartclawRuntime _runtime;
  final Future<DartclawRuntime> Function() _open;
  final InMemoryFullTextIndex index;
  final List<FakeAgentHarness> _harnesses;

  int get turnCallCount => _harnesses.fold(0, (total, harness) => total + harness.turnCallCount);

  DartclawRuntime get runtime => _runtime;
  ApiRouteTestClient get client => ApiRouteTestClient(
    (request) =>
        _runtime.server!.handler(request.change(headers: {...request.headers, 'authorization': 'Bearer $_token'})),
  );

  Future<void> restart() async {
    await _runtime.shutdown();
    _runtime = await _open();
  }

  SessionService get sessions => runtime.sessionService;
  MessageService get messages => runtime.messageService;

  Future<void> rebuild() async {
    await ConversationIndexProjection(sessions: sessions, messages: messages).rebuild(index);
  }

  static const _token = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
  static const namedClient = McpClientConfig(name: 'ide', tokenReference: r'${IDE_TOKEN}', token: 'fixture-ide-token');

  static Future<ConversationSearchFixture> create({Future<void> Function()? beforeUpsert}) async {
    final root = Directory.systemTemp.createTempSync('conversation_search_sources_');
    addTearDown(() => root.deleteSync(recursive: true));
    final config = DartclawConfig(
      agent: const AgentConfig(provider: 'claude'),
      credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'fixture-key')}),
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)},
      ),
      gateway: const GatewayConfig(token: _token, mcpClients: [namedClient]),
      server: ServerConfig(dataDir: root.path, claudeExecutable: Platform.resolvedExecutable),
    );
    final indexState = _IndexState();
    final index = InMemoryFullTextIndex(
      beforeUpsert: beforeUpsert,
      beforeSearch: () async {
        if (indexState.unavailable) throw StateError('index unavailable');
      },
      beforeDelete: () async {
        if (indexState.retirementUnavailable) throw StateError('retirement unavailable');
      },
    );
    final configFile = File(p.join(root.path, 'dartclaw.yaml'))..writeAsStringSync('# fixture');
    final harnesses = <FakeAgentHarness>[];
    Future<DartclawRuntime> open() => DartclawRuntime.build(
      config,
      dataDir: root.path,
      port: 0,
      harnessFactory: HarnessFactory()
        ..register('claude', (_) {
          final harness = FakeAgentHarness();
          harnesses.add(harness);
          return harness;
        }),
      taskBackendFactory: (_) async => openPreparedTaskBackend(),
      taskBackendIsPrepared: true,
      searchIndexFactory: (_, table, {required withinTransaction}) =>
          table == PostgresFtsTable.conversationChunks ? index : InMemoryFullTextIndex(),
      stderrLine: (_) {},
      exitFn: (code) => throw StateError('unexpected exit $code'),
      resolvedConfigPath: configFile.path,
      messageRedactor: MessageRedactor(),
      resolvedAssets: const ResolvedAssets.embedded(),
      runWorkflowSkillsBootstrap: false,
      providerAuthPreflight: FakeProviderAuthPreflight(),
    );
    final fixture = ConversationSearchFixture._(await open(), index, indexState, open, harnesses);
    addTearDown(() => fixture.runtime.shutdown());
    return fixture;
  }
}

final class _IndexState {
  bool unavailable = false;
  bool retirementUnavailable = false;
}
