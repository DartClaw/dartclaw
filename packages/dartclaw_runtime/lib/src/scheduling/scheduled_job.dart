import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:collection/collection.dart';
import 'package:dartclaw_core/dartclaw_core.dart' show EvidenceDrop, PromptJobRunDetails;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:path/path.dart' as p;

import 'cron_parser.dart';
import 'delivery.dart';

/// Scheduling strategy for a job.
enum ScheduleType { cron, interval, once }

/// The execution mode for a scheduled job.
enum ScheduledJobType { prompt, task, shell }

/// The directory a shell job publishes its stdout to.
enum ShellJobOutputTarget { feeds, inbox }

/// Default wall-clock ceiling for one `type: shell` firing.
const Duration defaultShellJobTimeout = Duration(seconds: 300);

/// Variable names a shell entry's `env` may declare.
final _shellEnvVarName = RegExp(r'^[A-Z_][A-Z0-9_]*$');

/// Keys a `type: shell` entry may not carry, each belonging to a kind that runs
/// a model turn.
const _shellForbiddenKeys = ['delivery', 'prompt', 'task', 'model', 'effort', 'webhook_url', 'allowed_tools'];

/// The synthetic root a shell entry's `output` is checked for containment
/// against, so the rule is decided once here and the composer only joins.
final _feedsRoot = ShellJobOutputTarget.feeds.name;

/// What a `type: shell` entry declares: the command to run, the credentials to
/// present it, where its stdout lands, and how long it may take.
///
/// Parsed without any [CredentialsConfig]: `env` values name credentials
/// entries and are resolved where the secrets are held, which is what lets the
/// scheduling page parse an entry it must render but must never read a secret
/// for.
class ShellJobDefinition {
  /// Argument vector, executable first and absolute.
  final List<String> command;

  /// Environment variable name → `credentials.<name>` entry name.
  final Map<String, String> env;

  /// Where stdout lands, relative to [outputTarget].
  final String output;

  /// The feeds directory or the workspace knowledge inbox.
  final ShellJobOutputTarget outputTarget;

  /// Wall-clock ceiling for one firing.
  final Duration timeout;

  /// Whether the entry is loaded at all.
  final bool enabled;

  const new({
    required this.command,
    required this.env,
    required this.output,
    this.outputTarget = ShellJobOutputTarget.feeds,
    required this.timeout,
    required this.enabled,
  });

  static const _commandEquality = ListEquality<String>();
  static const _envEquality = MapEquality<String, String>();

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ShellJobDefinition &&
          _commandEquality.equals(command, other.command) &&
          _envEquality.equals(env, other.env) &&
          output == other.output &&
          outputTarget == other.outputTarget &&
          timeout == other.timeout &&
          enabled == other.enabled;

  @override
  int get hashCode =>
      Object.hash(_commandEquality.hash(command), _envEquality.hash(env), output, outputTarget, timeout, enabled);
}

/// Callback for built-in jobs that execute directly without an agent turn.
typedef JobCallback = Future<String> Function();

/// Composes a prompt job's prompt when it fires, for jobs whose prompt depends
/// on state captured at fire time rather than on a static [ScheduledJob.prompt].
///
/// Receives the resolved cron session ID so a composition can bind per-run
/// authority to that session. The returned `release` drops whatever authority
/// the composition established; [ScheduleService] runs it once the turn has an
/// outcome, whatever that outcome is.
typedef JobPromptComposer = Future<({String prompt, Future<void> Function()? release})> Function(String sessionId);

/// Resolves a built-in job's prompt when it fires.
///
/// Returning `null` ends the fire quietly: no turn is started, no session is
/// created, and the fire consumes no retry attempt.
typedef JobPromptResolver = Future<String?> Function();

/// A scheduled job definition parsed from config.
///
/// Jobs execute in one of two modes:
/// - **Prompt-based** (user-configured): sends [prompt] through the agent turn
///   system via `TurnManager`.
/// - **Callback-based** (built-in): acquires the cron session, then runs
///   [onExecute] directly without an agent turn. Used for internal tasks like
///   memory pruning.
///
/// A built-in prompt job may replace its static [prompt] with a fire-time
/// [promptResolver] and ask for a fresh session per fire via [perFireSession].
/// Neither has a YAML surface.
class ScheduledJob {
  final String id;
  final String? configDigest;
  bool get canRotate => !perFireSession && scheduleType != ScheduleType.once;

