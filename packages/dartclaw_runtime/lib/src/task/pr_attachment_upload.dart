import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart' show EnvPolicy, SafeProcess;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show WorkflowPullRequestAttachment, WorkflowPullRequestHandoff, pullRequestAttachmentMaxBytes;
import 'package:path/path.dart' as p;

import '../project/project_auth_support.dart' show GitHubRepositoryRef;

/// Runs the GitHub CLI with [arguments] in [workingDirectory], [environment] overlaid on a minimal parent
/// environment.
typedef GitHubCliRunner = Future<ProcessResult> Function(
  List<String> arguments, {
  required String workingDirectory,
  required Map<String, String> environment,
});

/// The production [GitHubCliRunner]: `gh` from `PATH` through [SafeProcess].
Future<ProcessResult> runGitHubCli(
  List<String> arguments, {
  required String workingDirectory,
  required Map<String, String> environment,
}) => SafeProcess.run(
  'gh',
  arguments,
  env: EnvPolicy.minimal(extraEnvironment: environment),
  workingDirectory: workingDirectory,
);

/// The staged body filename. `gh` resolves attachment references from the body file's directory.
const pullRequestBodyFileName = 'pull-request-body.md';

/// The oldest `gh` with `pr edit --attach`.
const _minimumGitHubCli = (major: 2, minor: 99);

/// Uploads [handoff]'s attachments into pull request [number] of [repo], whose body is [body], with
/// `gh pr edit --body-file --attach`, authenticated by [token] through the environment.
///
/// Never throws for an attachment it cannot deliver: `gh` missing, older than 2.99, failing, or a file that changed
/// since validation leaves the pull request as it is, removes the body's `![alt](path)` reference to each file not
/// uploaded through [updateBody], and returns one warning per such file with its reason. After `gh` fails, the files
/// still referenced by path in the body [readBody] returns are the ones not uploaded.
Future<List<String>> uploadPullRequestAttachments({
  required WorkflowPullRequestHandoff handoff,
  required String body,
  required GitHubRepositoryRef repo,
  required int number,
  required String token,
  required GitHubCliRunner gitHubCli,
  required Future<String> Function() readBody,
  required Future<void> Function(String body) updateBody,
}) async {
  if (handoff.attachments.isEmpty) return const [];
  final notUploaded = <String, String>{};
  final warnings = <String>[];
  var currentBody = body;
  Directory? staging;
  try {
    final directory = staging = await Directory.systemTemp.createTemp('dartclaw-pr-upload-');
    final eligible = <WorkflowPullRequestAttachment>[];
    for (final attachment in handoff.attachments) {
      if (await _stageAttachment(attachment, from: handoff.directory, to: directory.path)) {
        eligible.add(attachment);
      } else {
        notUploaded[attachment.path] = 'it changed after publish validated the handoff';
      }
    }
    if (eligible.isNotEmpty) {
      final environment = {
        'GH_TOKEN': token,
        'GH_HOST': 'github.com',
        'GH_PROMPT_DISABLED': '1',
        'GH_NO_UPDATE_NOTIFIER': '1',
      };
      Future<ProcessResult> gh(List<String> arguments) =>
          gitHubCli(arguments, workingDirectory: directory.path, environment: environment);
      final unavailable = await _gitHubCliUnavailable(gh);
      if (unavailable != null) {
        for (final attachment in eligible) {
          notUploaded[attachment.path] = unavailable;
        }
      } else {
        final bodyForUpload = _withoutReferences(body, notUploaded.keys);
        final bodyFile = File(p.join(directory.path, pullRequestBodyFileName));
        ProcessResult? edit;
        String? failure;
        try {
          bodyFile.writeAsStringSync(bodyForUpload);
          edit = await gh([
            'pr',
            'edit',
            '$number',
            '--repo',
            'github.com/${repo.slug}',
            '--body-file',
            bodyFile.path,
            for (final attachment in eligible) ...[
              '--attach',
              attachment.alt == null ? attachment.path : '${attachment.path}#${attachment.alt}',
            ],
          ]);
          if (edit.exitCode != 0) failure = 'gh pr edit failed: ${_detail(edit)}';
        } on FileSystemException catch (error) {
          failure = 'writing $pullRequestBodyFileName failed: ${error.message}';
        } on ProcessException catch (error) {
          failure = 'gh pr edit could not run: ${error.message}';
        }
        if (failure == null) {
          currentBody = bodyForUpload;
        } else if (edit == null) {
          for (final attachment in eligible) {
            notUploaded[attachment.path] = failure;
          }
        } else {
          try {
            currentBody = await readBody();
          } on Object catch (error) {
            return [
              for (final MapEntry(:key, :value) in notUploaded.entries) '$key was not uploaded: $value',
              for (final attachment in eligible)
                '${attachment.path} may not have uploaded ($failure), and reading the pull request body to check '
                    'failed: $error; its reference may remain in the body',
            ];
          }
          for (final attachment in eligible) {
            if (_reference(attachment.path).hasMatch(currentBody)) notUploaded[attachment.path] = failure;
          }
        }
      }
    }
  } on FileSystemException catch (error) {
    for (final attachment in handoff.attachments) {
      notUploaded[attachment.path] = 'preparing the upload failed: ${error.message}';
    }
  } finally {
    try {
      await staging?.delete(recursive: true);
    } on FileSystemException catch (error) {
      warnings.add('removing the upload directory failed: ${error.message}');
    }
  }
  for (final MapEntry(:key, :value) in notUploaded.entries) {
    warnings.add('$key was not uploaded: $value');
  }
  final cleaned = _withoutReferences(currentBody, notUploaded.keys);
  if (cleaned != currentBody) {
    try {
      await updateBody(cleaned);
    } on Object catch (error) {
      warnings.add('removing the references to files not uploaded from the pull request body failed: $error');
    }
  }
  return warnings;
}

