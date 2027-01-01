import '../command_path.dart';

import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_core/dartclaw_core.dart'
    show
        NamedCredentialStore,
        PostgresInstallation,
        PostgresAdminConnection,
        PostgresProvisioner,
        PostgresProvisioning,
        postgresAdminUrlEnvVar;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show resolveProviderTarget;
import 'package:mason_logger/mason_logger.dart';
import 'package:path/path.dart' as p;

import '../auth/secret_input.dart';
import '../config_loader.dart';
import '../server_reachability.dart';
import '../service/service_backend.dart';
import 'local_postgres_service.dart';
import 'setup_apply.dart';
import 'setup_checks.dart';
import 'setup_state.dart';

typedef _SetupDefaults = ({
  String instanceName,
  String instanceDir,
  List<String> providers,
  String primaryProvider,
  Map<String, String> authMethods,
  Map<String, String> models,
  int port,
  String gatewayAuthMode,
  bool whatsappEnabled,
  String? gowaExecutable,
  int? gowaPort,
  bool signalEnabled,
  String? signalPhoneNumber,
  String? signalExecutable,
  bool googleChatEnabled,
  String? googleChatServiceAccount,
  String? googleChatAudienceType,
  String? googleChatAudience,
  bool? containerEnabled,
  String? containerImage,
});

/// Creates the runtime role, database and schema through a one-time
/// administrator connection: [adminUrl], or the local socket when null.
typedef DatabaseProvisioner = Future<PostgresProvisioning> Function({
  String? adminUrl,
  String? storedRuntimeDsn,
  bool resetPassword,
  required Map<String, String> environment,
});

/// Named credential holding the runtime connection URL `init` provisions.
const provisionedDatabaseCredential = 'dartclaw-postgres';

/// Writes a resolved setup to disk. [databaseCredential] names the stored
/// runtime connection when this run provisioned the database.
typedef ApplySetup = Future<List<String>> Function(
  SetupState state, {
  String? databaseCredential,
  bool configurationOnly,
});

/// Starts `dartclaw serve` detached from this process.
typedef StartDetached = Future<void> Function(
  String executable,
  List<String> arguments,
  Map<String, String> environment,
);

Future<void> _startDetached(String executable, List<String> arguments, Map<String, String> environment) =>
    Process.start(
      executable,
      arguments,
      environment: environment,
      includeParentEnvironment: false,
      mode: ProcessStartMode.detached,
    );

abstract class _InitImpl extends Command<void> {
  @override
  String get description => 'Set up a DartClaw instance (config, workspace scaffold, onboarding)';

  final bool workflowOnly;
  final Logger _logger;
  final SetupChecks _setupChecks;
  final ApplySetup _applySetup;
  final Future<void> Function(String, SetupState)? _launchSetup;
  final StartDetached _startServer;
  final Future<bool> Function(Uri baseUri) _waitForServer;
  final void Function(String) _writeLine;
  final bool Function() _hasTerminal;
  final DartclawConfig? Function(String? configPath) _loadConfig;
  final ServiceBackend? _serviceBackend;
  final DatabaseProvisioner? _provisionDatabaseFn;
  final Map<String, String> _environment;
  final String? Function(String prompt) _readSecret;
  final LocalPostgresService _localPostgres;
  final String? _currentDirectory;

  new({
    this.workflowOnly = false,
    Logger? logger,
    SetupChecks? setupChecks,
    ApplySetup? applySetup,
    Future<void> Function(String, SetupState)? launchSetup,
    StartDetached startServer = _startDetached,
    Future<bool> Function(Uri baseUri) waitForServer = waitForServer,
    void Function(String)? writeLine,
    bool Function()? hasTerminal,
    DartclawConfig? Function(String? configPath)? loadConfig,
    ServiceBackend? serviceBackend,
    DatabaseProvisioner? provisionDatabase,
    Map<String, String>? environment,
    String? Function(String prompt)? readSecret,
    LocalPostgresService? localPostgres,
    String? currentDirectory,
  }) : _logger = logger ?? Logger(),
       _setupChecks = setupChecks ?? SetupChecks(),
       _applySetup = applySetup ?? SetupApply.apply,
       _launchSetup = launchSetup,
       _startServer = startServer,
       _waitForServer = waitForServer,
       _writeLine = writeLine ?? stdout.writeln,
       _hasTerminal = hasTerminal ?? (() => stdout.hasTerminal),
       _loadConfig = loadConfig ?? ((path) => _defaultLoadConfig(path, environment)),
       _serviceBackend = serviceBackend,
       _provisionDatabaseFn = provisionDatabase,
       _environment = environment ?? Platform.environment,
       _readSecret = readSecret ?? _readMaskedLine,
       _localPostgres = localPostgres ?? HomebrewPostgresService(),
       _currentDirectory = currentDirectory {
    argParser
      ..addFlag('workflow', help: 'Configure a minimal standalone workflow setup', negatable: false)
      ..addFlag('personalize', help: 'Re-seed conversational onboarding without rerunning full setup', negatable: false)
      ..addFlag('apply-drafts', help: 'Apply USER.md.draft and SOUL.md.draft from onboarding', negatable: false)
      ..addFlag(
        'non-interactive',
        abbr: 'n',
        help: 'Run without prompts; all required inputs must be provided or already present in config',
        negatable: false,
      )
      ..addOption('instance-name', help: 'Human-readable name for this instance', defaultsTo: 'DartClaw')
      ..addOption('instance-dir', help: 'Directory for config and runtime artifacts', valueHelp: 'path')
      ..addMultiOption(
        'provider',
        allowed: ['claude', 'codex'],
        allowedHelp: {'claude': 'Anthropic Claude via claude CLI', 'codex': 'OpenAI Codex via codex CLI'},
        help: 'Configure one or more providers',
      )
      ..addOption(
        'primary-provider',
        allowed: ['claude', 'codex'],
        help: 'Primary provider used by default when multiple providers are configured',
      )
      ..addOption(
        'auth-method',
        allowed: ['env', 'oauth'],
        allowedHelp: {'env': 'API key from environment variable', 'oauth': "Use provider binary's own auth"},
        help: 'Legacy single-provider auth method shortcut',
      )
      ..addOption('auth-claude', allowed: ['env', 'oauth'], help: 'Claude auth method')
      ..addOption('auth-codex', allowed: ['env', 'oauth'], help: 'Codex auth method')
      ..addOption('model-claude', help: 'Claude model (haiku, sonnet, opus)')
      ..addOption('model-codex', help: 'Codex model')
      ..addOption('port', hide: workflowOnly, abbr: 'p', help: 'Port for the HTTP server', valueHelp: 'N')
      ..addOption(
        'gateway-auth',
        hide: workflowOnly,
        allowed: ['token', 'none'],
        allowedHelp: {'token': 'Require bearer token for HTTP access', 'none': 'No HTTP authentication'},
        help: 'Gateway authentication mode',
        defaultsTo: 'token',
      )
      ..addFlag(
        'skip-verify',
        help: 'Skip provider verification after setup (yields configured-but-unverified outcome)',
        negatable: false,
      )
      ..addOption(
        'launch',
        hide: workflowOnly,
        allowed: ['foreground', 'background', 'service', 'skip'],
        allowedHelp: {
          'foreground': 'Start server in foreground (dartclaw serve)',
          'background': 'Start server in background',
          'service': 'Install and start as user-scoped service',
          'skip': 'Do not start the server',
        },
        help: 'What to do after setup completes',
        defaultsTo: 'skip',
      )
      ..addOption(
        'track',
        allowed: ['quick', 'full'],
        allowedHelp: {
          'quick': 'Quick track — core options only (default)',
          'full': 'Full track — channels + advanced runtime options',
        },
        help: 'Setup depth',
        defaultsTo: 'quick',
      )
      ..addFlag('whatsapp', help: 'Enable WhatsApp channel (Full track)')
      ..addOption('gowa-executable', help: 'GOWA sidecar binary name or path', valueHelp: 'name')
      ..addOption('gowa-port', help: 'GOWA HTTP API port', valueHelp: 'N')
      ..addFlag('signal', help: 'Enable Signal channel (Full track)')
      ..addOption('signal-phone', help: 'Phone number registered with signal-cli', valueHelp: 'number')
      ..addOption('signal-executable', help: 'signal-cli binary name or path', valueHelp: 'name')
      ..addFlag('google-chat', help: 'Enable Google Chat channel (Full track)')
      ..addOption('google-chat-service-account', help: 'Path to service-account JSON', valueHelp: 'path')
      ..addOption(
        'google-chat-audience-type',
        allowed: ['app-url', 'project-number'],
        help: 'Google Chat JWT audience type',
        defaultsTo: 'app-url',
      )
      ..addOption('google-chat-audience', help: 'Google Chat JWT audience value', valueHelp: 'value')
      ..addFlag('container', help: 'Enable Docker container isolation (Full track)')
      ..addOption('container-image', help: 'Docker image for isolated agent execution', valueHelp: 'image')
      ..addFlag('no-content-guard', help: 'Disable content guard', negatable: false)
      ..addOption('content-guard-model', help: 'Model for an enabled Codex content guard')
      ..addFlag(
        'provision-database',
        hide: workflowOnly,
        defaultsTo: null,
        help:
            'Create the PostgreSQL role, database and schema through a one-time administrator connection '
            '(the local socket, or \$$postgresAdminUrlEnvVar). Default: only when no database is configured '
            'and DARTCLAW_DATABASE_URL is unset.',
      )
      ..addFlag(
        'reset-database-password',
        hide: workflowOnly,
        negatable: false,
        help:
            'Give an existing "dartclaw" PostgreSQL role a new password and store it; needed when the role exists '
            'but this instance has lost its stored connection.',
      );
  }