  String get sessionKey => SessionKey.cronSession(jobId: sessionJobId);
  String get sessionJobId => effectiveJobId(id, workspace);
  static String effectiveJobId(String id, AgentWorkspace? workspace) {
    return workspace == null ? id : '$id:workspace-${digestWorkspace(workspace)}';
  }

  static String digestWorkspace(AgentWorkspace binding) =>
      sha256.convert(utf8.encode('${binding.storagePrincipal}\u0000${binding.directory}')).toString();

  static String digest(Object? value) => sha256.convert(utf8.encode(jsonEncode(value))).toString();

  String get definition =>
      configDigest ??
      digest([
        id,
        jobType.name,
        prompt,
        scheduleType.name,
        cronExpression?.expression,
        intervalMinutes,
        onceAt?.toUtc().toIso8601String(),
        retryAttempts,
        retryDelaySeconds,
        model,
        effort,
        allowedTools,
        taskDefinition?.toJson(),
        shellDefinition?.command,
        shellDefinition?.output,
        workspace?.storagePrincipal,
        workspace?.directory,
        destination,
      ]);

  String get destination => digest([deliveryMode.name, webhookUrl]);
  final String prompt;
  final ScheduleType scheduleType;
  final CronExpression? cronExpression;
  final int? intervalMinutes;
  final DateTime? onceAt;
  final DeliveryMode deliveryMode;
  final String? webhookUrl;
  final int retryAttempts;
  final int retryDelaySeconds;

  /// The execution mode for this job.
  final ScheduledJobType jobType;

  /// Optional model override (e.g. 'claude-opus-4-5').
  final String? model;

  /// Optional effort level override (e.g. 'high', 'low').
  final String? effort;

  /// Optional session-local tool allowlist for built-in prompt jobs.
  final List<String>? allowedTools;

  /// Pinned workspace for a built-in job owned by one configured agent.
  final AgentWorkspace? workspace;

  /// When [jobType] is [ScheduledJobType.task], the task definition to create.
  final ScheduledTaskDefinition? taskDefinition;

  /// When [jobType] is [ScheduledJobType.shell], what the firing runs.
  final ShellJobDefinition? shellDefinition;

  /// If non-null, the job runs this callback directly instead of dispatching
  /// through the agent turn system. The returned string is the job result.
  final JobCallback? onExecute;

  /// An on-demand or daily built-in fire whose record contains metrics only.
  final Future<PromptJobRunDetails> Function(Future<void> stopped)? auditedFire;

  /// If non-null, builds this job's prompt at each fire instead of using
  /// [prompt]. Only consulted for prompt jobs ([onExecute] is null).
  final JobPromptComposer? composePrompt;

  /// If non-null, resolves the prompt when the job fires instead of using
  /// [prompt]; returning `null` skips the fire without failing it.
  final JobPromptResolver? promptResolver;

  /// Whether each fire runs in its own session rather than the shared cron one.
  final bool perFireSession;

  /// Whether this job came from `scheduling.jobs` rather than from the runtime.
  ///
  /// [ScheduleService.replaceConfigJobs] diffs only these, so a built-in job
  /// survives every live application of a config write.
  final bool isConfigDeclared;

  new({
    required this.id,
    this.configDigest,
    this.prompt = '',
    required this.scheduleType,
    this.cronExpression,
    this.intervalMinutes,
    this.onceAt,
    this.deliveryMode = DeliveryMode.none,
    this.webhookUrl,
    this.retryAttempts = 0,
    this.retryDelaySeconds = 60,
    this.jobType = ScheduledJobType.prompt,
    this.model,
    this.effort,
    this.allowedTools,
    this.workspace,
    this.taskDefinition,
    this.shellDefinition,
    this.onExecute,
    this.auditedFire,
    this.composePrompt,
    this.promptResolver,
    this.perFireSession = false,
    this.isConfigDeclared = false,
  });