// Verify the staged bytes because the producer can still change its files after validation.
Future<bool> _stageAttachment(
  WorkflowPullRequestAttachment attachment, {
  required String from,
  required String to,
}) async {
  try {
    final resolved = await File(p.join(from, attachment.path)).resolveSymbolicLinks();
    if (!p.isWithin(from, resolved) ||
        await FileSystemEntity.type(resolved, followLinks: false) != FileSystemEntityType.file) {
      return false;
    }
    final staged = File(p.join(to, attachment.path));
    // Two relative paths can name the same file. Check both digests without replacing the staged copy.
    if (!await staged.exists()) {
      await staged.create(recursive: true, exclusive: true);
      await File(resolved).openRead(0, pullRequestAttachmentMaxBytes + 1).pipe(staged.openWrite());
    }
    return await staged.length() <= pullRequestAttachmentMaxBytes && await attachment.isUnchangedIn(to);
  } on FileSystemException {
    return false;
  }
}

/// Why `gh` cannot upload attachments, or null when it can.
Future<String?> _gitHubCliUnavailable(Future<ProcessResult> Function(List<String>) gh) async {
  final ProcessResult version;
  try {
    version = await gh(['--version']);
  } on ProcessException {
    return 'gh is not installed';
  }
  if (version.exitCode != 0) return 'gh --version failed: ${_detail(version)}';
  final match = RegExp(r'gh version (\d+)\.(\d+)').firstMatch(version.stdout as String);
  if (match == null) return 'gh reported no version';
  final major = int.parse(match.group(1)!);
  final minor = int.parse(match.group(2)!);
  if (major < _minimumGitHubCli.major || (major == _minimumGitHubCli.major && minor < _minimumGitHubCli.minor)) {
    return 'gh $major.$minor has no --attach '
        '(needs ${_minimumGitHubCli.major}.${_minimumGitHubCli.minor} or later)';
  }
  return null;
}

RegExp _reference(String path) => RegExp(r'!\[[^\]\n]*\]\(' + RegExp.escape(path) + r'\)');

String _withoutReferences(String body, Iterable<String> paths) =>
    paths.fold(body, (text, path) => text.replaceAll(_reference(path), ''));

String _detail(ProcessResult result) {
  final stderr = (result.stderr as String).trim();
  final detail = stderr.isNotEmpty ? stderr : (result.stdout as String).trim();
  final oneLine = detail.replaceAll(RegExp(r'\s+'), ' ');
  return oneLine.isEmpty
      ? 'exit code ${result.exitCode}'
      : (oneLine.length > 300 ? '${oneLine.substring(0, 300)}…' : oneLine);
}