  @override
  Future<void> run() async {
    final nonInteractive = argResults!['non-interactive'] as bool;
    final isTerminal = _hasTerminal();
    final explicitConfigPath = _globalConfigPath();
    final existingConfig = _loadExistingConfig(explicitConfigPath);

    if (argResults!['personalize'] as bool) {
      await _runPersonalize(existingConfig);
      return;
    }
    if (argResults!['apply-drafts'] as bool) {
      await _runApplyDrafts(existingConfig, isTerminal: isTerminal);
      return;
    }

    if (!isTerminal && !nonInteractive) {
      _writeLine('No terminal detected - running in non-interactive mode.');
    }

    final state = nonInteractive || !isTerminal ? _resolveFromFlags(existingConfig) : await _runWizard(existingConfig);
    final openInstallation = _setupChecks.openInstallation;
    final targetConfig = state.workflowTrack ? existingConfig : _guardConfigForSetup(existingConfig, state.instanceDir);
    var installed = false;
    if (!state.workflowTrack) {
      final input = PostgresInstallation(Directory(state.instanceDir));
      if (!await input.marker.exists()) {
        await input.checkFreshRoot();
      } else {
        if (targetConfig == null || !p.equals(targetConfig.server.dataDir, state.instanceDir)) {
          throw UsageException('Preserve the installation. Restore matching configuration before running init.', usage);
        }
        if (argResults!.flag('reset-database-password')) {
          throw UsageException(
            'Preserve the installation. Reset the database password separately and update its credential.',
            usage,
          );
        }
        await (await openInstallation(targetConfig)).close();
        installed = true;
      }
    }

    var launch = argResults!['launch'] as String;
    if (!state.workflowTrack && !nonInteractive && isTerminal && !argResults!.wasParsed('launch')) {
      launch = _logger.chooseOne<String>(
        'Launch after setup',
        choices: ['skip', 'foreground', 'background', 'service'],
        defaultValue: launch,
        display: (value) => switch (value) {
          'foreground' => 'foreground  (start now in this terminal)',
          'background' => 'background  (start detached)',
          'service' => 'service     (install + start background service)',
          _ => 'skip        (configure only)',
        },
      );
      _writeLine('');
    }

    final preflight = await _setupChecks.preflight(
      providers: state.providers,
      port: state.port,
      instanceDir: state.instanceDir,
      workflowTrack: state.workflowTrack,
    );

    if (!preflight.passed) {
      for (final error in preflight.errors) {
        _logger.err(error);
      }
      throw UsageException('Setup preflight failed — fix the issues above and re-run.', usage);
    }

    for (final warning in preflight.warnings) {
      _logger.warn(warning);
    }

    final databaseCredential = state.workflowTrack || installed
        ? null
        : await _provisionDatabase(state, targetConfig, interactive: !nonInteractive && isTerminal);
    final manual = !state.workflowTrack && !installed && databaseCredential == null;
    if (manual) {
      // The fresh-root check that later publishes the installation accepts no other config path in the root.
      final root = canonicalizePathWithExistingAncestors(state.instanceDir);
      final directory = canonicalizePathWithExistingAncestors(p.dirname(state.configPath));
      if (p.isWithin(root, directory) || p.equals(root, directory) && p.basename(state.configPath) != 'dartclaw.yaml') {
        throw UsageException(
          'Save the configuration as ${p.join(state.instanceDir, 'dartclaw.yaml')}, or keep it outside that directory.',
          usage,
        );
      }
      final configured = targetConfig ?? const DartclawConfig();
      final prospective = configured.copyWith(
        database: configured.database.url == null && configured.database.credential == null
            ? DatabaseConfig(url: _environment['DARTCLAW_DATABASE_URL'], urlEnvVars: const ['DARTCLAW_DATABASE_URL'])
            : null,
        server: ServerConfig(dataDir: state.instanceDir),
      );
      if (_databaseReferenceResolves(prospective)) await openInstallation.checkManualSetup(prospective);
    }

    final applyProgress = isTerminal ? _logger.progress('Applying setup') : null;
    final List<String> created;
    try {
      created = await _applySetup(state, databaseCredential: databaseCredential, configurationOnly: manual);
      applyProgress?.complete('Done');
    } catch (error) {
      applyProgress?.fail('Setup failed');
      rethrow;
    }

    if (manual) {
      final guidance =
          'Set the database connection reference and run dartclaw --config ${state.configPath} doctor --fix. '
          'Then finish the setup with dartclaw --config ${state.configPath} init before launch.';
      _writeLine('Configuration saved to ${state.configPath}.');
      if (launch != 'skip') throw UsageException(guidance, usage);
      _writeLine(guidance);
      return;
    }

    _writeLine('');
    if (state.workflowTrack) {
      _writeLine('Done. Config written to ${state.configPath}');
    } else {
      _writeLine('DartClaw instance ready at: ${state.instanceDir}');
    }
    for (final file in created) {
      _writeLine('  $file');
    }

    _printDeferredNextSteps(state);

    final configPath = state.configPath;
    final verifyProgress = isTerminal ? _logger.progress('Verifying configuration') : null;
    final verification = await _setupChecks.verify(
      configPath: configPath,
      providerIds: state.providers,
      instanceDir: state.instanceDir,
      port: state.port,
      skipNetwork: argResults!['skip-verify'] as bool,
      skipPortCheck: state.workflowTrack,
      workflowTrack: state.workflowTrack,
      bootstrapDatabase: databaseCredential != null,
    );
    verifyProgress?.complete('Done');

    if (verification.failed) {
      for (final failure in verification.local.failures) {
        _logger.err(failure);
      }
      throw UsageException('Post-setup verification failed — fix the issues above.', usage);
    }

    for (final warning in verification.local.warnings) {
      _logger.warn(warning);
    }

    _writeLine('');
    if (verification.configuredButUnverified) {
      _writeLine('Status: configured but unverified');
      if (verification.network?.message != null) {
        _writeLine('  ${verification.network!.message}');
      }
    } else {
      _writeLine('Status: verified');
    }

    if (state.workflowTrack) {
      // The bare standalone command resolves only the cwd-local ./.dartclaw/dartclaw.yaml;
      // a custom config folder must be passed explicitly with --config.
      final configPath = p.join(state.instanceDir, 'dartclaw.yaml');
      final isCwdLocal = p.equals(
        p.normalize(p.absolute(configPath)),
        p.normalize(p.absolute(p.join(_currentDirectory ?? '.', '.dartclaw', 'dartclaw.yaml'))),
      );
      final workflowCommand = workflowOnly ? commandPrefix(this) : '${commandPrefix(this)} workflow';
      final configOption = isCwdLocal ? '' : '--config $configPath ';
      _writeLine(
        'Run a workflow: $workflowCommand run --standalone ${configOption}implement-plan '
        '--var FEATURE=<plan directory or story spec>',
      );
      return;
    }

    await (_launchSetup ?? _handleLaunch)(launch, state);
  }