  /// Parses a job from a YAML config map.
  ///
  /// Optional [warnings] list receives non-fatal parse warnings (e.g. from
  /// parsing a nested [ScheduledTaskDefinition]).
  factory fromConfig(Map<String, dynamic> config, [List<String>? warnings]) {
    final id = SchedulingConfig.configuredJobId(config) as String? ?? '';
    if (id.isEmpty) throw FormatException('Job missing "id"');

    final jobTypeStr = config['type'] as String? ?? 'prompt';
    final jobType = switch (jobTypeStr) {
      'task' => ScheduledJobType.task,
      'shell' => ScheduledJobType.shell,
      _ => ScheduledJobType.prompt,
    };

    final prompt = config['prompt'] as String? ?? '';
    if (jobType == ScheduledJobType.prompt && prompt.isEmpty) {
      throw FormatException('Job "$id" missing "prompt"');
    }

    final scheduleRaw = config['schedule'];
    final schedule = switch (scheduleRaw) {
      String expr when expr.trim().isNotEmpty => <String, dynamic>{'type': 'cron', 'expression': expr.trim()},
      Map<String, dynamic> map => map,
      Map<Object?, Object?> map => {for (final entry in map.entries) entry.key.toString(): entry.value},
      _ => <String, dynamic>{},
    };
    final typeStr = schedule['type'] as String? ?? 'cron';

    ScheduleType scheduleType;
    CronExpression? cronExpression;
    int? intervalMinutes;
    DateTime? onceAt;

    switch (typeStr) {
      case 'cron':
        scheduleType = ScheduleType.cron;
        final expr = schedule['expression'] as String?;
        if (expr == null || expr.isEmpty) throw FormatException('Job "$id" missing cron expression');
        cronExpression = CronExpression.parse(expr);
      case 'interval':
        scheduleType = ScheduleType.interval;
        intervalMinutes = schedule['minutes'] as int?;
        if (intervalMinutes == null || intervalMinutes < 1) {
          throw FormatException('Job "$id" invalid interval minutes');
        }
      case 'once':
        scheduleType = ScheduleType.once;
        final atStr = schedule['at'] as String?;
        if (atStr == null) throw FormatException('Job "$id" missing "at" for one-time schedule');
        onceAt = DateTime.tryParse(atStr);
        if (onceAt == null) throw FormatException('Job "$id" invalid "at" datetime: $atStr');
      default:
        throw FormatException('Job "$id" unknown schedule type: $typeStr');
    }

    final deliveryStr = config['delivery'] as String? ?? 'none';
    final deliveryMode = DeliveryMode.values.asNameMap()[deliveryStr] ?? DeliveryMode.none;

    final webhookUrl = config['webhook_url'] as String?;
    final retry = switch (config['retry']) {
      null => const <Object?, Object?>{},
      final Map<Object?, Object?> map => map,
      _ => throw FormatException('Job "$id" invalid "retry": must be a map'),
    };

    final model = config['model'] as String?;
    final effort = config['effort'] as String?;

    final shellDefinition = jobType == ScheduledJobType.shell ? _parseShellDefinition(id, config, scheduleType) : null;

    ScheduledTaskDefinition? taskDefinition;
    if (jobType == ScheduledJobType.task) {
      final taskRaw = config['task'];
      if (taskRaw == null) {
        throw FormatException('Job "$id" (type: task) missing "task" section');
      }
      // Extract the bare cron expression from the already-parsed schedule map.
      final cronExpr = schedule['expression'] as String?;
      final localWarnings = warnings ?? <String>[];
      final syntheticYaml = <dynamic, dynamic>{
        'id': id,
        'schedule': cronExpr ?? '',
        'enabled': config['enabled'] ?? true,
        'task': taskRaw,
      };
      taskDefinition = ScheduledTaskDefinition.fromYaml(syntheticYaml, localWarnings);
      if (taskDefinition == null) {
        throw FormatException('Job "$id" has invalid task definition');
      }
    }

    return ScheduledJob(
      id: id,
      configDigest: digest(config),
      prompt: prompt,
      scheduleType: scheduleType,
      cronExpression: cronExpression,
      intervalMinutes: intervalMinutes,
      onceAt: onceAt,
      deliveryMode: deliveryMode,
      webhookUrl: webhookUrl,
      retryAttempts: _retryInt(id, retry, 'attempts') ?? 0,
      retryDelaySeconds: _retryInt(id, retry, 'delay_seconds') ?? 60,
      jobType: jobType,
      model: model,
      effort: effort,
      taskDefinition: taskDefinition,
      shellDefinition: shellDefinition,
      isConfigDeclared: true,
    );
  }

  static int? _retryInt(String id, Map<Object?, Object?> retry, String key) => switch (retry[key]) {
    null => null,
    final int value => value,
    _ => throw FormatException('Job "$id" invalid "retry.$key": must be an integer'),
  };

