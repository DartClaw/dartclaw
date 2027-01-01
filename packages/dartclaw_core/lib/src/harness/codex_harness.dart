import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import '../bridge/bridge_events.dart';
import '../container/container_executor.dart';
import '../worker/worker_state.dart';

import 'agent_harness.dart';
import 'base_harness.dart';
import 'canonical_tool.dart';
import 'codex_environment.dart';
import 'codex_config_generator.dart';
import 'codex_protocol_adapter.dart';
import 'codex_protocol_utils.dart';
import 'codex_settings.dart';
import 'conversation_history.dart';
import 'harness_launch_options.dart';
import 'process_lifecycle.dart';
import 'process_types.dart';
import 'protocol_message.dart' as proto;

Duration _remainingUntil(DateTime deadline) {
  final remaining = deadline.difference(DateTime.now());
  return remaining > Duration.zero ? remaining : Duration.zero;
}

Future<T> _withinTurnDeadline<T>(
  Future<T> operation,
  DateTime? deadline, {
  required FutureOr<T> Function() onTimeout,
}) => deadline == null ? operation : operation.timeout(_remainingUntil(deadline), onTimeout: onTimeout);

Future<void> _verifyCodexExecutable(String executable, CommandProbe commandProbe) async {
  ProcessResult result;
  try {
    result = await commandProbe(executable, const ['--version']);
  } on ProcessException {
    _throwMissingCodexExecutable(executable);
  }
  if (result.exitCode != 0 || '${result.stdout}'.trim().isEmpty) {
    _throwMissingCodexExecutable(executable);
  }
}

Never _throwMissingCodexExecutable(String executable) => throw UnsupportedCapabilityError(
  capability: 'Codex harness executable',
  attemptedContext: '$executable --version',
  remediation: 'Install "$executable" and ensure it is available on PATH.',
);

final class _CodexThread(final String threadId, final String? instructions, final bool durable) {
  String? previousTurn;
}

final class _CodexChild {
  String? turn;
  final Set<String?> interactions = {};
  bool awaitingResume = false;
  int? readId;
  // Null until first activity. Codex reports idle both during startup and
  // just before turn/completed, so a status event alone never settles a child.
  bool? active;
}