  Future<PostgresProvisioning> _provisionPostgres({
    String? adminUrl,
    String? storedRuntimeDsn,
    bool resetPassword = false,
    required Map<String, String> environment,
  }) => PostgresProvisioner.provision(
    adminUrl == null ? PostgresAdminConnection.local(environment) : PostgresAdminConnection.fromUrl(adminUrl),
    storedRuntimeDsn: storedRuntimeDsn,
    resetPassword: resetPassword,
    requireFresh: true,
  );

  /// Provisions PostgreSQL when the run asks for it, answering the named
  /// credential to configure, or `null` to keep the manual connection path.
  ///
  /// Runs before anything is written, so a refusal leaves no config that a
  /// rerun would mistake for a configured database.
  Future<String?> _provisionDatabase(
    SetupState state,
    DartclawConfig? existingConfig, {
    required bool interactive,
  }) async {
    final resetPassword = argResults!['reset-database-password'] as bool;
    final requested = argResults!['provision-database'] as bool? ?? (resetPassword ? true : null);
    if (requested == false) return null;
    if (requested == null && _hasDatabaseReference(existingConfig)) return null;
    if (requested == null && interactive) {
      _writeLine('');
      _writeLine(
        'DartClaw keeps its server data in PostgreSQL 14+. Setup can create a restricted "dartclaw" role, '
        'database and schema now, using PostgreSQL administrator access once; that access is not saved.',
      );
      if (!_logger.confirm('Create the PostgreSQL database now?', defaultValue: true)) {
        _writeManualDatabaseHint(state);
        return null;
      }
    }

    final credentialsDir = DartclawConfig.credentialsDirFor(state.instanceDir);
    final stored = NamedCredentialStore.readOnly(
      credentialsDir: credentialsDir,
      environment: _environment,
    ).read(provisionedDatabaseCredential);
    final storedDsn = stored != null && stored.isApiKeyCredential ? stored.secret : null;
    final fromEnvironment = _environment[postgresAdminUrlEnvVar]?.trim();
    var adminUrl = fromEnvironment == null || fromEnvironment.isEmpty ? null : fromEnvironment;
    var offeredStart = false;
    var notRunning = '';
    while (true) {
      try {
        final result = await (_provisionDatabaseFn ?? _provisionPostgres)(
          adminUrl: adminUrl,
          storedRuntimeDsn: storedDsn,
          resetPassword: resetPassword,
          environment: _environment,
        );
        final runtime = (existingConfig ?? const DartclawConfig()).copyWith(
          database: DatabaseConfig(url: result.runtimeDsn, urlEnvVars: const ['provisioned database']),
          server: ServerConfig(dataDir: state.instanceDir),
        );
        await (await _setupChecks.openInstallation(runtime, initialize: true)).close();
        if (result.runtimeDsn != storedDsn) {
          NamedCredentialStore.open(
            credentialsDir: credentialsDir,
            environment: _environment,
          ).write(provisionedDatabaseCredential, CredentialEntry(apiKey: result.runtimeDsn));
        }
        _writeLine(
          result.changes.isEmpty
              ? 'PostgreSQL: role, database and schema already in place at ${result.databaseIdentity}.'
              : 'PostgreSQL: ${result.changes.join(', ')} at ${result.databaseIdentity}.',
        );
        _writeLine('  Runtime connection stored as the named credential "$provisionedDatabaseCredential".');
        return provisionedDatabaseCredential;
      } on StorageException catch (error) {
        if (error is SchemaIncompatibleException) rethrow;
        final adminAccess = _isAdminAccessFailure(error);
        if (error.operation == 'connect administrator' && adminUrl == null && !offeredStart) {
          offeredStart = true;
          final startCommand = await _localPostgres.startCommand();
          if (startCommand != null) {
            final shown = startCommand.join(' ');
            if (!interactive) {
              notRunning = 'PostgreSQL is installed but not running; start it with "$shown" and rerun, or ';
            } else if (_logger.confirm(
              'PostgreSQL is installed but not running. Start it now with "$shown"?',
              defaultValue: true,
            )) {
              final progress = _logger.progress('Starting PostgreSQL');
              if (await _localPostgres.start(startCommand)) {
                progress.complete('PostgreSQL is running');
                continue;
              }
              progress.fail('PostgreSQL did not start; check "brew services info ${startCommand.last}"');
            }
          }
        }
        if (!interactive || !adminAccess) {
          const setAdminUrl = 'to an administrator connection URL and rerun, or provision';
          final provision = !adminAccess
              ? 'Provision'
              : notRunning.isEmpty
              ? 'Set $postgresAdminUrlEnvVar $setAdminUrl'
              : '${notRunning}set $postgresAdminUrlEnvVar $setAdminUrl';
          throw UsageException(
            'PostgreSQL provisioning failed: ${error.message}\n'
            '$provision the database yourself (docs/guide/postgresql.md) and rerun with DARTCLAW_DATABASE_URL set '
            'or --no-provision-database.',
            usage,
          );
        }
        _logger.warn(error.message);
        final entered = _readSecret(
          'PostgreSQL administrator URL, e.g. postgresql://postgres:<password>@127.0.0.1:5432/postgres?sslmode=disable '
          '(input is masked; leave empty to set up the database yourself):',
        )?.trim();
        if (entered == null || entered.isEmpty) {
          _writeManualDatabaseHint(state);
          return null;
        }
        adminUrl = entered;
      }
    }
  }

  /// Failures another administrator connection could fix, including a
  /// malformed administrator URL, as opposed to a refusal about the objects.
  static bool _isAdminAccessFailure(StorageException error) =>
      error.operation == 'connect administrator' ||
      error.operation == 'connect' ||
      (error is StorageQueryException && const {'28P01', '28000', '42501'}.contains(error.sqlState));

  /// A configured reference, or the exported variable today's config default
  /// substitutes, means someone already provisioned a database.
  bool _hasDatabaseReference(DartclawConfig? existingConfig) {
    final exported = _environment['DARTCLAW_DATABASE_URL'];
    if (exported != null && exported.trim().isNotEmpty) return true;
    final database = existingConfig?.database;
    return database != null && (database.url != null || database.credential != null);
  }

  /// A saved reference may name a variable or credential that is set only later.
  static bool _databaseReferenceResolves(DartclawConfig config) => [
    config.database.url,
    config.credentials[config.database.credential ?? '']?.secret,
  ].any((value) => value != null && value.trim().isNotEmpty);

