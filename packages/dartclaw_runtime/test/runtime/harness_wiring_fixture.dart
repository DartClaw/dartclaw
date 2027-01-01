import 'dart:io';

import 'package:dartclaw_runtime/src/concurrency/session_lock_manager.dart'
    show SessionLockNow, SessionLockTimerFactory;
import 'package:dartclaw_runtime/src/runtime/harness_wiring.dart';
import 'package:dartclaw_runtime/src/runtime/security_wiring.dart';
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show ContainerAuthorityLease, DartclawServer, GatewayPrincipal;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show ProviderProbeEnvironment;
import 'package:path/path.dart' as p;

import 'fake_container_authority.dart';

import 'package:dartclaw_testing/dartclaw_testing.dart'
    show
        FakeAgentHarness,
        InMemoryAgentExecutionRepository,
        InMemoryTemporalKnowledgeGraphService,
        openPreparedTaskBackend,
        seedCanonicalMemory;

const _workspacePromptFiles = {
  'SOUL.md': 'Soul prompt',
  'USER.md': 'User prompt',
  'TOOLS.md': 'Tool prompt',
  'AGENTS.md': '## Agent prompt',
};

/// Writes the behavior files plus one canonical learning and one canonical error.
///
/// Both have to go through the corpus authority: `learnings.md` and `errors.md`
/// are canonical member paths, so hand-written legacy Markdown at either path
/// fails corpus hydration.
Future<void> writeWorkspacePromptFiles(String workspaceDir) async {
  Directory(workspaceDir).createSync(recursive: true);
  for (final entry in _workspacePromptFiles.entries) {
    File(p.join(workspaceDir, entry.key)).writeAsStringSync(entry.value);
  }
  await seedCanonicalMemory(workspaceDir, learnings: const ['Recent learning'], errors: const ['Recent error']);
}

Future<StorageWiring> wireTestStorage({
  required DartclawConfig config,
  required EventBus eventBus,
  required Never Function(int) exitFn,
  TaskRepository? taskRepository,
  PostgresBackend? preparedBackend,
}) async {
  final storage = StorageWiring(
    config: config,
    eventBus: eventBus,
    taskBackendFactory: (_) async => preparedBackend ?? openPreparedTaskBackend(),
    taskRepositoryFactory: taskRepository == null ? null : (_) => taskRepository,
    agentExecutionRepositoryFactory: taskRepository == null ? null : (_) => InMemoryAgentExecutionRepository(),
    knowledgeGraphFactory: (_) => InMemoryTemporalKnowledgeGraphService(),
    exitFn: exitFn,
  );
  await storage.wire();
  return storage;
}

/// Without [providerProbeEnvironment] nothing can classify, so the content guard
/// is turned off rather than left to refuse startup over a provider CLI the test
/// never runs.
Future<SecurityWiring> wireTestSecurity({
  required DartclawConfig config,
  required String dataDir,
  String? runtimeCwd,
  String? sourceCheckoutDir,
  required EventBus eventBus,
  required Never Function(int) exitFn,
  Future<ProviderProbeEnvironment> Function(String providerId)? providerProbeEnvironment,
}) async {
  final security = SecurityWiring(
    config: providerProbeEnvironment != null
        ? config
        : config.copyWith(security: config.security.copyWith(contentGuardEnabled: false)),
    dataDir: dataDir,
    localRepositoryDir: runtimeCwd ?? dataDir,
    sourceCheckoutDir: sourceCheckoutDir,
    eventBus: eventBus,
    exitFn: exitFn,
    auditLogger: GuardAuditLogger(dataDir: dataDir),
    providerProbeEnvironment: providerProbeEnvironment ?? (_) => throw StateError('the content guard is off'),
  );
  await security.wire(
    agentDefs: config.agent.definitions.isNotEmpty ? config.agent.definitions : [AgentDefinition.searchAgent()],
  );
  return security;
}

Future<HarnessWiring> wireTestHarness({
  required DartclawConfig config,
  required String dataDir,
  required HarnessFactory harnessFactory,
  required Never Function(int) exitFn,
  required StorageWiring storage,
  required SecurityWiring security,
  required EventBus eventBus,
  required DartclawServer Function() serverRefGetter,
  String? runtimeCwd,
  Map<String, CredentialEntry> Function()? subscriptionCredentials,
  List<HarnessRegistrar> harnessRegistrars = const [],
  bool headless = false,
  int port = 3333,
  Map<String, String>? environment,
  SessionLockTimerFactory? turnTimerFactory,
  SessionLockNow? turnNow,
  String? Function(RunOrigin origin)? workRefusal,
  String? Function(TurnProvenance?)? currentChannelReplayScope,
}) async {
  final harnessWiring = HarnessWiring(
    config: config,
    dataDir: dataDir,
    runtimeCwd: runtimeCwd ?? dataDir,
    port: port,
    harnessFactory: harnessFactory,
    exitFn: exitFn,
    storage: storage,
    security: security,
    messageRedactor: MessageRedactor(),
    eventBus: eventBus,
    subscriptionCredentials: subscriptionCredentials,
    harnessRegistrars: harnessRegistrars,
    headless: headless,
    environment: environment,
    turnTimerFactory: turnTimerFactory,
    turnNow: turnNow,
    workRefusal: workRefusal,
    currentChannelReplayScope: currentChannelReplayScope,
  );
  await harnessWiring.wire(turnManagerGetter: () => serverRefGetter().turns);
  await harnessWiring.startPrimary();
  return harnessWiring;
}

/// A harness that keeps the turn context the runner hands it, as the real harnesses do.
final class TurnContextHarness extends FakeAgentHarness implements HarnessTurnContextSink {
  new({super.supportsNoWorkTools}) : super(promptStrategy: PromptStrategy.append);

  @override
  HarnessTurnContext? activeTurnContext;

  @override
  void setTurnContext(HarnessTurnContext? context) => activeTurnContext = context;
}

/// Stands in for a host that found a container runtime: the real posture needs
/// Docker, and the warning under test reads `containersEnabled` alone.
///
/// Profiles and authority acquisition are faked too so an `execution: container`
/// primary reaches the end of wiring instead of failing on the missing runtime.
class ContainerCapableSecurityWiring extends SecurityWiring {
  new({
    required super.config,
    required super.dataDir,
    required super.localRepositoryDir,
    required super.eventBus,
    required super.exitFn,
    required super.auditLogger,
  }) : super(providerProbeEnvironment: (_) => throw UnimplementedError('this test classifies no content'));

  @override
  bool get containersEnabled => true;

  @override
  Set<String> get availableContainerProfiles => const {'workspace', 'restricted'};

  @override
  Future<ContainerAuthorityLease> acquireContainerAuthority(
    GatewayPrincipal principal, {
    Set<String> allowedMcpTools = const {},
    String? artifactsDir,
    String? workspaceDir,
    String? executionDir,
    bool useOwnerWorkspace = true,
    bool volatileGeneratedState = false,
  }) async => FakeContainerAuthorityLease();
}
