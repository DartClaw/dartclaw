import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// File name for a workflow step's pull request handoff.
const pullRequestHandoffFileName = 'pull-request.json';

/// The most attachments one handoff may carry: GitHub's per-command `gh --attach` limit.
const pullRequestAttachmentMaxCount = 50;

/// The largest attachment a handoff may carry: GitHub's smallest per-file upload limit (images, and videos on
/// free plans).
const pullRequestAttachmentMaxBytes = 10 * 1024 * 1024;

/// The image and video types GitHub accepts as pull request attachments.
const pullRequestAttachmentExtensions = {'.png', '.gif', '.jpg', '.jpeg', '.svg', '.mp4', '.mov', '.webm'};

/// The pull request a workflow step authored for its own publish, named by `gitStrategy.publish.pullRequest`.
class WorkflowPullRequest {
  /// Pull request title.
  final String title;

  /// Pull request body, Markdown.
  final String body;

  /// The validated `pull-request.json` handoff this pull request came from, or null for a `{title, body}` value.
  final WorkflowPullRequestHandoff? handoff;

  const new({required this.title, required this.body, this.handoff});
}

/// Handoff metadata validated by [readPullRequestHandoff].
class WorkflowPullRequestHandoff {
  /// The handoff folder, symlinks resolved; attachment paths are relative to it.
  final String directory;

  /// The base branch ship chose. Publish opens the pull request against the project's default branch.
  final String base;

  /// The branch ship committed on. Publish opens the pull request from the branch it pushed.
  final String head;

  /// The full commit ID prepared by the handoff producer.
  final String headSha;

  /// The files to upload into the pull request body, in handoff order.
  final List<WorkflowPullRequestAttachment> attachments;

  /// SHA-256 over `pull-request.json`'s bytes and each attachment's path and bytes, bound into publish approval.
  final String digest;

  const new({
    required this.directory,
    required this.base,
    required this.head,
    required this.headSha,
    required this.attachments,
    required this.digest,
  });
}

/// One handoff attachment: a regular file inside the handoff folder.
class WorkflowPullRequestAttachment {
  /// Path relative to the handoff folder, as the body references it in `![alt](path)`.
  final String path;

  /// Alt text, or null for a recording.
  final String? alt;

  /// SHA-256 of the bytes validated.
  final String digest;

  const new({required this.path, required this.alt, required this.digest});

  /// Whether the file in [directory] still holds the bytes that were validated, so an upload sends exactly what
  /// publish approval covered. A missing or unreadable file is changed.
  Future<bool> isUnchangedIn(String directory) async {
    try {
      return await _fileSha256(File(p.join(directory, path))) == digest;
    } on FileSystemException {
      return false;
    }
  }
}

/// Reads the pull request a publish delivers from [value], the context value `publish.pullRequest` names.
///
/// A string is the path of a `pull-request.json` handoff, read by [readPullRequestHandoff]; a map is a
/// `{title, body}` object with non-blank strings. Throws [FormatException] naming the field otherwise.
Future<WorkflowPullRequest> workflowPullRequestFrom(Object? value) async {
  switch (value) {
    case String path:
      return readPullRequestHandoff(path);
    case Map():
      final title = value['title'];
      final body = value['body'];
      if (title is! String || title.trim().isEmpty) throw const FormatException('title: expected a non-blank string');
      if (body is! String || body.trim().isEmpty) throw const FormatException('body: expected a non-blank string');
      return WorkflowPullRequest(title: title, body: body);
    default:
      throw const FormatException('expected a pull-request.json path or a {title, body} object');
  }
}

