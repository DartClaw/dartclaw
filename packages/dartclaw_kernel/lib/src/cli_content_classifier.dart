import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'content_classification_contract.dart';
import 'content_classifier.dart';
import 'output_schema.dart';
import 'provider_identity.dart';
import 'safe_process.dart';

/// Starts a classifier subprocess; injectable so tests observe the spawn without running a CLI.
typedef ClassifierProcessFactory = Future<Process> Function(
  String executable,
  List<String> arguments, {
  required EnvPolicy env,
  String? workingDirectory,
  Map<String, String>? baseEnvironment,
});

/// Builds the environment for one classification.
///
/// Called once per classification, so a rotated credential reaches the next
/// spawn. A throw fails that classification with
/// [ContentClassifierFailureReason.environment].
typedef ClassifierEnvironmentProvider = Future<ClassifierEnvironment> Function();

/// The complete environment of one classifier spawn, and how to release it.
final class ClassifierEnvironment {
  /// Every variable the child receives; nothing of the DartClaw process is added.
  final Map<String, String> environment;

  /// Releases what building [environment] acquired (a prepared home, a lease on a refresh gate).
  ///
  /// Called after every outcome of the classification that acquired it.
  final Future<void> Function()? dispose;

  /// Creates an environment.
  const new(this.environment, {this.dispose});
}

/// [ContentClassifier] that runs one locked-down `claude` or `codex` CLI spawn per classification.
///
/// It presents only the credential its [ClassifierEnvironmentProvider] puts in
/// the environment, and the spawn holds no capability beyond its answer:
///
/// - Claude: `--print --safe-mode --tools "" --strict-mcp-config --no-session-persistence --model MODEL`,
///   so no tools, MCP servers, CLAUDE.md, skills, plugins, hooks or session
///   files load.
/// - Codex: `exec --ephemeral --sandbox read-only --skip-git-repo-check --ignore-user-config -m MODEL --output-schema FILE`,
///   the schema
///   ([ContentClassificationContract.codexOutputSchema]) bounding the answer to
///   the four labels.
///
/// The child runs in [workingDirectory] with stdin closed, an environment of
/// exactly the provided map minus the Claude nesting-detection variables, and
/// is killed with `SIGKILL` on timeout. Every failure is a
/// [ContentClassifierFailure]; an answer outside the four labels is
/// [ContentClassifierFailureReason.invalidLabel], never a substituted label.
final class CliContentClassifier implements ContentClassifier {
  /// File the Codex output schema is written to, inside [workingDirectory].
  static const schemaFileName = 'content-classification-schema.json';

  // The shared provider environment carries these for agent spawns; a
  // classifier child that inherits them refuses to run as a nested session.
  static const _nestingEnvVars = {'CLAUDECODE', 'CLAUDE_CODE_ENTRYPOINT', 'CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS'};

  static final _codexAnswerSchema = parseOutputSchema(
    ContentClassificationContract.codexOutputSchema,
    yamlPath: 'ContentClassificationContract.codexOutputSchema',
  );

  // A child that exited can leave its pipes open through a descendant; reading
  // them must not stall the classification past its timeout for long.
  static const _outputDrainGrace = Duration(seconds: 2);

  /// Provider family, [ProviderIdentity.claude] or [ProviderIdentity.codex].
  final String family;

  /// Path or command name of the provider CLI.
  final String executable;

  /// Model passed to the CLI.
  final String model;

  /// Directory DartClaw owns that every spawn runs in; created on first use.
  final String workingDirectory;

  final ClassifierEnvironmentProvider _environment;
  final ClassifierProcessFactory _processFactory;
  Future<void>? _prepared;

  /// Creates a classifier for [family]; any family but Claude or Codex throws [ArgumentError].
  new({
    required this.family,
    required this.executable,
    required this.model,
    required this.workingDirectory,
    required ClassifierEnvironmentProvider environment,
    ClassifierProcessFactory? processFactory,
  }) : _environment = environment,
       _processFactory = processFactory ?? SafeProcess.start {
    if (family != ProviderIdentity.claude && family != ProviderIdentity.codex) {
      throw ArgumentError.value(family, 'family', 'content classification runs on claude or codex only');
    }
  }

  bool get _isCodex => family == ProviderIdentity.codex;

  String get _schemaPath => p.join(workingDirectory, schemaFileName);