  void _writeManualDatabaseHint(SetupState state) {
    _writeLine(
      'Database provisioning skipped. Provision PostgreSQL yourself (docs/guide/postgresql.md), '
      'and export DARTCLAW_DATABASE_URL.',
    );
  }

  static String? _readMaskedLine(String prompt) =>
      readSecretLine(const StdinSecretTerminal(), prompt: prompt, writePrompt: stdout.writeln);

  Future<void> _runPersonalize(DartclawConfig? existingConfig) async {
    final state = _personalizationState(existingConfig);
    final created = await SetupApply.personalize(state);
    _writeLine('');
    _writeLine('Onboarding re-seeded for ${state.instanceDir}');
    for (final file in created) {
      _writeLine('  $file');
    }
    _writeLine('Open web chat to review personalization. Drafts can be applied with dartclaw init --apply-drafts.');
  }

  Future<void> _runApplyDrafts(DartclawConfig? existingConfig, {required bool isTerminal}) async {
    final state = _personalizationState(existingConfig);
    var confirmSoulReplace = false;
    final soulDraft = File(p.join(state.instanceDir, 'workspace', 'SOUL.md.draft'));
    if (soulDraft.existsSync() && isTerminal) {
      confirmSoulReplace = _logger.confirm('Replace SOUL.md with SOUL.md.draft?', defaultValue: false);
    }
    final applied = await SetupApply.applyDrafts(state, confirmSoulReplace: confirmSoulReplace);

    _writeLine('');
    if (applied.isEmpty) {
      if (soulDraft.existsSync() && !confirmSoulReplace) {
        _writeLine('SOUL.md.draft requires interactive confirmation; left unchanged.');
        return;
      }
      _writeLine('No onboarding drafts found.');
      return;
    }
    _writeLine('Applied onboarding drafts:');
    for (final file in applied) {
      _writeLine('  $file');
    }
    if (soulDraft.existsSync() && !confirmSoulReplace) {
      _writeLine('SOUL.md.draft requires interactive confirmation; left unchanged.');
    }
  }

  SetupState _personalizationState(DartclawConfig? existingConfig) {
    final defaults = _defaultsFromExisting(existingConfig);
    final explicitConfigPath = _globalConfigPath();
    final instanceDir = argResults!.wasParsed('instance-dir')
        ? argResults!['instance-dir'] as String
        : defaults.instanceDir;
    final configPath =
        explicitConfigPath ?? resolveCliConfigPath(configPath: null, env: {'DARTCLAW_HOME': instanceDir});
    return SetupState(
      instanceName: defaults.instanceName,
      instanceDir: instanceDir,
      configPath: configPath,
      provider: defaults.primaryProvider,
      authMethod: defaults.authMethods[defaults.primaryProvider] ?? 'oauth',
      model: defaults.models[defaults.primaryProvider],
      providers: defaults.providers,
      providerAuthMethods: defaults.authMethods,
      providerModels: defaults.models,
      port: defaults.port,
      gatewayAuthMode: defaults.gatewayAuthMode,
    );
  }

  String _requireAuthMethod(Map<String, String> authMethods, String primaryProvider) {
    final authMethod = authMethods[primaryProvider];
    if (authMethod != null && authMethod.isNotEmpty) {
      return authMethod;
    }

    throw UsageException(
      'Missing auth method for primary provider "$primaryProvider". '
      'Provide --auth-$primaryProvider or re-run in an interactive terminal.',
      usage,
    );
  }

  Future<void> _handleLaunch(String launch, SetupState state) async {
    final configPath = state.configPath;
    final binPath = await _resolveBinPath();
    final sourceDir = _detectSourceDir();
    // The administrator URL is for provisioning only; inherited, it would reach the server and every agent it spawns,
    // since SafeProcess.sanitize does not strip *_URL variables.
    final launchEnvironment = Map.of(_environment)..remove(postgresAdminUrlEnvVar);

    switch (launch) {
      case 'foreground':
        _writeLine('');
        _writeLine('Starting server in foreground...');
        _writeLine('Press Ctrl+C to stop.');
        final result = await Process.start(
          binPath,
          [
            'serve',
            '--config',
            configPath,
            if (sourceDir != null) ...['--source-dir', sourceDir],
          ],
          environment: launchEnvironment,
          includeParentEnvironment: false,
          mode: ProcessStartMode.inheritStdio,
        );
        exitCode = await result.exitCode;
        return;

      case 'background':
        _writeLine('');
        _writeLine('Starting server in background...');
        try {
          await _startServer(binPath, [
            'serve',
            '--config',
            configPath,
            if (sourceDir != null) ...['--source-dir', sourceDir],
          ], launchEnvironment);
        } on ProcessException catch (e) {
          _failLaunch('Could not start $binPath: ${e.message}', configPath);
          return;
        }
        await _confirmLaunch(state);
        return;

      case 'service':
        _writeLine('');
        _writeLine('Installing service...');
        final backend = _serviceBackend ?? createPlatformBackend();
        final installResult = await backend.install(
          binPath: binPath,
          configPath: configPath,
          port: state.port,
          instanceDir: state.instanceDir,
          scope: ServiceScope.user,
          sourceDir: sourceDir,
        );
        if (installResult.success) {
          _writeLine('Service installed.');
          final startResult = await backend.start(instanceDir: state.instanceDir, scope: ServiceScope.user);
          if (startResult.success) {
            await _confirmLaunch(state);
          } else {
            _failLaunch('Service start failed: ${startResult.message}', configPath);
          }
        } else {
          _failLaunch('Service install failed: ${installResult.message}', configPath);
        }
        return;

      case 'skip':
      default:
        _writeLine('');
        _writeLine('Start the server: dartclaw serve --config $configPath');
        return;
    }
  }

  Future<void> _confirmLaunch(SetupState state) async {
    // Init always writes the default host.
    final baseUri = Uri(scheme: 'http', host: const ServerConfig().host, port: state.port);
    if (await _waitForServer(baseUri)) {
      _writeLine('Server started: $baseUri');
    } else {
      _failLaunch(
        'The server did not answer at $baseUri/health; it may have failed or still be starting.',
        state.configPath,
      );
    }
  }

  void _failLaunch(String problem, String configPath) {
    _logger.err(problem);
    _writeLine('Check it with: dartclaw --config $configPath status');
    _writeLine('See startup errors with: dartclaw serve --config $configPath');
    exitCode = 1;
  }