/// Reads and validates the `pull-request.json` handoff at [path] before anything leaves the machine.
///
/// [path] is absolute. The handoff carries `schemaVersion` `"2"`, non-blank `base`, `head`, `title` and `body`
/// strings, a full lowercase commit ID in `headSha`, and at most [pullRequestAttachmentMaxCount] `attachments`, each a `{path, alt}` object whose `path` is
/// relative, has no `..` segment, space or `#`, ends in one of [pullRequestAttachmentExtensions] and resolves,
/// symlinks resolved, to a regular file inside the handoff folder of at most [pullRequestAttachmentMaxBytes], and
/// whose `alt` is a non-blank string or null. Throws [FormatException] whose message starts with the offending
/// field.
Future<WorkflowPullRequest> readPullRequestHandoff(String path) async {
  if (!p.isAbsolute(path)) throw FormatException('$pullRequestHandoffFileName: expected an absolute path, got "$path"');
  final file = File(path);
  if (FileSystemEntity.typeSync(path, followLinks: false) != FileSystemEntityType.file) {
    throw FormatException('$pullRequestHandoffFileName: "$path" is not a regular file');
  }
  final directory = file.parent.resolveSymbolicLinksSync();
  final bytes = await file.readAsBytes();
  final Object? decoded;
  try {
    decoded = jsonDecode(utf8.decode(bytes));
  } on FormatException catch (error) {
    throw FormatException('$pullRequestHandoffFileName: not valid JSON (${error.message})');
  }
  if (decoded is! Map<String, Object?>) throw const FormatException('$pullRequestHandoffFileName: expected an object');
  if (decoded['schemaVersion'] != '2') {
    throw FormatException(
      'schemaVersion: expected "2", got ${jsonEncode(decoded['schemaVersion'])}; regenerate the pull-request handoff',
    );
  }
  final [base, head, title, body] = [
    for (final key in ['base', 'head', 'title', 'body']) _nonBlank(decoded, key),
  ];
  final headSha = _nonBlank(decoded, 'headSha');
  if (!RegExp(r'^(?:[0-9a-f]{40}|[0-9a-f]{64})$').hasMatch(headSha)) {
    throw const FormatException('headSha: expected a full lowercase commit ID');
  }
  final rawAttachments = decoded['attachments'];
  if (rawAttachments is! List) throw const FormatException('attachments: expected a list');
  if (rawAttachments.length > pullRequestAttachmentMaxCount) {
    throw FormatException(
      'attachments: ${rawAttachments.length} files, at most $pullRequestAttachmentMaxCount are allowed',
    );
  }
  final attachments = <WorkflowPullRequestAttachment>[];
  for (final (index, raw) in rawAttachments.indexed) {
    final attachment = await _attachment(directory, 'attachments[$index]', raw);
    if (attachments.any((seen) => seen.path == attachment.path)) {
      throw FormatException('attachments[$index].path: "${attachment.path}" is listed twice');
    }
    attachments.add(attachment);
  }
  final digest = sha256
      .convert(
        utf8.encode(
          jsonEncode([
            sha256.convert(bytes).toString(),
            for (final attachment in attachments) [attachment.path, attachment.digest],
          ]),
        ),
      )
      .toString();
  return WorkflowPullRequest(
    title: title,
    body: body,
    handoff: WorkflowPullRequestHandoff(
      directory: directory,
      base: base,
      head: head,
      headSha: headSha,
      attachments: List.unmodifiable(attachments),
      digest: digest,
    ),
  );
}

String _nonBlank(Map<String, Object?> json, String key) => switch (json[key]) {
  String value when value.trim().isNotEmpty => value,
  _ => throw FormatException('$key: expected a non-blank string'),
};

Future<WorkflowPullRequestAttachment> _attachment(String directory, String field, Object? raw) async {
  if (raw is! Map<String, Object?>) throw FormatException('$field: expected a {path, alt} object');
  final path = raw['path'];
  if (path is! String || path.isEmpty) throw FormatException('$field.path: expected a non-empty string');
  if (!raw.containsKey('alt')) throw FormatException('$field.alt: expected a string or null');
  final alt = raw['alt'];
  if (alt != null && (alt is! String || alt.trim().isEmpty)) {
    throw FormatException('$field.alt: expected a non-blank string or null');
  }
  if (p.posix.isAbsolute(path) || p.windows.isAbsolute(path)) {
    throw FormatException('$field.path: "$path" must be relative to the handoff folder');
  }
  if (path.split(RegExp(r'[/\\]')).contains('..')) throw FormatException('$field.path: "$path" must not contain ".."');
  if (path.contains(RegExp(r'\s')) || path.contains('#')) {
    throw FormatException('$field.path: "$path" must not contain spaces or "#"');
  }
  final extension = p.extension(path).toLowerCase();
  if (!pullRequestAttachmentExtensions.contains(extension)) {
    throw FormatException(
      '$field.path: "$path" is not an image or video GitHub accepts (${pullRequestAttachmentExtensions.join(', ')})',
    );
  }
  final String resolved;
  try {
    resolved = File(p.join(directory, path)).resolveSymbolicLinksSync();
  } on FileSystemException {
    throw FormatException('$field.path: "$path" does not exist in the handoff folder');
  }
  if (!p.isWithin(directory, resolved)) {
    throw FormatException('$field.path: "$path" resolves outside the handoff folder');
  }
  final file = File(resolved);
  if (FileSystemEntity.typeSync(resolved) != FileSystemEntityType.file) {
    throw FormatException('$field.path: "$path" is not a regular file');
  }
  final size = file.lengthSync();
  if (size > pullRequestAttachmentMaxBytes) {
    throw FormatException('$field.path: "$path" is $size bytes, at most $pullRequestAttachmentMaxBytes are allowed');
  }
  return WorkflowPullRequestAttachment(path: path, alt: alt as String?, digest: await _fileSha256(file));
}

Future<String> _fileSha256(File file) async => (await sha256.bind(file.openRead()).single).toString();