  @override
  Future<String> classify(String content, {Duration timeout = const Duration(seconds: 15)}) async {
    final ClassifierEnvironment environment;
    try {
      environment = await _environment();
    } on Object catch (error) {
      throw ContentClassifierFailure(ContentClassifierFailureReason.environment, 'classifier environment: $error');
    }
    try {
      return await _spawn(content, environment.environment, timeout);
    } finally {
      await environment.dispose?.call();
    }
  }

  Future<String> _spawn(String content, Map<String, String> environment, Duration timeout) async {
    await _prepareWorkingDirectory();
    final request = ContentClassificationContract.classificationRequest(content);
    final Process process;
    try {
      process = await _processFactory(
        executable,
        _isCodex ? _codexArguments(request) : _claudeArguments(request),
        env: EnvPolicy.passthrough(
          environment: {
            for (final MapEntry(:key, :value) in environment.entries)
              if (!_nestingEnvVars.contains(key)) key: value,
          },
        ),
        workingDirectory: workingDirectory,
      );
    } on ProcessException catch (error) {
      throw ContentClassifierFailure(
        ContentClassifierFailureReason.spawn,
        'cannot start $executable: ${error.message}',
      );
    }
    // The prompt is an argument; an open stdin makes the CLI wait for piped
    // input and print a warning that masks the real failure.
    process.stdin.close().ignore();
    final stdout = process.stdout.transform(utf8.decoder).join();
    final stderr = process.stderr.transform(utf8.decoder).join();

    final int exitCode;
    try {
      exitCode = await process.exitCode.timeout(timeout);
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      stdout.ignore();
      stderr.ignore();
      throw ContentClassifierFailure(
        ContentClassifierFailureReason.timeout,
        '$executable gave no answer within ${timeout.inMilliseconds} ms',
      );
    }

    final output = await _drain(stdout);
    if (exitCode != 0) {
      final errors = await _drain(stderr);
      // The CLIs report auth and API failures on stdout, so stdout leads.
      final detail = [output, errors].map((text) => text.trim()).where((text) => text.isNotEmpty).join(' | ');
      throw ContentClassifierFailure(
        ContentClassifierFailureReason.exitNonzero,
        '$executable exited with code $exitCode: $detail',
      );
    }
    stderr.ignore();
    return _isCodex ? _codexLabel(output) : _claudeLabel(output);
  }

  Future<void> _prepareWorkingDirectory() async {
    final prepared = _prepared ??= _prepare();
    try {
      await prepared;
    } on FileSystemException catch (error) {
      if (identical(_prepared, prepared)) _prepared = null;
      throw ContentClassifierFailure(
        ContentClassifierFailureReason.spawn,
        'cannot prepare classifier working directory $workingDirectory: $error',
      );
    }
  }

  Future<void> _prepare() async {
    await Directory(workingDirectory).create(recursive: true);
    if (_isCodex) {
      await File(_schemaPath).writeAsString(jsonEncode(ContentClassificationContract.codexOutputSchema));
    }
  }

  List<String> _claudeArguments(String request) => [
    '--print',
    '--safe-mode',
    // `--tools` is variadic: its empty value is its own element, and the
    // prompt goes last, after `--model`, which takes exactly one value.
    '--tools',
    '',
    '--strict-mcp-config',
    '--no-session-persistence',
    '--model',
    model,
    request,
  ];

  List<String> _codexArguments(String request) => [
    'exec',
    '--ephemeral',
    '--sandbox',
    'read-only',
    '--skip-git-repo-check',
    '--ignore-user-config',
    '-m',
    model,
    '--output-schema',
    _schemaPath,
    request,
  ];

  String _claudeLabel(String output) {
    final answer = output.trim();
    if (ContentClassificationContract.labels.contains(answer)) return answer;
    throw ContentClassifierFailure(ContentClassifierFailureReason.invalidLabel, 'claude answered "$answer"');
  }

  String _codexLabel(String output) {
    final answer = output.trim();
    final Object? decoded;
    try {
      decoded = decodeOutputSchemaJson(answer);
    } on FormatException catch (error) {
      throw ContentClassifierFailure(
        ContentClassifierFailureReason.invalidLabel,
        'codex answer ${error.message}: "$answer"',
      );
    }
    final violation = validateOutputSchema(decoded, _codexAnswerSchema);
    if (decoded case {'label': final String label} when violation == null) return label;
    throw ContentClassifierFailure(
      ContentClassifierFailureReason.invalidLabel,
      'codex answer violates the label schema ($violation): "$answer"',
    );
  }

  static Future<String> _drain(Future<String> output) => output.timeout(_outputDrainGrace, onTimeout: () => '');
}