  SetupState _resolveFromFlags(DartclawConfig? existingConfig) {
    final workflowTrack = workflowOnly || argResults!['workflow'] as bool;
    final defaults = workflowTrack
        ? _workflowDefaultsFromExisting(existingConfig)
        : _defaultsFromExisting(existingConfig);
    final explicitConfigPath = _globalConfigPath();
    final selectedProviders = ((argResults!['provider'] as List<String>?) ?? const <String>[]).toSet().toList(
      growable: false,
    );
    final providers = workflowTrack
        ? (selectedProviders.isEmpty ? [defaults.primaryProvider] : [selectedProviders.first])
        : selectedProviders.isEmpty
        ? defaults.providers
        : selectedProviders;
    final primaryProvider =
        (argResults!['primary-provider'] as String?) ??
        (providers.length == 1
            ? providers.single
            : providers.contains(defaults.primaryProvider)
            ? defaults.primaryProvider
            : '');

    final authMethods = <String, String>{};
    final models = <String, String>{};
    final missing = <String>[];
    final strictNonInteractive = argResults!['non-interactive'] as bool;
    final legacyAuthOption = providers.length == 1 ? argResults!['auth-method'] as String? : null;

    for (final provider in providers) {
      final authMethod = _providerAuthOption(provider) ?? legacyAuthOption ?? defaults.authMethods[provider];
      if (authMethod == null || authMethod.isEmpty) {
        if (strictNonInteractive) {
          missing.add('--auth-$provider');
        }
      } else {
        authMethods[provider] = authMethod;
      }

      final model = _providerModelOption(provider) ?? defaults.models[provider];
      if (model == null || model.trim().isEmpty) {
        if (strictNonInteractive) {
          missing.add('--model-$provider');
        }
      } else {
        models[provider] = model.trim();
      }
    }

    if (strictNonInteractive) {
      if (providers.isEmpty) {
        missing.add('--provider');
      }
      if (providers.length > 1 && primaryProvider.isEmpty) {
        missing.add('--primary-provider');
      }
      if (missing.isNotEmpty) {
        throw UsageException('Missing required inputs in --non-interactive mode: ${missing.join(', ')}', usage);
      }
    }

    if (providers.isEmpty) {
      throw UsageException('Select at least one provider.', usage);
    }
    if (!providers.contains(primaryProvider)) {
      throw UsageException('--primary-provider must match one of the selected providers.', usage);
    }

    final port = _resolvePort(defaults.port);
    final instanceName = argResults!.wasParsed('instance-name')
        ? argResults!['instance-name'] as String
        : defaults.instanceName;
    final instanceDir = argResults!.wasParsed('instance-dir')
        ? argResults!['instance-dir'] as String
        : defaults.instanceDir;
    final configPath =
        explicitConfigPath ?? resolveCliConfigPath(configPath: null, env: {'DARTCLAW_HOME': instanceDir});
    final gatewayAuthMode = argResults!.wasParsed('gateway-auth')
        ? argResults!['gateway-auth'] as String
        : defaults.gatewayAuthMode;
    final manageAdvancedSettings =
        (argResults!['track'] as String) == 'full' ||
        const [
          'whatsapp',
          'gowa-executable',
          'gowa-port',
          'signal',
          'signal-phone',
          'signal-executable',
          'google-chat',
          'google-chat-service-account',
          'google-chat-audience-type',
          'google-chat-audience',
          'container',
          'container-image',
        ].any(argResults!.wasParsed);

    final gowaPortArg = argResults!['gowa-port'] as String?;
    final gowaPort = gowaPortArg != null ? int.tryParse(gowaPortArg) : defaults.gowaPort;
    final guardConfig = _guardConfigForSetup(existingConfig, instanceDir);
    final disableContentGuard = argResults!['no-content-guard'] as bool;
    final contentGuardEnabled = !disableContentGuard && (guardConfig?.security.contentGuardEnabled ?? true);

    return SetupState(
      instanceName: instanceName,
      instanceDir: instanceDir,
      configPath: configPath,
      provider: primaryProvider,
      authMethod: _requireAuthMethod(authMethods, primaryProvider),
      model: models[primaryProvider],
      providers: providers,
      providerAuthMethods: authMethods,
      providerModels: models,
      port: port,
      gatewayAuthMode: gatewayAuthMode,
      workflowTrack: workflowTrack,
      manageAdvancedSettings: manageAdvancedSettings,
      whatsappEnabled: argResults!.wasParsed('whatsapp') ? argResults!['whatsapp'] as bool : defaults.whatsappEnabled,
      gowaExecutable: argResults!.wasParsed('gowa-executable')
          ? argResults!['gowa-executable'] as String?
          : defaults.gowaExecutable,
      gowaPort: gowaPort,
      signalEnabled: argResults!.wasParsed('signal') ? argResults!['signal'] as bool : defaults.signalEnabled,
      signalPhoneNumber: argResults!.wasParsed('signal-phone')
          ? argResults!['signal-phone'] as String?
          : defaults.signalPhoneNumber,
      signalExecutable: argResults!.wasParsed('signal-executable')
          ? argResults!['signal-executable'] as String?
          : defaults.signalExecutable,
      googleChatEnabled: argResults!.wasParsed('google-chat')
          ? argResults!['google-chat'] as bool
          : defaults.googleChatEnabled,
      googleChatServiceAccount: argResults!.wasParsed('google-chat-service-account')
          ? argResults!['google-chat-service-account'] as String?
          : defaults.googleChatServiceAccount,
      googleChatAudienceType: argResults!.wasParsed('google-chat-audience-type')
          ? argResults!['google-chat-audience-type'] as String?
          : defaults.googleChatAudienceType,
      googleChatAudience: argResults!.wasParsed('google-chat-audience')
          ? argResults!['google-chat-audience'] as String?
          : defaults.googleChatAudience,
      // An image alone is an answer about the container section: keep the existing enabled value rather than drop it.
      containerEnabled: argResults!.wasParsed('container')
          ? argResults!['container'] as bool
          : argResults!.wasParsed('container-image')
          ? defaults.containerEnabled
          : null,
      containerImage: argResults!.wasParsed('container-image')
          ? argResults!['container-image'] as String?
          : defaults.containerImage,
      contentGuardEnabled: disableContentGuard || (!workflowTrack && manageAdvancedSettings)
          ? contentGuardEnabled
          : null,
      contentGuardModel: contentGuardEnabled ? _resolveGuardModel(guardConfig, primaryProvider) : null,
      contentGuardProvider: contentGuardEnabled
          ? _configuredGuardProvider(guardConfig, authMethods, legacyAuthOption: legacyAuthOption)
          : null,
    );
  }