  /// Parses the `type: shell` half of [config], refusing every shape error.
  ///
  /// Throws a [FormatException] naming the offending field rather than
  /// defaulting or repairing one: an entry that runs a different command than
  /// the operator wrote is worse than one that does not load.
  static ShellJobDefinition _parseShellDefinition(String id, Map<String, dynamic> config, ScheduleType scheduleType) {
    // A one-time job removes its own entry once its instant is behind it, and
    // that removal goes through `ScheduleMutationService.commit` rather than
    // the file-only refusal in `commitAndApply`. A shell entry exists only by
    // editing dartclaw.yaml, so a Run button deleting the operator's block is
    // not a form this kind may take.
    if (scheduleType == ScheduleType.once) {
      throw FormatException('Job "$id" invalid "schedule": a shell job cannot be one-time');
    }
    for (final key in _shellForbiddenKeys) {
      if (config.containsKey(key)) {
        throw FormatException('Job "$id" (type: shell) must not carry "$key"');
      }
    }

    final rawCommand = config['command'];
    if (rawCommand is! List || rawCommand.isEmpty) {
      throw FormatException('Job "$id" (type: shell) missing "command"');
    }
    final command = <String>[];
    for (final argument in rawCommand) {
      if (argument is! String) {
        throw FormatException('Job "$id" invalid "command": every argument must be a string');
      }
      command.add(argument);
    }
    if (!p.isAbsolute(command.first)) {
      throw FormatException('Job "$id" invalid "command": the executable "${command.first}" must be an absolute path');
    }

    final rawEnv = config['env'];
    final env = <String, String>{};
    if (rawEnv != null) {
      if (rawEnv is! Map) throw FormatException('Job "$id" invalid "env": must be a map');
      for (final entry in rawEnv.entries) {
        final name = entry.key.toString();
        if (!_shellEnvVarName.hasMatch(name)) {
          throw FormatException('Job "$id" invalid "env" key "$name": must match ${_shellEnvVarName.pattern}');
        }
        final value = entry.value;
        if (value is! String) {
          throw FormatException('Job "$id" invalid "env" value for "$name": must name a credentials entry');
        }
        env[name] = value;
      }
    }

    final output = config['output'];
    if (output is! String || output.trim().isEmpty) {
      throw FormatException('Job "$id" (type: shell) missing "output"');
    }
    const inboxPrefix = 'inbox:';
    final outputTarget = output.startsWith(inboxPrefix) ? ShellJobOutputTarget.inbox : ShellJobOutputTarget.feeds;
    final outputPath = outputTarget == ShellJobOutputTarget.inbox ? output.substring(inboxPrefix.length) : output;
    if (outputTarget == ShellJobOutputTarget.inbox) {
      if (outputPath.length <= EvidenceDrop.suffix.length ||
          !outputPath.toLowerCase().endsWith(EvidenceDrop.suffix) ||
          outputPath.contains(RegExp(r'[/\\:\x00]'))) {
        throw FormatException('Job "$id" invalid "output": "$output" must name one ${EvidenceDrop.suffix} file');
      }
    } else if (p.posix.isAbsolute(output) || p.windows.isAbsolute(output)) {
      throw FormatException('Job "$id" invalid "output": "$output" must be relative to $_feedsRoot/');
    } else if (!p.posix.isWithin(_feedsRoot, p.posix.normalize(p.posix.join(_feedsRoot, output))) ||
        !p.windows.isWithin(_feedsRoot, p.windows.normalize(p.windows.join(_feedsRoot, output)))) {
      throw FormatException('Job "$id" invalid "output": "$output" resolves outside $_feedsRoot/');
    }

    final timeoutSeconds = config['timeout_seconds'];
    if (timeoutSeconds != null && (timeoutSeconds is! int || timeoutSeconds < 1)) {
      throw FormatException('Job "$id" invalid "timeout_seconds": must be an integer of at least 1');
    }

    return ShellJobDefinition(
      command: List<String>.unmodifiable(command),
      env: Map<String, String>.unmodifiable(env),
      output: outputPath,
      outputTarget: outputTarget,
      timeout: timeoutSeconds == null ? defaultShellJobTimeout : Duration(seconds: timeoutSeconds as int),
      enabled: config['enabled'] as bool? ?? true,
    );
  }
}