/// Thin subprocess lifecycle manager for `codex app-server`.
class CodexHarness extends BaseHarness
    implements
        HarnessToolApprovalResponder,
        EffectiveContextCapabilityProvider,
        ContextReadingSource,
        ModelCatalogueProvider,
        NativeSkillCapabilityProvider,
        HarnessLiveTurnOverrides {
  /// Codex executable path or name.
  final String executable;

  /// Environment passed to the Codex subprocess.
  final Map<String, String> environment;

  /// Request-scoped environment passed only to a containerized Codex subprocess.
  final Map<String, String> containerEnvironment;

  /// Provider-specific options used for Codex request settings translation.
  final Map<String, dynamic> providerOptions;

  /// Optional guard chain used to evaluate approval requests.
  final GuardChain? guardChain;

  /// Codex protocol adapter used for all wire-format translation.
  final CodexProtocolAdapter adapter;

  /// Container selected by effective policy, or `null` for host execution.
  /// A configured container must execute there or fail; placement is never inferred.
  final ContainerExecutor? containerManager;

  /// Pinned configured-agent workspace used for provider-native skill discovery.
  final String? skillWorkspaceDir;

  /// Additional roots allowed by Codex workspace-write sandbox policy.
  final List<String> declaredWritableRoots;

  /// Makes the DartClaw-dedicated `CODEX_HOME` usable and returns its path, or
  /// `null` when this deployment presents an API key instead. Awaited before
  /// every host spawn so the vendor CLI starts on a token that is not about to
  /// expire; the refresh authority behind it is the only thing that rotates the
  /// store.
  final Future<String?> Function()? prepareSubscriptionHome;

  static final _log = Logger('CodexHarness');
  static const _userInputGuidance =
      'DartClaw cannot collect answers from native mid-turn question tools. '
      'If clarification is necessary, ask in your final reply so the user can answer in a subsequent turn. '
      'A queued acknowledgement or recommended option is not a user answer.';

  final Map<String, _CodexThread> _threads = {};

  /// The most recent stderr lines, reported only if the process exits unexpectedly: Codex writes routine noise there
  /// (a skills-directory race between concurrent processes, a user hook's block), so a healthy process logs it at FINE.
  final _stderrTail = ListQueue<String>();
  static const _stderrTailLines = 20;
  String? _activeSessionId;
  String? _activeAgentId;
  int _nextRequestId = 0;
  int? _turnRequestId;
  ({Object id, String method, Completer<Map<String, dynamic>> completer})? _setupRequest;
  Completer<TurnResult>? _turnCompleter;
  final Set<String> _agentMessageDeltaIds = <String>{};
  final Set<String> _reportedQuestionItems = <String>{};
  CodexEnvironment? _environment;
  String? _activeProviderSessionId;
  ProviderTurnInput? _providerInput;
  String? _activeThreadId;
  String? _activeTurnId;
  final Map<String, _CodexChild> _children = {};
  (String, Map<String, dynamic>?, String?)? _heldRoot;
  final Map<String, ({String turnId, Timer timer, bool Function() owns})> _pendingOperatorApprovals = {};

  static const _turnResponseNotificationMethods = <String>{
    'turn/started',
    'turn/completed',
    'turn/failed',
    'item/agentMessage/delta',
    'thread/tokenUsage/updated',
  };

  final Duration _initializeTimeout;

  new({
    required super.cwd,
    this.executable = 'codex',
    super.turnTimeout = const Duration(seconds: 1800),
    super.maxRetries = 5,
    super.baseBackoff = const Duration(seconds: 5),
    ProcessFactory? processFactory,
    super.commandProbe,
    DelayFactory? delayFactory,
    Map<String, String>? environment,
    Map<String, String> containerEnvironment = const {},
    super.harnessConfig = const HarnessLaunchOptions(),
    Map<String, dynamic>? providerOptions,
    this.guardChain,
    CodexProtocolAdapter? adapter,
    super.platformCapabilities,
    this.containerManager,
    this.prepareSubscriptionHome,
    this.skillWorkspaceDir,
    this.declaredWritableRoots = const <String>[],
    super.killGracePeriod,
    Duration initializeTimeout = const Duration(seconds: 10),
  }) : environment = environment ?? Platform.environment,
       containerEnvironment = Map.unmodifiable(containerEnvironment),
       providerOptions = Map<String, dynamic>.unmodifiable(providerOptions ?? const <String, dynamic>{}),
       adapter = adapter ?? CodexProtocolAdapter(),
       _initializeTimeout = initializeTimeout,
       super(
         processLabel: 'Codex',
         log: _log,
         processFactory: processFactory ?? Process.start,
         delayFactory: delayFactory ?? Future<void>.delayed,
       );

  @override
  PromptStrategy get promptStrategy => PromptStrategy.append;

  @override
  EffectiveContextCapabilities get effectiveContextCapabilities =>
      const EffectiveContextCapabilities(model: true, effort: true);

  /// Bounds `model/list` paging against a provider that never ends the list.
  static const _modelListPageLimit = 50;

  /// Set while [discoverModelCatalogue] runs: the probe uses a dedicated home as
  /// prepared and writes none of its configuration.
  bool _discovering = false;

  /// Sends `initialize`/`initialized`, every `model/list` page and one
  /// ephemeral `thread/start` for the resolved default; never a turn.
  @override
  Future<ModelCatalogue> discoverModelCatalogue() async {
    _discovering = true;
    try {
      await start();
      final pages = <Map<String, dynamic>>[];
      String? cursor;
      do {
        if (pages.length == _modelListPageLimit) {
          throw StateError('Codex model/list did not end within $_modelListPageLimit pages');
        }
        final pageCursor = cursor;
        final page = await _setupCall((id) => adapter.buildModelListRequest(id: id, cursor: pageCursor));
        pages.add(page);
        cursor = codexModelListNextCursor(page);
      } while (cursor != null);
      // The configured model rides along exactly as a turn sends it, so the
      // resolved default is the model this deployment's turns run.
      final configured = harnessConfig.model?.trim();
      final threadStart = await _setupCall(
        (id) => adapter.buildThreadStartRequest(
          id: id,
          params: {'ephemeral': true, if (configured != null && configured.isNotEmpty) 'model': configured},
        ),
      );
      return codexModelCatalogue(pages: pages, threadStart: threadStart);
    } finally {
      _discovering = false;
      await stop();
    }
  }

  @override
  bool get supportsCostReporting => false;

  @override
  bool get supportsCachedTokens => true;

  @override
  bool get supportsSessionContinuity => true;

  @override
  bool retainsContext(String sessionId) => _threads.containsKey(sessionId);

  @override
  bool get supportsProviderSessionResume => _environment?.supportsProviderSessionResume ?? false;

  /// `turn/start` takes an `outputSchema` and the app server constrains the
  /// final assistant message to it, but no response or notification carries a
  /// typed or validated field: the reply is `text` on the agentMessage item.
  /// Readback is therefore not claimed; the schema rides as a provider-side
  /// constraint through [supportsOutputSchemaConstraint] and the caller reads
  /// the text. Verified against codex-cli 0.153.4 (ADR-031 amendment).
  @override
  bool get supportsStructuredOutput => false;

  @override
  bool get supportsOutputSchemaConstraint => true;

  @override
  String skillActivationLine(String skill) => '\$$skill';

  @override
  bool get supportsNativeSkillInvocation => true;

  /// The sandbox mode sent on `thread/start` and `turn/start`, or `null` to send
  /// none. The `thread/start` mode replaces the operator's Codex permission
  /// profile and its read denies for that thread (verified codex-cli 0.162.1),
  /// so an unset `sandbox` option sends nothing and the profile stays in force.
  ///
  /// Containerized spawns always run danger-full-access: the container is the
  /// isolation boundary, and Codex's own sandbox tooling can neither ship in
  /// the image nor start under the hardening – honoring a stricter configured
  /// value would fail every tool call while the turn still reports success
  /// (security-architecture.md § Provider Sandbox Interaction). Host
  /// approvals/guards stay active either way.
  String? get _effectiveSandbox => containerManager == null ? _stringProviderOption('sandbox') : 'danger-full-access';

  @override
  Future<void> start() => startLifecycle(
    busyMessage: 'Cannot start CodexHarness while busy',
    beforeStart: () async {
      await _cleanupEnvironment();
      if (containerManager == null) {
        await _verifyCodexExecutable(executable, commandProbe);
      }
    },
    start: () async {
      try {
        await _prepareEnvironment();
        await _environment!.setup();
        await _spawnProcess();
        await _initialize();
        await _configureSkillRoots();
        currentState = WorkerState.idle;
      } catch (_) {
        // Any startup step failed — release env/process resources before bubbling the cause.
        await _cleanupStartupFailure();
        rethrow;
      }
    },
  );

  /// Builds the Codex home lifecycle for the effective execution location.
  ///
  /// The container is started first: its generated-state mount has to exist
  /// before the auth-clean home can be written into it.
  Future<void> _prepareEnvironment() async {
    final container = containerManager;
    if (container == null) {
      // A subscription-resolved deployment runs against the DartClaw-dedicated
      // store instead of the operator's login or a home seeded from it, so
      // `use_system_codex_home` does not apply and no seeding step runs.
      final dedicatedHome = await prepareSubscriptionHome?.call();
      _environment = dedicatedHome != null
          ? CodexEnvironment.dedicated(
              developerInstructions: harnessConfig.appendSystemPrompt ?? '',
              homePath: dedicatedHome,
              writesConfig: !_discovering,
              mcpServerUrl: harnessConfig.mcpServerUrl,
              mcpGatewayToken: harnessConfig.mcpGatewayToken,
              platformCapabilities: platformCapabilities,
            )
          : CodexEnvironment(
              developerInstructions: harnessConfig.appendSystemPrompt ?? '',
              mcpServerUrl: harnessConfig.mcpServerUrl,
              mcpGatewayToken: harnessConfig.mcpGatewayToken,
              useSystemCodexHome: CodexEnvironment.useSystemHome(providerOptions),
              platformCapabilities: platformCapabilities,
            );
      return;
    }

    await container.start();
    if (!await containerExecutableRuns(container, _containerExecutable)) {
      _throwMissingCodexExecutable('$_containerExecutable (container ${container.profileId})');
    }
    if (container case final VolatileContainerGeneratedState volatile when volatile.volatileGeneratedState) {
      final home = p.posix.join(volatile.generatedStateContainerPath, 'codex-home');
      await volatile.writeGeneratedStateFile(
        'codex-home/config.toml',
        CodexConfigGenerator.generate(
          developerInstructions: harnessConfig.appendSystemPrompt ?? '',
          mcpServerUrl: container.mcpBridgeUrl,
          gatewayBaseUrl: '${container.providerBridgeUrl}/v1',
          nativeWebSearch: false,
        ),
      );
      _environment = CodexEnvironment.containerAuthCleanPrepared(
        developerInstructions: harnessConfig.appendSystemPrompt ?? '',
        containerHomePath: home,
        gatewayBaseUrl: '${container.providerBridgeUrl}/v1',
        nativeWebSearch: false,
        mcpServerUrl: container.mcpBridgeUrl,
        platformCapabilities: platformCapabilities,
      );
      return;
    }
    final hostHome = p.join(container.generatedStateDir, 'codex-home');
    final containerHome = container.containerPathForHostPath(hostHome);
    if (containerHome == null) {
      throw StateError('Codex container home is not mounted in the container: $hostHome');
    }
    _environment = CodexEnvironment.containerAuthClean(
      developerInstructions: harnessConfig.appendSystemPrompt ?? '',
      hostHomePath: hostHome,
      containerHomePath: containerHome,
      gatewayBaseUrl: '${container.providerBridgeUrl}/v1',
      // Provider-side web search escapes `network:none` because it runs at the
      // provider. Host mediation refuses it for every containerized execution;
      // turning it off here keeps the client from asking.
      nativeWebSearch: false,
      mcpServerUrl: container.mcpBridgeUrl,
      platformCapabilities: platformCapabilities,
    );
  }

  /// The binary the container image ships, unless an absolute path was pinned.
  String get _containerExecutable => executable.contains('/') ? executable : containerCodexExecutable;

  /// Where the harness's own process runs.
  ///
  /// A restricted container deliberately mounts no workspace, so an unmapped
  /// default cwd is the expected state, not an error: it resolves to the
  /// profile's own working directory rather than leaking a host path into the
  /// container.
  String _resolveDefaultWorkingDirectory() {
    final container = containerManager;
    if (container == null) return cwd;
    return container.containerPathForHostPath(cwd) ?? container.workingDir;
  }

  /// Translates a directory a turn explicitly asked for, refusing an unmounted
  /// one rather than silently running somewhere else.
  String _resolveRequestedWorkingDirectory(String hostDirectory) {
    final container = containerManager;
    if (container == null) return hostDirectory;
    final translated = container.containerPathForHostPath(hostDirectory);
    if (translated == null) {
      throw StateError('Requested working directory is not mounted in the container: $hostDirectory');
    }
    return translated;
  }

  @override
  Future<TurnResult> turn({
    required String sessionId,
    required List<Map<String, dynamic>> messages,
    required String systemPrompt,
    String? agentId,
    Map<String, dynamic>? mcpServers,
    String? providerSessionId,
    bool requestProviderSessionResume = false,
    String? directory,
    String? model,
    String? effort,
    int? maxTurns,
    Map<String, dynamic>? outputSchema,
  }) async {
    AgentHarness.requireStructuredOutputSupport(this, outputSchema);
    if (currentState == WorkerState.stopped) {
      await start();
    }
    while (currentState == WorkerState.crashed) {
      await recoverFromCrash(() async {
        try {
          await _restartAfterCrash();
        } catch (_) {
          if (currentState != WorkerState.crashed) {
            rethrow; // Unexpected restart failure — surface to caller.
          }
          // Still crashed after restart attempt — loop will retry.
        }
      });
    }
    if ((providerSessionId != null || requestProviderSessionResume) && !supportsProviderSessionResume) {
      throw const UnsupportedHarnessCapabilityException(
        provider: 'CodexHarness (non-durable CODEX_HOME)',
        capability: AgentHarness.providerSessionResumeCapability,
      );
    }
    if (currentState != WorkerState.idle) {
      throw StateError('CodexHarness is not idle (state: $currentState)');
    }
    if (currentProcess == null) {
      throw StateError('CodexHarness has not completed startup');
    }
    if (messages.isEmpty) {
      throw StateError('CodexHarness requires at least one message');
    }

    currentState = WorkerState.busy;
    _activeSessionId = sessionId;
    _activeAgentId = agentId;
    _activeThreadId = null;
    _activeTurnId = null;
    final stopwatch = Stopwatch();
    final effectiveTimeout = effectiveTurnTimeout;
    final deadline = effectiveTimeout > Duration.zero ? DateTime.now().add(effectiveTimeout) : null;

    try {
      final scopedInstructions = systemPrompt.trim().isEmpty
          ? _userInputGuidance
          : '$systemPrompt\n\n$_userInputGuidance';
      final durable = providerSessionId != null || requestProviderSessionResume;
      var thread = _threads[sessionId];
      thread = providerSessionId != null && thread?.threadId != providerSessionId ? null : thread;
      // An ephemeral thread has no rollout, so a turn that must be resumable later needs a durable one.
      thread = durable && thread?.durable == false ? null : thread;
      if (providerSessionId == null && thread != null && thread.instructions != scopedInstructions) {
        _threads.remove(sessionId);
        thread = null;
      }
      final threadId =
          thread?.threadId ??
          await _withinTurnDeadline(
            _openThread(sessionId, scopedInstructions, providerSessionId, durable: durable),
            deadline,
            onTimeout: () => _stopAfterTurnTimeout<String>(effectiveTimeout),
          );
      _activeThreadId = threadId;
      if (durable) _activeProviderSessionId = threadId;
      if (activeTurnContext?.verifyBeforeDispatch case final verify?) await verify();
      if (currentState != WorkerState.busy || isStopping || currentProcess == null) {
        throw StateError('Codex stopped before turn/start');
      }

      final inputPath = switch ((thread, providerSessionId)) {
        (null, null) => ProviderTurnInput.fresh,
        (null, _) => ProviderTurnInput.resumed,
        _ => ProviderTurnInput.live,
      };
      final payload = adapter.buildTurnRequest(
        message: stringifyMessageContent(messages.last['content']),
        systemPrompt: systemPrompt.trim().isEmpty ? null : systemPrompt,
        threadId: threadId,
        history: inputPath == ProviderTurnInput.fresh && messages.length > 1
            ? messages.sublist(0, messages.length - 1)
            : null,
        admittedHistory: messages.last.containsKey(admittedRequestIdKey),
        onReplayPrepared: (complete) {
          _providerInput = complete ? inputPath : ProviderTurnInput.partial;
        },
        settings: CodexSettings.buildDynamicSettings(
          model: model ?? harnessConfig.model,
          effort: effort ?? harnessConfig.effort,
          cwd: directory == null || directory.trim().isEmpty ? null : _resolveRequestedWorkingDirectory(directory),
          sandbox: _effectiveSandbox,
          approval: _stringProviderOption('approval'),
          writableRoots: _providerWritableRoots(),
        ),
        outputSchema: outputSchema,
        images: turnImageInput(messages.last['images']),
      );
      payload['id'] = _turnRequestId = ++_nextRequestId;
      final params = payload['params'] as Map<String, dynamic>?;
      final sandboxPolicy = params?['sandboxPolicy'] as Map<String, dynamic>?;
      _log.info(
        'Turn start: session=$sessionId, thread=$threadId, '
        'model=${model ?? harnessConfig.model}, '
        'sandbox=${sandboxPolicy?['type'] ?? 'not-set'}',
      );
      stopwatch.start();
      emitEvent(ProviderContextStartedEvent(_providerInput == ProviderTurnInput.live));
      // Until dispatch, thread/start or thread/resume owns the only pending
      // reply. Completing an unobserved turn future would leak the same error.
      _turnCompleter = Completer<TurnResult>();
      _writeLine(payload);

      final result = await _withinTurnDeadline(
        _turnCompleter!.future,
        deadline,
        onTimeout: () => _stopAfterTurnTimeout<TurnResult>(effectiveTimeout),
      );
      if (stopwatch.isRunning) {
        stopwatch.stop();
      }
      _log.info('Turn finished in ${stopwatch.elapsedMilliseconds}ms');
      if (currentState != WorkerState.stopped && currentState != WorkerState.crashed) {
        crashCount = 0;
        currentState = WorkerState.idle;
      }
      return result;
    } catch (_) {
      // Turn failed — restore idle state (unless stopping/crashed) and bubble the original error.
      if (stopwatch.isRunning) {
        stopwatch.stop();
      }
      if (currentState != WorkerState.stopped && currentState != WorkerState.crashed) {
        currentState = WorkerState.idle;
      }
      rethrow;
    } finally {
      for (final requestId in _pendingOperatorApprovals.keys.toList(growable: false)) {
        _declineOperatorApproval(requestId, expired: false);
      }
      _agentMessageDeltaIds.clear();
      _reportedQuestionItems.clear();
      _setupRequest = null;
      _turnCompleter = null;
      _activeSessionId = null;
      _activeAgentId = null;
      _activeProviderSessionId = null;
      _activeThreadId = null;
      if (_threads[sessionId] case final thread? when _activeTurnId != null) thread.previousTurn = _activeTurnId;
      _activeTurnId = null;
      _turnRequestId = null;
      _children.clear();
      _heldRoot = null;
    }
  }

  Future<T> _stopAfterTurnTimeout<T>(Duration effectiveTimeout) {
    _log.warning('Turn timeout exceeded, stopping Codex...');
    _setupRequest = null;
    _turnCompleter = null;
    return stop().then<T>((_) => throw TimeoutException('Codex turn exceeded $effectiveTimeout'));
  }

  @override
  Future<void> resetSessionContinuity(String sessionId) async {
    _threads.remove(sessionId);
  }

  @override
  Future<void> stop() => stopLifecycle(_stopInternal);

  Future<void> _stopInternal() async {
    final process = currentProcess;
    final wasBusy = currentState == WorkerState.busy;
    ProcessTerminationResult? cancellationResult;
    if (wasBusy) {
      cancellationResult = await requestCancellation();
      await delayFactory(const Duration(milliseconds: 50));
    }

    currentState = WorkerState.stopped;
    _threads.clear();
    _completePendingWithError(StateError('CodexHarness stopped'));

    if (cancellationResult != null && !platformCapabilities.posixSignalsAvailable) {
      await cancelTrackedSubscriptions();
    } else {
      await shutdownCurrentProcess(
        initialTerminationAccepted: cancellationResult?.initialTerminationAccepted,
        process: process,
      );
    }

    await _cleanupEnvironment();
  }

  Future<void> _spawnProcess() async {
    // The sandbox is not a spawn argument: `thread/start.sandbox` is what
    // Codex applies (see [_effectiveSandbox]).
    final args = ['app-server', '-c', 'tools.experimental_request_user_input.enabled=false'];
    final container = containerManager;
    final workingDirectory = _resolveDefaultWorkingDirectory();
    final Process process;
    if (container == null) {
      process = await processFactory(
        executable,
        args,
        workingDirectory: workingDirectory,
        environment: <String, String>{...environment, ...?_environment?.environmentOverrides()},
        includeParentEnvironment: false,
      );
    } else {
      // Only sanitized request extras and the generated home cross the boundary.
      process = await container.exec(
        [_containerExecutable, ...args],
        workingDirectory: workingDirectory,
        env: {...containerEnvironment, ...?_environment?.environmentOverrides()},
      );
    }

    _log.info('Codex process spawned (pid: ${process.pid}, cwd: $workingDirectory)');
    attachProcess(process, dropEmptyStdoutLines: true);
    if (isStopping) throw StateError('CodexHarness stopped during startup');
  }

  Future<void> _restartAfterCrash() async {
    await cancelTrackedSubscriptions();
    _threads.clear();
    try {
      // Same path as a cold start, so a restart re-verifies the container and
      // rebuilds its auth-clean home instead of respawning against whatever
      // state the crashed process left behind.
      await _cleanupEnvironment();
      await _prepareEnvironment();
      await _environment!.setup();
      await _spawnProcess();
      await _initialize();
      await _configureSkillRoots();
      currentState = WorkerState.idle;
    } catch (_) {
      await shutdownCurrentProcess();
      currentState = WorkerState.crashed;
      rethrow;
    }
  }

  Future<void> _cleanupStartupFailure() async {
    currentState = WorkerState.stopped;
    _threads.clear();
    _completePendingWithError(StateError('CodexHarness startup failed'));

    await shutdownCurrentProcess();

    await _cleanupEnvironment();
  }

  Future<void> _cleanupEnvironment() async {
    final environment = _environment;
    _environment = null;
    if (environment == null) {
      return;
    }
    await environment.cleanup();
  }

  Future<void> _initialize() async {
    await _setupCall(
      (id) => adapter.buildInitializeRequest(
        id: id,
        params: CodexSettings.initializeCapabilities(_stringProviderOption('approval')),
      ),
    );
    _writeLine(adapter.buildInitializedNotification());
  }

  Future<void> _configureSkillRoots() async {
    final workspace = skillWorkspaceDir;
    if (workspace == null) return;
    final hostRoot = p.join(workspace, '.agents', 'skills');
    final container = containerManager;
    final root = container == null
        ? hostRoot
        : container.containerPathForHostPath(hostRoot) ??
              (throw StateError('Configured agent skill root is not mounted in the container: $hostRoot'));
    await _setupCall(
      (id) => {
        'id': id,
        'method': 'skills/extraRoots/set',
        'params': {
          'extraRoots': [root],
        },
      },
    );
  }

  /// Thread setup already runs under the caller's turn deadline.
  Future<Map<String, dynamic>> _setupCall(Map<String, dynamic> Function(int id) build, {bool inTurn = false}) async {
    final id = ++_nextRequestId;
    final request = build(id);
    final method = request['method'] as String;
    final completer = Completer<Map<String, dynamic>>();
    _setupRequest = (id: id, method: method, completer: completer);
    _writeLine(request);
    try {
      return await (inTurn ? completer.future : awaitStartup(completer.future, _initializeTimeout));
    } on TimeoutException {
      throw StateError('Codex $method timed out after ${_initializeTimeout.inSeconds}s');
    } finally {
      if (_setupRequest?.id == id) _setupRequest = null;
    }
  }

  List<String> _providerWritableRoots() {
    final container = containerManager;
    if (container == null) return declaredWritableRoots;
    return [
      for (final root in declaredWritableRoots)
        container.containerPathForHostPath(root) ??
            (throw StateError('Declared writable root is not mounted in the container: $root')),
    ];
  }

  /// Opens a thread that writes no rollout unless [durable]: Codex lists every
  /// rollout in `CODEX_HOME` as a user session, and DartClaw resumes only the
  /// threads a turn asked to keep.
  Future<String> _openThread(
    String sessionId,
    String? developerInstructions,
    String? providerSessionId, {
    required bool durable,
  }) async {
    final method = providerSessionId == null ? 'thread/start' : 'thread/resume';
    final result = await _setupCall((id) {
      if (providerSessionId != null) return adapter.buildThreadResumeRequest(id: id, threadId: providerSessionId);
      final params = <String, dynamic>{'thread_id': '$sessionId-thread-$id', if (!durable) 'ephemeral': true};
      if (developerInstructions != null) params['developerInstructions'] = developerInstructions;
      final sandbox = _effectiveSandbox;
      if (sandbox != null) params['sandbox'] = sandbox;
      final approval = _stringProviderOption('approval');
      // Let Codex reject unknown values instead of applying its default.
      if (approval != null) params['approvalPolicy'] = CodexSettings.translateApproval(approval) ?? approval;
      return adapter.buildThreadStartRequest(id: id, params: params);
    }, inTurn: true);
    // Codex v0.118.0 may wrap the result in a ClientResponse envelope.
    final thread = mapValue(result['thread']) ?? mapValue(mapValue(result['response'])?['thread']);
    final threadId = result['thread_id'] ?? result['id'] ?? thread?['id'];
    if (threadId is! String || threadId.isEmpty) {
      throw StateError('Codex $method response missing thread_id, id, or thread.id');
    }
    if (providerSessionId != null && threadId != providerSessionId) {
      throw StateError('Codex thread/resume returned $threadId, requested $providerSessionId');
    }
    _threads[sessionId] = _CodexThread(threadId, developerInstructions, durable);
    return threadId;
  }

  @override
  void handleProcessStdoutLine(String line) {
    final decoded = decodeJsonObject(line);
    final previous = _children.length;
    _handlePendingResponse(decoded);
    final accepted = _acceptNotification(decoded);
    // Parsing the root completion settles all cumulative usage. A child
    // can still be spending tokens after the root's final answer.
    if (_heldRoot case (final root, final frame, final error) when previous != _children.length) {
      emitEvent(BackgroundTasksOutstandingEvent(count: _children.length));
      if (_children.isEmpty) {
        _heldRoot = null;
        _dispatchLine(root, frame, childError: error);
        return;
      }
    }
    if (!accepted) return;
    if (_children.isNotEmpty && decoded?['method'] == 'turn/completed') {
      final turn = mapValue(mapValue(decoded?['params'])?['turn']);
      if (turn?['error'] == null && (turn?['status'] == 'completed' || turn?['status'] == null)) {
        _heldRoot = (line, decoded, null);
        emitEvent(BackgroundTasksOutstandingEvent(count: _children.length));
        for (final entry in _children.entries) {
          _readChild(entry.key, entry.value);
        }
        return;
      }
    }
    _dispatchLine(line, decoded);
  }

  void _dispatchLine(String line, Map<String, dynamic>? decoded, {String? childError}) {
    late final params = mapValue(decoded?['params']);
    if (decoded?['method'] == 'thread/tokenUsage/updated' && _isActiveRoot(params)) {
      emitEvent(switch (params?['tokenUsage']) {
        {'last': {'inputTokens': final int used}, 'modelContextWindow': final int window} => ContextReadingBridgeEvent(
          used,
          window,
        ),
        _ => ContextReadingBridgeEvent(null, null),
      });
    }
    _recordUserInputQuestion(decoded);
    _emitCompletedAgentMessageFallback(decoded);

    final message = adapter.parseLine(line);
    if (message == null) {
      return;
    }

    switch (message) {
      case proto.TextDelta(:final text):
        emitEvent(DeltaEvent(text));

      case proto.ToolUse(:final name, :final id, :final input):
        _log.fine('Tool use: $name (id=$id)');
        emitEvent(ToolUseEvent(toolName: name, toolId: id, input: input));

      case proto.ToolResultMessage(:final toolId, :final output, :final isError):
        // A failed tool call (a test run before its fix, say) is routine agent work, not an operator concern.
        if (isError) _log.fine('Tool error (id=$toolId)');
        emitEvent(ToolResultEvent(toolId: toolId, output: output, isError: isError));

      case proto.ProgressMessage(:final text, :final kind):
        if (kind == 'provider_setup_warning') {
          _log.warning('Provider setup warning');
        }
        emitEvent(ProviderProgressBridgeEvent(kind: kind, text: text));

      case proto.SessionMetadataUpdate():
      case proto.BackgroundTasksChanged():
        break;

      case proto.ProtocolDiagnostic(:final method, :final updateType):
        if (method == 'mcpServer/startupStatus/updated' && updateType == 'failed') {
          _log.warning('MCP server startup failed');
        }

      case proto.ControlRequest(:final requestId, :final subtype, :final data):
        _log.fine('Control request: $subtype (id=$requestId)');
        final owner = _turnCompleter;
        final thread = stringValue(params?['threadId']);
        final turn = stringValue(params?['turnId']);
        // Only the two legacy approval methods omit both IDs.
        final legacy = decoded?['method'] == 'control/approval' || decoded?['method'] == 'approval/request';
        bool owns() =>
            owner == _turnCompleter &&
            (legacy && thread == null && turn == null || thread != null && turn != null) &&
            _ownsTurn(thread, turn);
        if (subtype == 'approval' && !owns()) {
          _tryWriteApprovalResponse(requestId, allow: false, reason: 'Inactive Codex turn');
          return;
        }
        unawaited(_dispatchControlRequest(requestId, subtype, data, owns));

      case proto.TurnComplete(
        :final stopReason,
        :final finalText,
        :final inputTokens,
        :final outputTokens,
        :final cacheReadTokens,
        :final cacheWriteTokens,
      ):
        _log.info(
          'Turn complete: reason=$stopReason, '
          'tokens(in=${inputTokens ?? 0}, out=${outputTokens ?? 0}, '
          'cacheR=${cacheReadTokens ?? 0}, cacheW=${cacheWriteTokens ?? 0})',
        );
        final completer = _turnCompleter;
        if (completer != null && !completer.isCompleted) {
          // Codex reports no usage alongside a failure, so the error arm leaves
          // the token counts at zero rather than attributing stale ones.
          completer.complete(
            stopReason == 'error'
                ? TurnResult(
                    stopReason: stopReason,
                    error: _extractTurnFailedError(line),
                    providerSessionId: _activeProviderSessionId,
                  )
                : TurnResult(
                    stopReason: childError == null ? stopReason ?? 'completed' : 'error',
                    error: childError,
                    finalText: childError == null ? finalText : null,
                    providerSessionId: _activeProviderSessionId,
                    providerInput: _providerInput,
                    inputTokens: inputTokens ?? 0,
                    outputTokens: outputTokens ?? 0,
                    cacheReadTokens: cacheReadTokens ?? 0,
                    cacheWriteTokens: cacheWriteTokens ?? 0,
                    tokenUsageComplete:
                        inputTokens != null && outputTokens != null && _children.isEmpty && childError == null,
                  ),
          );
        }

      case proto.SystemInit(:final contextWindow):
        _log.info('System init: contextWindow=$contextWindow');
        if (contextWindow != null) {
          emitEvent(SystemInitEvent(contextWindow: contextWindow));
        }

      case proto.CompactBoundary():
        // CompactBoundary is a Claude Code-specific wire format. Codex
        // compaction is handled via CodexProtocolAdapter. No-op here.
        break;

      case proto.CompactionStarted(:final id):
        if (id != null && _isActiveRoot(params)) {
          emitEvent(CompactionStartingBridgeEvent(id: id));
        }

      case proto.CompactionCompleted(:final id):
        if (id != null && _isActiveRoot(params)) {
          emitEvent(CompactionCompletedBridgeEvent(id: id));
        }
    }
  }

  bool _isActiveRoot(Map<String, dynamic>? params) =>
      _turnCompleter?.isCompleted == false &&
      _activeThreadId != null &&
      params?['threadId'] == _activeThreadId &&
      _activeTurnId != null &&
      params?['turnId'] == _activeTurnId;

  bool _ownsTurn(String? thread, String? turn) {
    if (_turnCompleter?.isCompleted != false || _activeThreadId == null) return false;
    if (thread == null || thread == _activeThreadId) return turn == null || turn == _activeTurnId;
    return turn != null && _children[thread]?.turn == turn;
  }

  void _readChild(String thread, _CodexChild child) {
    final id = child.readId = ++_nextRequestId;
    _log.info('Holding Codex root for child $thread (active=${child.active}, thread/read id=$id)');
    _writeLine({
      'id': id,
      'method': 'thread/read',
      'params': {'threadId': thread, 'includeTurns': false},
    });
  }

  void _reconcileChild(int id, Map<String, dynamic>? result, {required bool failed}) {
    if (_heldRoot case (final root, final frame, final error) when _turnCompleter?.isCompleted == false) {
      final pending = _children.entries.where((entry) => entry.value.readId == id).firstOrNull;
      if (pending == null) return;
      final MapEntry(key: name, value: child) = pending;
      child.readId = null;
      final thread = mapValue(result?['thread']) ?? mapValue(mapValue(result?['response'])?['thread']);
      if (!failed && thread?['id'] != name) return;
      final status = stringValue(mapValue(thread?['status'])?['type']);
      _log.info('Codex child $name thread/read id=$id: ${failed ? 'failed' : status}');
      if (failed) {
        if (child.active != false) return;
      } else {
        if (status == 'active') child.active = true;
        if (child.active == null || (status != 'idle' && status != 'notLoaded')) return;
      }
      _children.remove(name);
      final reason = failed ? 'thread/read failed after inactivity' : 'is $status without a terminal turn event';
      _heldRoot = (root, frame, error ?? 'Codex child $name $reason');
    }
  }

  // A child can report an interaction with its parent. The root must never wait for itself.
  _CodexChild? _registerChild(String id) => id == _activeThreadId ? null : _children.putIfAbsent(id, _CodexChild.new);

  bool _acceptNotification(Map<String, dynamic>? decoded) {
    final method = stringValue(decoded?['method']);
    if (method == null || decoded?['id'] != null) return true;
    final params = mapValue(decoded?['params']);
    final thread = stringValue(params?['threadId']);
    final turn = stringValue(params?['turnId']) ?? stringValue(mapValue(params?['turn'])?['id']);
    if (method == 'thread/started') {
      final child = mapValue(params?['thread']);
      if (_activeTurnId != null && child != null) {
        final parent = child['parentThreadId'];
        final id = stringValue(child['id']);
        if (id != null && (parent == _activeThreadId || _children.containsKey(parent))) {
          _registerChild(id);
        }
      }
      return false;
    }
    if (method == 'thread/status/changed' || method == 'thread/closed') {
      final child = _children[thread];
      if (thread == null || child == null) return false;
      final status = method == 'thread/closed' ? 'notLoaded' : stringValue(mapValue(params?['status'])?['type']);
      if (status == 'active') {
        child.active = true;
        child.readId = null;
      } else if (child.active == true && (status == 'idle' || status == 'notLoaded')) {
        child.active = false;
        if (_heldRoot != null) _readChild(thread, child);
      }
      return false;
    }
    if (!_turnResponseNotificationMethods.contains(method) && !method.startsWith('item/')) return true;
    if (_turnCompleter?.isCompleted != false || _activeThreadId == null) return false;
    if (thread != null && thread != _activeThreadId) {
      final child = _children[thread];
      if (child == null) return false;
      if (method == 'turn/started' &&
          turn != null &&
          child.turn != turn &&
          (child.turn == null || child.awaitingResume)) {
        child.turn = turn;
        child.awaitingResume = false;
        child.active = true;
        child.readId = null;
      }
      final terminal = method == 'turn/completed' || method == 'turn/failed';
      if (child.turn == null && turn != null && (terminal || method == 'thread/tokenUsage/updated')) {
        // A missed start leaves the turn unbound. Its traffic warrants a fresh
        // status check, never approval authority or a successful handback.
        // A terminal following idle confirms the same inactivity. Replacing
        // that read would discard its reply even if the next one never arrives.
        final needsRead = terminal ? child.active != false || child.readId == null : child.active != true;
        if (!terminal || child.active == null) child.active = true;
        if (_heldRoot != null && needsRead) _readChild(thread, child);
        return false;
      }
      if (!_ownsTurn(thread, turn)) return false;
      if (terminal) _children.remove(thread);
      // Only a root can answer. Owned children share the guard and budget.
      if (method == 'thread/tokenUsage/updated') return true;
      if (method != 'item/started' && method != 'item/completed') return false;
      if (mapValue(params?['item'])?['type'] case 'agentMessage' || 'agent_message' || 'contextCompaction') {
        return false;
      }
    } else {
      if (method == 'turn/started') {
        if (turn != null && turn == _threads[_activeSessionId]?.previousTurn) return false;
        _activeTurnId ??= turn;
      }
      if (!_ownsTurn(thread, turn)) return false;
    }
    final item = mapValue(params?['item']);
    if (item case {'type': 'subAgentActivity', 'agentThreadId': final String id, 'kind': final kind}) {
      if (kind == 'started' || kind == 'interacted') {
        final child = _registerChild(id);
        // The same interaction can be announced by item/started and item/completed.
        if (kind == 'interacted' && child != null && child.interactions.add(stringValue(item['id']))) {
          child.awaitingResume = child.turn != null;
        }
      } else if (kind == 'completed' || kind == 'interrupted') {
        // Parent activity has no child turn ID. After an interaction it may
        // describe the previous turn while the resumed one is still running.
        final child = _children[id];
        if (child != null && (child.interactions.isEmpty || child.turn == null)) _children.remove(id);
      }
    }
    return true;
  }

  void _recordUserInputQuestion(Map<String, dynamic>? decoded) {
    final method = stringValue(decoded?['method']);
    final params = mapValue(decoded?['params']);
    final isRequest = method == 'item/tool/requestUserInput';
    final item = isRequest ? params : mapValue(params?['item']);
    final isMessage =
        (method == 'item/started' || method == 'item/completed') &&
        (stringValue(item?['type']) == 'agentMessage' || stringValue(item?['type']) == 'agent_message');
    final isSummary = method == 'turn/completed';
    if (!isRequest && !isMessage && !isSummary) return;

    final threadId = stringValue(params?['threadId']);
    final turnId = stringValue(params?['turnId']) ?? stringValue(mapValue(params?['turn'])?['id']);
    if (threadId == null || turnId == null || threadId != _activeThreadId || !_ownsTurn(threadId, turnId)) return;

    final items = isSummary ? listValue(mapValue(params?['turn'])?['items']) : null;
    if (isSummary) {
      if (items == null) return;
      for (final raw in items) {
        final summaryItem = mapValue(raw);
        final type = stringValue(summaryItem?['type']);
        if (type == 'agentMessage' || type == 'agent_message') {
          _reportQuestionItem(summaryItem, threadId, turnId);
        }
      }
      return;
    }
    _reportQuestionItem(item, threadId, turnId, itemId: isRequest ? stringValue(params?['itemId']) : null);
  }

  void _reportQuestionItem(Map<String, dynamic>? item, String threadId, String turnId, {String? itemId}) {
    final rawQuestions = item?['questions'];
    if (rawQuestions == null) return;
    final id = itemId ?? stringValue(item?['id']);
    final source = 'thread=${jsonEncode(threadId)} turn=${jsonEncode(turnId)} item=${jsonEncode(id ?? 'unknown')}';
    if (id != null && _reportedQuestionItems.contains(id)) return;

    final questions = <Map<String, dynamic>>[];
    if (rawQuestions is List && rawQuestions.isNotEmpty) {
      for (final raw in rawQuestions) {
        final question = mapValue(raw);
        final title = question?['title'];
        final options = question?['options'];
        if (title is! String ||
            title.trim().isEmpty ||
            options is! List ||
            !options.every((option) => option is String && option.trim().isNotEmpty)) {
          questions.clear();
          break;
        }
        questions.add({'title': title, 'options': options});
      }
    }
    if (questions.isEmpty) {
      _log.warning('Malformed Codex user input: $source; invalid questions metadata');
      return;
    }
    if (id != null) _reportedQuestionItems.add(id);
    _log.warning(
      'Unsupported Codex user input: $source questions=${jsonEncode(questions)}. '
      'No answer was supplied through DartClaw.',
    );
  }

  @override
  void handleProcessStderrLine(String line) {
    _log.fine('stderr: $line');
    _stderrTail.addLast(line);
    if (_stderrTail.length > _stderrTailLines) _stderrTail.removeFirst();
  }

  @override
  void handleUnexpectedProcessExit(int exitCode) {
    if (isStopping || currentState == WorkerState.stopped && _setupRequest == null) {
      return;
    }
    _log.warning(
      _stderrTail.isEmpty
          ? 'Codex process exited unexpectedly with code $exitCode'
          : 'Codex process exited unexpectedly with code $exitCode; last stderr lines:\n${_stderrTail.join('\n')}',
    );
    _stderrTail.clear();
    _threads.clear();
    currentState = WorkerState.crashed;
    crashCount++;
    _completePendingWithError(streamFailure ?? StateError('Codex process exited with code $exitCode'));
  }

  void _emitCompletedAgentMessageFallback(Map<String, dynamic>? decoded) {
    if (decoded == null) {
      return;
    }

    final method = stringValue(decoded['method']);
    final params = mapValue(decoded['params']);
    if (method == 'item/agentMessage/delta') {
      final itemId = stringValue(params?['itemId']);
      if (itemId != null && itemId.isNotEmpty) {
        _agentMessageDeltaIds.add(itemId);
      }
      return;
    }

    if (method != 'item/completed') {
      return;
    }

    final item = mapValue(params?['item']);
    final itemType = stringValue(item?['type']);
    if (item == null || (itemType != 'agentMessage' && itemType != 'agent_message')) {
      return;
    }

    final itemId = stringValue(item['id']);
    if (itemId != null && _agentMessageDeltaIds.contains(itemId)) {
      return;
    }

    final text = stringValue(item['text']) ?? stringValue(item['delta']);
    if (text == null || text.isEmpty) {
      return;
    }
    emitEvent(DeltaEvent(text));
  }

  Future<void> _dispatchControlRequest(
    String requestId,
    String subtype,
    Map<String, dynamic> data,
    bool Function() owns,
  ) async {
    if (subtype == 'unsupported_user_input_request') {
      _tryWriteApprovalResponse(requestId, allow: false, reason: 'Unsupported Codex request');
      return;
    }
    if (subtype == 'unsupported_elicitation' ||
        subtype == 'unsupported_permission_request' ||
        subtype == 'unsupported_command_request' ||
        subtype == 'unsupported_server_request') {
      if (subtype == 'unsupported_command_request') {
        _log.warning('Declining unsupported Codex command request: ${data['dartclawUnsupportedReasons']}');
      }
      emitEvent(ToolApprovalWaitEvent(requestId: requestId, toolName: subtype));
      if (_tryWriteApprovalResponse(requestId, allow: false, reason: 'Unsupported Codex request')) {
        emitEvent(ToolApprovalResolvedEvent(requestId: requestId));
      }
      return;
    }
    if (subtype != 'approval') {
      _log.fine('Ignoring unsupported Codex control request subtype: $subtype');
      return;
    }

    try {
      await _handleApprovalRequest(requestId, data, owns);
    } catch (error, stackTrace) {
      _log.severe('Failed to handle Codex approval request $requestId: $error', error, stackTrace);
      if (_tryWriteApprovalResponse(requestId, allow: false, reason: 'Approval handler error: $error')) {
        emitEvent(ToolApprovalResolvedEvent(requestId: requestId));
      }
    }
  }

  Future<void> _handleApprovalRequest(String requestId, Map<String, dynamic> data, bool Function() owns) async {
    final rawToolName = data['tool_name'] as String? ?? '';
    final operatorActionable =
        (activeTurnContext?.allowOperatorApproval ?? false) && _stringProviderOption('approval') == 'on-request';
    if (!operatorActionable) {
      emitEvent(ToolApprovalWaitEvent(requestId: requestId, toolName: rawToolName));
    }
    final providerToolInput = Map<String, dynamic>.from(mapValue(data['tool_input']) ?? const <String, dynamic>{});
    final evaluations = rawToolName == 'file_change'
        ? _fileChangeGuardEvaluations(providerToolInput)
        : [_guardEvaluation(rawToolName, providerToolInput)];
    if (evaluations == null || evaluations.isEmpty) {
      if (_tryWriteApprovalResponse(requestId, allow: false, reason: 'File change context is incomplete')) {
        emitEvent(ToolApprovalResolvedEvent(requestId: requestId));
      }
      return;
    }

    final chain = guardChain;
    if (chain != null) {
      try {
        for (final evaluation in evaluations) {
          final verdict = await chain.evaluateBeforeToolCall(
            evaluation.$1,
            evaluation.$2,
            sessionId: _activeSessionId,
            agentId: _activeAgentId,
            rawProviderToolName: rawToolName,
          );
          if (!owns()) {
            _tryWriteApprovalResponse(requestId, allow: false, reason: 'Inactive Codex turn');
            emitEvent(ToolApprovalResolvedEvent(requestId: requestId, approved: false));
            return;
          }
          if (verdict.isBlock) {
            if (_tryWriteApprovalResponse(requestId, allow: false, reason: verdict.message)) {
              emitEvent(ToolApprovalResolvedEvent(requestId: requestId));
            }
            return;
          }
        }
      } catch (error, stackTrace) {
        _log.severe('GuardChain evaluation failed for Codex approval $requestId: $error', error, stackTrace);
        if (_tryWriteApprovalResponse(requestId, allow: false, reason: 'Guard evaluation failed: $error')) {
          emitEvent(ToolApprovalResolvedEvent(requestId: requestId));
        }
        return;
      }
    }

    if (operatorActionable) {
      final context = activeTurnContext!;
      if (_pendingOperatorApprovals.containsKey(requestId)) {
        _tryWriteApprovalResponse(requestId, allow: false, reason: 'Duplicate approval request');
        return;
      }
      final expiresAt = DateTime.now().toUtc().add(const Duration(minutes: 5));
      final timer = Timer(expiresAt.difference(DateTime.now().toUtc()), () {
        _declineOperatorApproval(requestId, expired: true);
      });
      _pendingOperatorApprovals[requestId] = (turnId: context.turnId, timer: timer, owns: owns);
      emitEvent(
        ToolApprovalWaitEvent(
          requestId: requestId,
          toolName: rawToolName,
          input: providerToolInput,
          operatorActionable: true,
          expiresAt: expiresAt,
        ),
      );
      return;
    }

    if (_tryWriteApprovalResponse(requestId, allow: true)) {
      emitEvent(ToolApprovalResolvedEvent(requestId: requestId));
    }
  }

  @override
  bool canResolveToolApproval({required String turnId, required String requestId}) {
    final pending = _pendingOperatorApprovals[requestId];
    return pending != null && pending.turnId == turnId && activeTurnContext?.turnId == turnId && pending.owns();
  }

  @override
  Future<void> resolveToolApproval({required String turnId, required String requestId, required bool approved}) async {
    final pending = _pendingOperatorApprovals[requestId];
    if (pending == null || !canResolveToolApproval(turnId: turnId, requestId: requestId)) {
      throw StateError('Approval request is not owned by the active Codex turn');
    }
    _pendingOperatorApprovals.remove(requestId);
    pending.timer.cancel();
    if (!_tryWriteApprovalResponse(requestId, allow: approved, reason: approved ? null : 'Rejected by operator')) {
      throw StateError('Codex approval response could not be written');
    }
    emitEvent(ToolApprovalResolvedEvent(requestId: requestId, approved: approved));
  }

  void _declineOperatorApproval(String requestId, {required bool expired}) {
    final pending = _pendingOperatorApprovals.remove(requestId);
    if (pending == null) return;
    pending.timer.cancel();
    _tryWriteApprovalResponse(
      requestId,
      allow: false,
      reason: expired ? 'Approval request expired' : 'Approval request closed with the turn',
    );
    emitEvent(ToolApprovalResolvedEvent(requestId: requestId, approved: false, expired: expired));
  }

  (String, Map<String, dynamic>) _guardEvaluation(String rawToolName, Map<String, dynamic> providerToolInput) {
    final canonicalTool = adapter.mapToolName(
      rawToolName,
      mcpServer: stringValue(providerToolInput['server']),
      mcpTool: stringValue(providerToolInput['tool']),
    );
    final semanticMcpArguments = rawToolName == 'mcp_tool_call' && canonicalTool != CanonicalTool.mcpCall
        ? mapValue(providerToolInput['arguments'])
        : null;
    final guardToolInput = _prepareGuardToolInput(rawToolName, semanticMcpArguments ?? providerToolInput);
    final guardToolName = canonicalTool?.stableName ?? 'codex:$rawToolName';
    if (canonicalTool == null) {
      _log.warning('Falling back to unmapped Codex tool name: $rawToolName -> $guardToolName');
    }
    return (guardToolName, guardToolInput);
  }

  List<(String, Map<String, dynamic>)>? _fileChangeGuardEvaluations(Map<String, dynamic> providerToolInput) {
    if (stringValue(providerToolInput['grantRoot']) case final grantRoot? when grantRoot.isNotEmpty) {
      return null;
    }
    final rawChanges = providerToolInput['changes'];
    final changes = rawChanges is List
        ? rawChanges.map(mapValue).whereType<Map<String, dynamic>>().toList()
        : [providerToolInput];
    if (changes.isEmpty || (rawChanges is List && changes.length != rawChanges.length)) {
      return null;
    }

    final evaluations = <(String, Map<String, dynamic>)>[];
    for (final change in changes) {
      final kind = codexFileChangeKind(change['kind']);
      final path = stringValue(change['path']);
      final movePath = stringValue(mapValue(change['kind'])?['move_path']);
      final canonicalTool = switch (kind) {
        'add' || 'create' => CanonicalTool.fileWrite,
        'modify' || 'update' => CanonicalTool.fileEdit,
        _ => null,
      };
      if (canonicalTool == null || path == null || path.isEmpty || (movePath != null && movePath.isNotEmpty)) {
        return null;
      }
      final input = Map<String, dynamic>.from(change)..['kind'] = kind;
      evaluations.add((canonicalTool.stableName, _prepareGuardToolInput('file_change', input)));
    }
    return evaluations;
  }

  void _handlePendingResponse(Map<String, dynamic>? decoded) {
    if (decoded == null || decoded.containsKey('method')) return;
    final id = decoded['id'];
    final result = mapValue(decoded['result']);
    final error = decoded['error'];
    if (id is int && _heldRoot != null) _reconcileChild(id, result, failed: error != null);
    if (id != null && id == _turnRequestId && _turnCompleter?.isCompleted == false) {
      _turnRequestId = null;
      if (error != null) {
        _turnCompleter!.complete(
          TurnResult(
            stopReason: 'error',
            error: 'Codex turn/start failed: $error',
            providerSessionId: _activeProviderSessionId,
          ),
        );
      } else {
        // An id-correlated reply outranks an unsolicited start on a reused thread.
        _activeTurnId = stringValue(mapValue(result?['turn'])?['id']) ?? _activeTurnId;
      }
    }

    final setupRequest = _setupRequest;
    if (setupRequest != null && !setupRequest.completer.isCompleted && id == setupRequest.id) {
      if (error != null) {
        setupRequest.completer.completeError(StateError('Codex ${setupRequest.method} failed: $error'));
      } else {
        setupRequest.completer.complete(result ?? const <String, dynamic>{});
      }
      _setupRequest = null;
    }
  }

  void _completePendingWithError(Object error) {
    final setupRequest = _setupRequest;
    if (setupRequest != null && !setupRequest.completer.isCompleted) setupRequest.completer.completeError(error);
    _setupRequest = null;

    final turnCompleter = _turnCompleter;
    if (turnCompleter != null && !turnCompleter.isCompleted) {
      turnCompleter.completeError(error);
    }
  }

  bool _tryWriteApprovalResponse(String requestId, {required bool allow, String? reason}) {
    try {
      _writeLine(adapter.buildApprovalResponse(requestId, allow: allow, reason: reason));
      return true;
    } catch (error, stackTrace) {
      _log.severe('Failed to write Codex approval response for $requestId: $error', error, stackTrace);
      return false;
    }
  }

  void _writeLine(Map<String, dynamic> message) {
    writeJsonLine(message, processNotRunningMessage: 'Codex process is not running');
  }

  static Map<String, dynamic> _prepareGuardToolInput(String rawToolName, Map<String, dynamic> providerToolInput) {
    final guardToolInput = Map<String, dynamic>.from(providerToolInput);
    _stripCredentialEnvVars(guardToolInput);

    if (rawToolName != 'file_change') {
      return guardToolInput;
    }

    final primaryChange = _primaryFileChange(guardToolInput);
    final filePath = stringValue(guardToolInput['path']) ?? stringValue(primaryChange?['path']);
    if (filePath != null && filePath.isNotEmpty) {
      guardToolInput['file_path'] = filePath;
    }

    final kind = stringValue(guardToolInput['kind']) ?? stringValue(primaryChange?['kind']);
    if (kind != null && kind.isNotEmpty) {
      guardToolInput['kind'] = kind;
    }

    final oldString =
        stringValue(guardToolInput['old_string']) ??
        stringValue(guardToolInput['old_text']) ??
        stringValue(primaryChange?['old_string']) ??
        stringValue(primaryChange?['old_text']);
    if (oldString != null) {
      guardToolInput['old_string'] = oldString;
    }

    final newString =
        stringValue(guardToolInput['new_string']) ??
        stringValue(guardToolInput['new_text']) ??
        stringValue(primaryChange?['new_string']) ??
        stringValue(primaryChange?['new_text']);
    if (newString != null) {
      guardToolInput['new_string'] = newString;
    }

    return guardToolInput;
  }

  static Map<String, dynamic>? _primaryFileChange(Map<String, dynamic> toolInput) {
    final changes = toolInput['changes'];
    if (changes is! List) {
      return null;
    }

    for (final change in changes) {
      final changeMap = mapValue(change);
      if (changeMap != null) {
        return changeMap;
      }
    }

    return null;
  }

  static void _stripCredentialEnvVars(Map<String, dynamic> toolInput) {
    final envMap = mapValue(toolInput['env']);
    if (envMap == null) {
      return;
    }

    final sanitized = Map<String, dynamic>.from(envMap)
      ..remove('OPENAI_API_KEY')
      ..remove('CODEX_API_KEY');
    if (sanitized.length == envMap.length) {
      return;
    }

    toolInput['env'] = sanitized;
    _log.info('Stripped Codex API key environment variables from approval input env');
  }

  static String? _extractTurnFailedError(String line) {
    final decoded = decodeJsonObject(line);
    final params = mapValue(decoded?['params']);
    final turn = mapValue(params?['turn']);
    final error = params?['error'] ?? turn?['error'];

    if (error is String && error.isNotEmpty) {
      return error;
    }

    final errorMap = mapValue(error);
    final message = errorMap?['message'];
    if (message is String && message.isNotEmpty) {
      return message;
    }

    final topLevelMessage = params?['message'];
    if (topLevelMessage is String && topLevelMessage.isNotEmpty) {
      return topLevelMessage;
    }

    return null;
  }

  String? _stringProviderOption(String key) {
    final value = providerOptions[key];
    return value is String && value.trim().isNotEmpty ? value.trim() : null;
  }
}