  Future<SetupState> _runWizard(DartclawConfig? existingConfig) async {
    if (workflowOnly || argResults!['workflow'] as bool) {
      return _runWorkflowWizard(existingConfig);
    }

    final defaults = _defaultsFromExisting(existingConfig);
    final explicitConfigPath = _globalConfigPath();

    _writeLine('');
    _writeLine('DartClaw Setup');
    _writeLine('──────────────');
    _writeLine('Quick-track wizard. Press Enter to accept defaults shown in (parentheses).');
    _writeLine('');

    final instanceName = _logger.prompt(
      'Instance name',
      defaultValue: argResults!.wasParsed('instance-name')
          ? argResults!['instance-name'] as String
          : defaults.instanceName,
    );
    final instanceDir = _logger.prompt(
      'Instance directory',
      defaultValue: argResults!.wasParsed('instance-dir')
          ? argResults!['instance-dir'] as String
          : defaults.instanceDir,
    );

    final preselectedProviders = ((argResults!['provider'] as List<String>?) ?? const <String>[]).toSet().toList(
      growable: false,
    );
    final selectedDefaults = preselectedProviders.isEmpty ? defaults.providers : preselectedProviders;

    late bool claudeEnabled;
    late bool codexEnabled;
    while (true) {
      claudeEnabled = _logger.confirm('Enable Claude provider?', defaultValue: selectedDefaults.contains('claude'));
      codexEnabled = _logger.confirm('Enable Codex provider?', defaultValue: selectedDefaults.contains('codex'));
      if (claudeEnabled || codexEnabled) {
        break;
      }
      _logger.err('Select at least one provider.');
    }

    final providers = <String>[if (claudeEnabled) 'claude', if (codexEnabled) 'codex'];
    final authMethods = <String, String>{};
    final models = <String, String>{};

    if (claudeEnabled) {
      authMethods['claude'] = _logger.chooseOne<String>(
        'Claude auth method',
        choices: ['oauth', 'env'],
        defaultValue: _providerArgOrDefault('claude', defaults.authMethods['claude'] ?? 'oauth'),
        display: (value) => value == 'oauth' ? 'oauth  (use claude CLI login)' : 'env    (read ANTHROPIC_API_KEY)',
      );
      models['claude'] = _logger.chooseOne<String>(
        'Claude model',
        choices: ['opus', 'sonnet', 'haiku'],
        defaultValue: _providerModelOption('claude') ?? defaults.models['claude'] ?? 'sonnet',
      );
    }

    if (codexEnabled) {
      authMethods['codex'] = _logger.chooseOne<String>(
        'Codex auth method',
        choices: ['oauth', 'env'],
        defaultValue: _providerArgOrDefault('codex', defaults.authMethods['codex'] ?? 'oauth'),
        display: (value) => value == 'oauth' ? 'oauth  (use codex login)' : 'env    (read CODEX_API_KEY)',
      );
      models['codex'] = _logger
          .prompt(
            'Codex model',
            defaultValue: _providerModelOption('codex') ?? defaults.models['codex'] ?? 'gpt-5.6-sol',
          )
          .trim();
    }

    final primaryProvider = providers.length == 1
        ? providers.single
        : _logger.chooseOne<String>(
            'Primary provider',
            choices: providers,
            defaultValue: providers.contains(defaults.primaryProvider) ? defaults.primaryProvider : providers.first,
          );

    final port = await _promptPort(initial: _resolvePort(defaults.port));
    final gatewayAuthMode = _logger.chooseOne<String>(
      'HTTP gateway auth',
      choices: ['token', 'none'],
      defaultValue: argResults!.wasParsed('gateway-auth')
          ? argResults!['gateway-auth'] as String
          : defaults.gatewayAuthMode,
      display: (value) => value == 'token' ? 'token  (require bearer token)' : 'none   (no HTTP authentication)',
    );
    final track = _logger.chooseOne<String>(
      'Setup depth',
      choices: ['quick', 'full'],
      defaultValue: argResults!['track'] as String,
      display: (value) =>
          value == 'quick' ? 'quick  (core options only)' : 'full   (channels + advanced runtime options)',
    );
    _writeLine('');

    final guardConfig = _guardConfigForSetup(existingConfig, instanceDir);
    if (track == 'quick') {
      final disableContentGuard = argResults!['no-content-guard'] as bool;
      final contentGuardEnabled = !disableContentGuard && (guardConfig?.security.contentGuardEnabled ?? true);
      return SetupState(
        instanceName: instanceName,
        instanceDir: instanceDir,
        configPath: explicitConfigPath,
        provider: primaryProvider,
        authMethod: _requireAuthMethod(authMethods, primaryProvider),
        model: models[primaryProvider],
        providers: providers,
        providerAuthMethods: authMethods,
        providerModels: models,
        port: port,
        gatewayAuthMode: gatewayAuthMode,
        contentGuardEnabled: disableContentGuard ? false : null,
        contentGuardModel: contentGuardEnabled
            ? _resolveGuardModel(guardConfig, primaryProvider, interactive: true)
            : null,
        contentGuardProvider: contentGuardEnabled
            ? _configuredGuardProvider(guardConfig, authMethods, wizardDefaults: defaults)
            : null,
      );
    }

    return _runFullTrackWizard(
      instanceName: instanceName,
      instanceDir: instanceDir,
      providers: providers,
      primaryProvider: primaryProvider,
      authMethods: authMethods,
      models: models,
      port: port,
      gatewayAuthMode: gatewayAuthMode,
      configPath: explicitConfigPath,
      defaults: defaults,
      guardConfig: guardConfig,
    );
  }

  Future<SetupState> _runWorkflowWizard(DartclawConfig? existingConfig) async {
    final defaults = _workflowDefaultsFromExisting(existingConfig);
    final explicitConfigPath = _globalConfigPath();

    _writeLine('');
    _writeLine('DartClaw Workflow Setup');
    _writeLine('───────────────────────');
    _writeLine('Quick setup for running workflows standalone. Press Enter to accept defaults.');
    _writeLine('');

    final provider = _logger.chooseOne<String>(
      'AI provider',
      choices: ['claude', 'codex'],
      defaultValue: argResults!.wasParsed('provider') ? (argResults!['provider'] as List<String>).first : 'claude',
    );
    final authMethod = _logger.chooseOne<String>(
      provider == 'codex' ? 'Codex auth method' : 'Claude auth method',
      choices: ['oauth', 'env'],
      defaultValue: _providerArgOrDefault(provider, defaults.authMethods[provider] ?? 'oauth'),
      display: (value) => switch ((provider, value)) {
        ('codex', 'oauth') => 'oauth  (use codex login)',
        ('codex', _) => 'env    (read CODEX_API_KEY)',
        (_, 'oauth') => 'oauth  (use claude CLI login)',
        _ => 'env    (read ANTHROPIC_API_KEY)',
      },
    );
    final model = provider == 'codex'
        ? _logger
              .prompt(
                'Codex model',
                defaultValue: _providerModelOption('codex') ?? defaults.models['codex'] ?? 'gpt-5.6-sol',
              )
              .trim()
        : _logger.chooseOne<String>(
            'Claude model',
            choices: ['sonnet', 'opus', 'haiku'],
            defaultValue: _providerModelOption('claude') ?? defaults.models['claude'] ?? 'sonnet',
          );
    final instanceDir = _logger.prompt(
      'Config folder (where DartClaw stores its data)',
      defaultValue: argResults!.wasParsed('instance-dir')
          ? argResults!['instance-dir'] as String
          : defaults.instanceDir,
    );
    _writeLine('');

    final guardConfig = _guardConfigForSetup(existingConfig, instanceDir);
    final disableContentGuard = argResults!['no-content-guard'] as bool;
    final contentGuardEnabled = !disableContentGuard && (guardConfig?.security.contentGuardEnabled ?? true);
    return SetupState(
      instanceName: defaults.instanceName,
      instanceDir: instanceDir,
      configPath: explicitConfigPath,
      provider: provider,
      authMethod: authMethod,
      model: model,
      providers: [provider],
      providerAuthMethods: {provider: authMethod},
      providerModels: {provider: model},
      port: defaults.port,
      gatewayAuthMode: defaults.gatewayAuthMode,
      workflowTrack: true,
      contentGuardEnabled: disableContentGuard ? false : null,
      contentGuardModel: contentGuardEnabled ? _resolveGuardModel(guardConfig, provider, interactive: true) : null,
      contentGuardProvider: contentGuardEnabled
          ? _configuredGuardProvider(guardConfig, {provider: authMethod}, wizardDefaults: defaults)
          : null,
    );
  }

  Future<SetupState> _runFullTrackWizard({
    required String instanceName,
    required String instanceDir,
    String? configPath,
    required List<String> providers,
    required String primaryProvider,
    required Map<String, String> authMethods,
    required Map<String, String> models,
    required int port,
    required String gatewayAuthMode,
    required _SetupDefaults defaults,
    required DartclawConfig? guardConfig,
  }) async {
    _writeLine('Full-track setup — channels and advanced options.');
    _writeLine('Press Enter to accept defaults. Pairing and linking steps are deferred until after setup.');
    _writeLine('');

    final whatsappEnabled = _logger.confirm(
      'Enable WhatsApp channel?',
      defaultValue: argResults!.wasParsed('whatsapp') ? argResults!['whatsapp'] as bool : defaults.whatsappEnabled,
    );
    String? gowaExecutable;
    int? gowaPort;
    if (whatsappEnabled) {
      gowaExecutable = _logger.prompt(
        '  GOWA sidecar executable',
        defaultValue: argResults!['gowa-executable'] as String? ?? defaults.gowaExecutable ?? 'whatsapp',
      );
      final gowaPortStr = _logger.prompt(
        '  GOWA HTTP API port',
        defaultValue: argResults!['gowa-port'] as String? ?? '${defaults.gowaPort ?? 3000}',
      );
      gowaPort = int.tryParse(gowaPortStr.trim()) ?? 3000;
      _writeLine('');
    }

    final signalEnabled = _logger.confirm(
      'Enable Signal channel?',
      defaultValue: argResults!.wasParsed('signal') ? argResults!['signal'] as bool : defaults.signalEnabled,
    );
    String? signalPhoneNumber;
    String? signalExecutable;
    if (signalEnabled) {
      signalPhoneNumber = _logger.prompt(
        '  Phone number',
        defaultValue: argResults!['signal-phone'] as String? ?? defaults.signalPhoneNumber ?? '',
      );
      signalExecutable = _logger.prompt(
        '  signal-cli executable',
        defaultValue: argResults!['signal-executable'] as String? ?? defaults.signalExecutable ?? 'signal-cli',
      );
      _writeLine('');
    }

    final googleChatEnabled = _logger.confirm(
      'Enable Google Chat channel?',
      defaultValue: argResults!.wasParsed('google-chat')
          ? argResults!['google-chat'] as bool
          : defaults.googleChatEnabled,
    );
    String? googleChatServiceAccount;
    String? googleChatAudienceType;
    String? googleChatAudience;
    if (googleChatEnabled) {
      googleChatServiceAccount = _logger.prompt(
        '  Service-account JSON path',
        defaultValue: argResults!['google-chat-service-account'] as String? ?? defaults.googleChatServiceAccount ?? '',
      );
      googleChatAudienceType = _logger.chooseOne<String>(
        '  JWT audience type',
        choices: ['app-url', 'project-number'],
        defaultValue:
            argResults!['google-chat-audience-type'] as String? ?? defaults.googleChatAudienceType ?? 'app-url',
      );
      googleChatAudience = _logger.prompt(
        '  JWT audience value',
        defaultValue: argResults!['google-chat-audience'] as String? ?? defaults.googleChatAudience ?? '',
      );
      _writeLine('');
    }

    final containerEnabled = _logger.confirm(
      'Enable Docker container isolation?',
      defaultValue: argResults!.wasParsed('container')
          ? argResults!['container'] as bool
          : defaults.containerEnabled ?? false,
    );
    String? containerImage;
    if (containerEnabled) {
      containerImage = _logger.prompt(
        '  Docker image',
        defaultValue: argResults!['container-image'] as String? ?? defaults.containerImage ?? 'dartclaw-agent:latest',
      );
    }

    final contentGuardEnabled = !(argResults!['no-content-guard'] as bool)
        ? _logger.confirm('Enable content guard?', defaultValue: guardConfig?.security.contentGuardEnabled ?? true)
        : false;
    if (!contentGuardEnabled) {
      _logger.warn('Content guard disabled — not recommended for channel deployments.');
    }

    _writeLine('');

    return SetupState(
      instanceName: instanceName,
      instanceDir: instanceDir,
      configPath: configPath,
      provider: primaryProvider,
      authMethod: _requireAuthMethod(authMethods, primaryProvider),
      model: models[primaryProvider],
      providers: providers,
      providerAuthMethods: authMethods,
      providerModels: models,
      port: port,
      gatewayAuthMode: gatewayAuthMode,
      manageAdvancedSettings: true,
      whatsappEnabled: whatsappEnabled,
      gowaExecutable: gowaExecutable,
      gowaPort: gowaPort,
      signalEnabled: signalEnabled,
      signalPhoneNumber: signalPhoneNumber,
      signalExecutable: signalExecutable,
      googleChatEnabled: googleChatEnabled,
      googleChatServiceAccount: googleChatServiceAccount,
      googleChatAudienceType: googleChatAudienceType,
      googleChatAudience: googleChatAudience,
      containerEnabled: containerEnabled,
      containerImage: containerImage,
      contentGuardEnabled: contentGuardEnabled,
      contentGuardModel: contentGuardEnabled
          ? _resolveGuardModel(guardConfig, primaryProvider, interactive: true)
          : null,
      contentGuardProvider: contentGuardEnabled
          ? _configuredGuardProvider(guardConfig, authMethods, wizardDefaults: defaults)
          : null,
    );
  }

  DartclawConfig? _guardConfigForSetup(DartclawConfig? existingConfig, String instanceDir) =>
      _globalConfigPath() != null ? existingConfig : _loadExistingConfig(p.join(instanceDir, 'dartclaw.yaml'));

  SetupGuardProvider? _configuredGuardProvider(
    DartclawConfig? config,
    Map<String, String> authMethods, {
    _SetupDefaults? wizardDefaults,
    String? legacyAuthOption,
  }) {
    if (config == null) return null;
    final id = config.security.contentGuardProvider;
    if (id == null) return null;
    final target = resolveProviderTarget(config, id);
    final family = target.family;
    final guardEntry = config.providers[id];
    final implicitExecutable = id == config.agent.provider && guardEntry == null ? target.executable : null;
    final familyEntry = config.providers[family];
    final authOption = _providerAuthOption(family) ?? legacyAuthOption;
    final authMethod = authMethods[family];
    final choseAuth =
        authOption != null || (wizardDefaults != null && authMethod != (wizardDefaults.authMethods[family] ?? 'oauth'));
    var authUpdate = GuardProviderAuthUpdate.preserve;
    if (choseAuth &&
        authMethod != null &&
        (authMethod == 'env' || authMethod != _configuredProviderAuthMethod(config, family))) {
      // The legacy OAuth choice cannot remove a key still required by typed auth.
      final keepCredential =
          authMethod == 'oauth' &&
          (guardEntry?.auth == ProviderAuth.apiKey || familyEntry?.auth == ProviderAuth.apiKey);
      authUpdate = keepCredential ? GuardProviderAuthUpdate.methodOnly : GuardProviderAuthUpdate.methodAndCredential;
    }
    return (
      id: id,
      family: family,
      implicitExecutable: implicitExecutable,
      retainedExecutables: {if (guardEntry != null || implicitExecutable != null) id, if (familyEntry != null) family},
      authUpdate: authUpdate,
    );
  }

  String? _resolveGuardModel(DartclawConfig? config, String primaryProvider, {bool interactive = false}) {
    final provider = config?.security.contentGuardProvider ?? primaryProvider;
    final family = config == null ? ProviderIdentity.family(provider) : resolveProviderTarget(config, provider).family;
    if (family != ProviderIdentity.codex) {
      return null;
    }

    final requested = argResults!['content-guard-model'] as String?;
    if (requested == null && (config?.security.contentGuardModel?.trim().isNotEmpty ?? false)) return null;
    final model = (requested ?? (interactive ? _logger.prompt('Codex content guard model (e.g. gpt-6-luna)') : ''))
        .trim();
    if (model.isEmpty) {
      throw UsageException(
        'The Codex content guard requires guards.content.model. Supply --content-guard-model or --no-content-guard.',
        usage,
      );
    }
    return model;
  }

  Future<int> _promptPort({required int initial}) async {
    var candidate = initial;
    while (true) {
      final input = _logger.prompt('HTTP server port', defaultValue: '$candidate');
      final parsed = int.tryParse(input.trim());
      if (parsed == null || parsed < 1 || parsed > 65535) {
        _logger.err('Invalid port: $input — enter a number between 1 and 65535.');
        continue;
      }
      if (!await _setupChecks.portAvailable(parsed)) {
        final next = parsed + 1;
        _logger.warn('Port $parsed is already in use. Try $next?');
        candidate = next;
        continue;
      }
      return parsed;
    }
  }

  _SetupDefaults _defaultsFromExisting(DartclawConfig? existingConfig) {
    final instanceName = existingConfig?.server.name ?? 'DartClaw';
    final instanceDir = existingConfig?.server.dataDir ?? defaultInstanceDir();
    final providers = existingConfig != null && existingConfig.providers.entries.isNotEmpty
        ? existingConfig.providers.entries.keys.toList(growable: false)
        : [existingConfig?.agent.provider ?? 'claude'];
    final primaryProvider = providers.contains(existingConfig?.agent.provider)
        ? existingConfig!.agent.provider
        : providers.first;
    final authMethods = <String, String>{};
    final models = <String, String>{};

    for (final provider in providers) {
      final entry = existingConfig?.providers[provider];
      final optionModel = entry?.options['model'];

      authMethods[provider] = _configuredProviderAuthMethod(existingConfig, provider);

      if (provider == (existingConfig?.agent.provider ?? primaryProvider)) {
        final primaryModel = existingConfig?.agent.model;
        if (primaryModel != null && primaryModel.isNotEmpty) {
          models[provider] = primaryModel;
        }
      }
      if (!models.containsKey(provider) && optionModel is String && optionModel.isNotEmpty) {
        models[provider] = optionModel;
      }
    }

    final whatsapp = existingConfig?.channels.channelConfigs['whatsapp'];
    final signal = existingConfig?.channels.channelConfigs['signal'];
    final googleChat = existingConfig?.channels.channelConfigs['google_chat'];
    final googleChatAudience = googleChat?['audience'];

    return (
      instanceName: instanceName,
      instanceDir: instanceDir,
      providers: providers,
      primaryProvider: primaryProvider,
      authMethods: authMethods,
      models: models,
      port: existingConfig?.server.port ?? 3333,
      gatewayAuthMode: existingConfig?.gateway.authMode ?? 'token',
      whatsappEnabled: whatsapp?['enabled'] == true,
      gowaExecutable: whatsapp?['gowa_executable'] as String?,
      gowaPort: whatsapp?['gowa_port'] as int?,
      signalEnabled: signal?['enabled'] == true,
      signalPhoneNumber: signal?['phone_number'] as String?,
      signalExecutable: signal?['executable'] as String?,
      googleChatEnabled: googleChat?['enabled'] == true,
      googleChatServiceAccount: googleChat?['service_account'] as String?,
      googleChatAudienceType: googleChatAudience is Map ? googleChatAudience['type'] as String? : null,
      googleChatAudience: googleChatAudience is Map ? googleChatAudience['value'] as String? : null,
      containerEnabled: existingConfig?.container.enabled,
      containerImage: existingConfig?.container.image,
    );
  }

  _SetupDefaults _workflowDefaultsFromExisting(DartclawConfig? existingConfig) {
    final base = _defaultsFromExisting(existingConfig);
    return (
      instanceName: base.instanceName,
      instanceDir: p.join(_currentDirectory ?? '.', '.dartclaw'),
      providers: base.providers.isEmpty ? const ['claude'] : base.providers,
      primaryProvider: base.primaryProvider,
      authMethods: base.authMethods,
      models: base.models,
      port: base.port,
      gatewayAuthMode: base.gatewayAuthMode,
      whatsappEnabled: false,
      gowaExecutable: base.gowaExecutable,
      gowaPort: base.gowaPort,
      signalEnabled: false,
      signalPhoneNumber: base.signalPhoneNumber,
      signalExecutable: base.signalExecutable,
      googleChatEnabled: false,
      googleChatServiceAccount: base.googleChatServiceAccount,
      googleChatAudienceType: base.googleChatAudienceType,
      googleChatAudience: base.googleChatAudience,
      containerEnabled: null,
      containerImage: base.containerImage,
    );
  }

  String _configuredProviderAuthMethod(DartclawConfig? config, String provider) {
    final option = config?.providers[provider]?.options['auth_method'];
    if (option is String && option.isNotEmpty) return option;
    final credentialName = provider == 'codex' ? 'openai' : 'anthropic';
    final credential = config?.credentials[credentialName];
    return credential != null && credential.isPresent ? 'env' : 'oauth';
  }

  String? _providerAuthOption(String provider) {
    return switch (provider) {
      'codex' => argResults!['auth-codex'] as String?,
      _ => argResults!['auth-claude'] as String?,
    };
  }

  String _providerArgOrDefault(String provider, String fallback) {
    return _providerAuthOption(provider) ?? fallback;
  }

  String? _providerModelOption(String provider) {
    return switch (provider) {
      'codex' => argResults!['model-codex'] as String?,
      _ => argResults!['model-claude'] as String?,
    };
  }

  int _resolvePort(int fallback) {
    final portArg = argResults!['port'] as String?;
    if (portArg == null) {
      return fallback;
    }
    final parsed = int.tryParse(portArg);
    if (parsed == null || parsed < 1 || parsed > 65535) {
      throw UsageException('Invalid --port value: $portArg (must be 1–65535)', usage);
    }
    return parsed;
  }

  void _printDeferredNextSteps(SetupState state) {
    final lines = <String>[
      if (state.whatsappEnabled) 'WhatsApp pairing: start the server, then scan the QR code shown in the logs.',
      if (state.signalEnabled)
        'Signal linking: open http://localhost:${state.port}/signal/pairing after the server is up and scan the QR code.',
      if (state.googleChatEnabled)
        'Google Chat: register the webhook after startup at http://host:${state.port}/integrations/googlechat.',
    ];
    if (lines.isEmpty) {
      return;
    }

    _writeLine('');
    _writeLine('Next steps still required:');
    for (final line in lines) {
      _writeLine('  - $line');
    }
  }

  DartclawConfig? _loadExistingConfig(String? configPath) => _loadConfig(configPath);

  String? _globalConfigPath() {
    final results = globalResults;
    if (results == null) {
      return null;
    }
    try {
      return results['config'] as String?;
    } on ArgumentError {
      return null;
    }
  }

  static DartclawConfig? _defaultLoadConfig(String? configPath, Map<String, String>? environment) {
    try {
      return loadCliConfig(configPath: configPath, env: environment);
    } catch (_) {
      return null; // Config parse failure at init time — proceed without existing config.
    }
  }

  Future<String> _resolveBinPath() async {
    final command = Platform.isWindows ? 'where' : 'which';
    try {
      final result = await Process.run(command, ['dartclaw']);
      if (result.exitCode == 0) {
        final resolved = result.stdout.toString().trim();
        if (resolved.isNotEmpty) {
          return resolved.split('\n').first.trim();
        }
      }
    } catch (_) {} // `where`/`which` not available — fall back to plain 'dartclaw'.
    return 'dartclaw';
  }

  String? _detectSourceDir() {
    final cwd = _currentDirectory ?? Directory.current.path;
    if (Directory('$cwd/packages/dartclaw_runtime/lib/src/templates').existsSync() &&
        Directory('$cwd/packages/dartclaw_runtime/lib/src/static').existsSync()) {
      return cwd;
    }
    return null;
  }
}

class InitCommand extends _InitImpl {
  @override
  String get name => 'init';

  new({
    super.workflowOnly,
    super.logger,
    super.setupChecks,
    super.applySetup,
    super.launchSetup,
    super.startServer,
    super.waitForServer,
    super.writeLine,
    super.hasTerminal,
    super.loadConfig,
    super.serviceBackend,
    super.provisionDatabase,
    super.environment,
    super.readSecret,
    super.localPostgres,
    super.currentDirectory,
  });
}

class SetupAliasCommand extends _InitImpl {
  @override
  String get name => 'setup';

  new({
    super.workflowOnly,
    super.logger,
    super.setupChecks,
    super.applySetup,
    super.launchSetup,
    super.startServer,
    super.waitForServer,
    super.writeLine,
    super.hasTerminal,
    super.loadConfig,
    super.serviceBackend,
    super.provisionDatabase,
    super.environment,
    super.readSecret,
    super.localPostgres,
    super.currentDirectory,
  });

  @override
  Future<void> run() async {
    stderr.writeln(
      'Note: "dartclaw setup" is an alias for "dartclaw init". '
      'Use "dartclaw init" going forward.',
    );
    await super.run();
  }
}
