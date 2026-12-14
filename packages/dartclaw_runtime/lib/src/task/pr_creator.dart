import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' show Task;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowPullRequest, WorkflowPullRequestHandoff;
import 'package:logging/logging.dart';

import '../project/project_auth_support.dart';
import 'pr_attachment_upload.dart';

const _gitHubApiVersion = '2026-03-10';

/// Result of a PR creation attempt.
sealed class PrCreationResult {
  const new();
}

/// PR was created successfully.
final class PrCreated extends PrCreationResult {
  /// The URL of the newly created PR.
  final String url;

  /// What the creation left undone without failing, one line each with its reason: an attachment not uploaded, or
  /// a handoff branch that differs from the one the PR uses.
  final List<String> warnings;

  const new(this.url, {this.warnings = const []});
}

/// GitHub PR creation failed.
final class PrCreationFailed extends PrCreationResult {
  final String error;
  final String details;

  const new({required this.error, required this.details});
}

/// GitHub's answer for one pull request, read by URL.
sealed class PullRequestStateResult {
  const new();
}

/// GitHub answered: [remoteStatus] is `open`, `merged`, `closed` (without a merge) or `not_found`.
final class PullRequestStateRead extends PullRequestStateResult {
  final String remoteStatus;

  const new(this.remoteStatus);
}

/// GitHub could not be asked or gave no usable answer, so the last known state stands.
final class PullRequestStateUnavailable extends PullRequestStateResult {
  final String reason;

  const new(this.reason);
}

/// Issues an authenticated GitHub REST API call and returns the raw response.
typedef GitHubApiRunner = Future<({int statusCode, String body})> Function(
  String method,
  Uri uri, {
  required Map<String, String> headers,
  String? body,
});

/// Creates GitHub pull requests via the GitHub REST API.
class PrCreator {
  static final _log = Logger('PrCreator');

  final CredentialsConfig _credentials;
  final HttpClientFactory _httpClientFactory;
  final Uri _apiBaseUri;
  final Duration _readTimeout;

  /// Injectable request runner for testing.
  final GitHubApiRunner? _apiRunner;

  final GitHubCliRunner _gitHubCli;

  new({
    CredentialsConfig credentials = const CredentialsConfig.defaults(),
    HttpClientFactory? httpClientFactory,
    GitHubApiRunner? apiRunner,

    /// Runs `gh` to upload a pull-request handoff's attachments, defaulting to [runGitHubCli].
    GitHubCliRunner gitHubCli = runGitHubCli,

    /// GitHub REST API origin, defaulting to `https://api.github.com`.
    Uri? apiBaseUri,

    /// The one bound on a [readPullRequestState] call, applied to the connection and to each response step.
    Duration readTimeout = const Duration(seconds: 5),
  }) : _credentials = credentials,
       _httpClientFactory = httpClientFactory ?? HttpClient.new,
       _apiRunner = apiRunner,
       _gitHubCli = gitHubCli,
       _apiBaseUri = apiBaseUri ?? Uri.parse('https://api.github.com'),
       _readTimeout = readTimeout;

  /// Creates a GitHub PR for the given [branch].
  ///
  /// [notes] is an optional operator-facing addendum (e.g. unresolved workflow
  /// items) added to the PR body under its own heading.
  ///
  /// [pullRequest], when given, supplies the title and body in place of
  /// [task]'s. Its body stays last, so a section it ends with still ends the
  /// PR; the host-written parts go above it. Its handoff's attachments are
  /// uploaded once the PR exists (see [uploadPullRequestAttachments]); an
  /// attachment that does not upload, and a handoff `base` or `head` other than
  /// the PR's, is a warning on [PrCreated], never a failure.
  Future<PrCreationResult> create({
    required Project project,
    required Task task,
    required String branch,
    String? notes,
    WorkflowPullRequest? pullRequest,
  }) async {
    final GitHubRepositoryRef repo;
    final Map<String, String> headers;
    final String token;
    switch (_projectAccess(project)) {
      case _GitHubAccessRefused(:final failure):
        return failure;
      case _GitHubAccessGranted(repo: final projectRepo, headers: final tokenHeaders, token: final projectToken):
        repo = projectRepo;
        headers = tokenHeaders;
        token = projectToken;
    }

    try {
      final body = pullRequest == null
          ? _buildPrBody(task, notes: notes)
          : _buildAuthoredPrBody(task, pullRequest.body, notes: notes);
      final prResponse = await _request(
        'POST',
        _apiBaseUri.resolve('/repos/${repo.owner}/${repo.name}/pulls'),
        headers: headers,
        body: jsonEncode({
          'title': pullRequest == null ? task.title : _scrubTitle(pullRequest.title),
          'body': body,
          'head': branch,
          'base': project.defaultBranch,
          if (project.pr.draft) 'draft': true,
        }),
      );
      if (prResponse.statusCode != 201) {
        final message = _extractGitHubMessage(prResponse.body) ?? 'GitHub returned HTTP ${prResponse.statusCode}';
        _log.warning('GitHub PR creation failed (${prResponse.statusCode}): $message');
        return PrCreationFailed(error: 'GitHub PR creation failed (HTTP ${prResponse.statusCode})', details: message);
      }

      final payload = jsonDecode(prResponse.body) as Map<String, dynamic>;
      final url = payload['html_url'] as String? ?? '';
      final issueNumber = payload['number'];
      if (url.trim().isEmpty || issueNumber is! int) {
        return const PrCreationFailed(
          error: 'GitHub PR response was incomplete',
          details: 'Expected html_url and number in the pull request response.',
        );
      }

      if (project.pr.labels.isNotEmpty) {
        final labelResponse = await _request(
          'POST',
          _apiBaseUri.resolve('/repos/${repo.owner}/${repo.name}/issues/$issueNumber/labels'),
          headers: headers,
          body: jsonEncode({'labels': project.pr.labels}),
        );
        if (labelResponse.statusCode != 200) {
          final message =
              _extractGitHubMessage(labelResponse.body) ?? 'GitHub returned HTTP ${labelResponse.statusCode}';
          _log.warning('GitHub label application failed (${labelResponse.statusCode}): $message');
          return PrCreationFailed(
            error: 'GitHub PR labels failed (HTTP ${labelResponse.statusCode})',
            details: 'Created PR $url, but applying labels failed: $message',
          );
        }
      }

      final warnings = switch (pullRequest?.handoff) {
        final handoff? => await _completeHandoff(
          handoff,
          project: project,
          branch: branch,
          body: body,
          repo: repo,
          number: issueNumber,
          token: token,
          headers: headers,
        ),
        null => const <String>[],
      };

      _log.info('PR created for branch $branch: $url');
      for (final warning in warnings) {
        _log.warning('PR $url: $warning');
      }
      return PrCreated(url, warnings: warnings);
    } catch (e) {
      _log.warning('GitHub PR creation threw: $e');
      return PrCreationFailed(error: 'Failed to call GitHub API', details: e.toString());
    }
  }

  // Kept out of [create]: inlined there, the Dart 3.14.0 AOT register allocator crashes compiling it
  // (linearscan.cc "unreachable code" in ResolveControlFlow). Inline it again only once a release build passes.
  Future<List<String>> _completeHandoff(
    WorkflowPullRequestHandoff handoff, {
    required Project project,
    required String branch,
    required String body,
    required GitHubRepositoryRef repo,
    required int number,
    required String token,
    required Map<String, String> headers,
  }) async {
    final warnings = <String>[
      if (handoff.base != project.defaultBranch)
        'pull-request.json names base "${handoff.base}"; the pull request targets "${project.defaultBranch}", '
            'the project\'s default branch',
      if (handoff.head != branch)
        'pull-request.json names head "${handoff.head}"; the pull request is from "$branch", the branch publish '
            'pushed',
    ];
    final pullUri = _apiBaseUri.resolve('/repos/${repo.owner}/${repo.name}/pulls/$number');
    warnings.addAll(
      await uploadPullRequestAttachments(
        handoff: handoff,
        body: body,
        repo: repo,
        number: number,
        token: token,
        gitHubCli: _gitHubCli,
        readBody: () async {
          final response = await _request('GET', pullUri, headers: headers);
          if (response.statusCode != 200) throw StateError('GitHub returned HTTP ${response.statusCode}');
          return switch (jsonDecode(response.body)) {
            {'body': final String current} => current,
            {'body': null} => '',
            _ => throw const FormatException('GitHub returned a pull request without a body field'),
          };
        },
        updateBody: (cleaned) async {
          final response = await _request('PATCH', pullUri, headers: headers, body: jsonEncode({'body': cleaned}));
          if (response.statusCode != 200) {
            throw StateError(_extractGitHubMessage(response.body) ?? 'GitHub returned HTTP ${response.statusCode}');
          }
        },
      ),
    );
    return warnings;
  }

  /// Reads the pull request at [url] from GitHub with [project]'s token.
  ///
  /// A URL that is not a `https://github.com/<owner>/<repo>/pull/<n>` URL reads `not_found` and an unusable
  /// credential reads unavailable, neither sending a request. Every answer but 200 and 404 reads unavailable.
  Future<PullRequestStateResult> readPullRequestState({required Project project, required String url}) async {
    final pull = _pullRequestRef(url);
    if (pull == null) return const PullRequestStateRead('not_found');
    final Map<String, String> headers;
    switch (_projectAccess(project)) {
      case _GitHubAccessRefused(:final failure):
        return PullRequestStateUnavailable(failure.details);
      case _GitHubAccessGranted(headers: final tokenHeaders):
        headers = tokenHeaders;
    }
    final ({int statusCode, String body}) response;
    try {
      response = await _request(
        'GET',
        _apiBaseUri.resolve('/repos/${pull.owner}/${pull.repo}/pulls/${pull.number}'),
        headers: headers,
        timeout: _readTimeout,
      );
    } on Exception catch (e) {
      _log.warning('GitHub pull request read failed for $url: $e');
      return PullRequestStateUnavailable('Failed to call GitHub API: $e');
    }
    switch (response.statusCode) {
      case 404:
        return const PullRequestStateRead('not_found');
      case 200:
        final Object? payload;
        try {
          payload = jsonDecode(response.body);
        } on FormatException {
          return _malformedPullRequest;
        }
        return switch (payload) {
          {'merged': true} => const PullRequestStateRead('merged'),
          {'state': 'closed'} => const PullRequestStateRead('closed'),
          {'state': 'open'} => const PullRequestStateRead('open'),
          _ => _malformedPullRequest,
        };
      case final status:
        _log.warning('GitHub pull request read for $url answered HTTP $status');
        return PullRequestStateUnavailable('GitHub returned HTTP $status');
    }
  }

  static const _malformedPullRequest = PullRequestStateUnavailable('GitHub returned a malformed pull request body');

  /// [project]'s GitHub repository and the request headers carrying its token, or why it has no usable token.
  _GitHubAccess _projectAccess(Project project) {
    final auth = describeProjectAuth(project, _credentials);
    if (auth == null || !auth.compatible) {
      return _GitHubAccessRefused(
        PrCreationFailed(
          error: 'Project credential is not compatible with GitHub PR delivery',
          details: auth?.errorMessage ?? 'The project is missing a usable GitHub token credential.',
        ),
      );
    }
    final repo = GitHubRepositoryRef.tryParse(project.remoteUrl);
    final credentialsRef = project.credentialsRef;
    if (repo == null || credentialsRef == null) {
      return const _GitHubAccessRefused(
        PrCreationFailed(
          error: 'Project is not configured for GitHub PR delivery',
          details: 'GitHub pull requests require a github.com remote and a credentialsRef.',
        ),
      );
    }
    final entry = _credentials[credentialsRef];
    if (entry == null || !entry.isGitHubToken || !entry.isPresent) {
      return _GitHubAccessRefused(
        PrCreationFailed(
          error: 'GitHub token credential is unavailable',
          details: 'Credential "$credentialsRef" is missing, empty, or not a github-token entry.',
        ),
      );
    }
    return _GitHubAccessGranted(repo, entry.token, {
      HttpHeaders.acceptHeader: 'application/vnd.github+json',
      HttpHeaders.authorizationHeader: 'Bearer ${entry.token}',
      'X-GitHub-Api-Version': _gitHubApiVersion,
      HttpHeaders.contentTypeHeader: ContentType.json.mimeType,
      HttpHeaders.userAgentHeader: 'dartclaw',
    });
  }

  static ({String owner, String repo, int number})? _pullRequestRef(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || uri.scheme != 'https' || uri.host.toLowerCase() != 'github.com') return null;
    final segments = uri.pathSegments.where((segment) => segment.isNotEmpty).toList();
    if (segments case [final owner, final repo, 'pull', final number]) {
      final parsed = int.tryParse(number);
      if (parsed != null && parsed > 0) return (owner: owner, repo: repo, number: parsed);
    }
    return null;
  }

  String _buildPrBody(Task task, {String? notes}) {
    final parts = <String>[task.description];
    if (task.acceptanceCriteria != null) {
      parts.add('\n### Acceptance Criteria\n${task.acceptanceCriteria}');
    }
    final notesSection = _notesSection(notes);
    if (notesSection != null) parts.add('\n$notesSection');
    parts.add('\n---\n_Created by DartClaw task ${task.id}_');
    return parts.join('\n');
  }

  String _buildAuthoredPrBody(Task task, String body, {String? notes}) {
    final parts = <String>['_Created by DartClaw task ${task.id}_'];
    final notesSection = _notesSection(notes);
    if (notesSection != null) parts.add(notesSection);
    // An authored body is agent output bound for an off-machine sink. The block scrub keeps Markdown, because the
    // body's tables are what a PR viewer parses.
    parts.add('---\n${scrubAgentReportedBlock(body).trim()}');
    return parts.join('\n\n');
  }

  String? _notesSection(String? notes) {
    if (notes == null || notes.trim().isEmpty) return null;
    // Fenced code block: notes carry agent-influenced item ids, and GitHub
    // interprets @mentions, closes-#N keywords, and links anywhere in a PR
    // body – a code block neutralizes all three while staying readable.
    return '### Unresolved items\n```\n${notes.trim()}\n```';
  }

  static String _scrubTitle(String value) => scrubAgentReportedBlock(value).replaceAll(RegExp(r'\s+'), ' ').trim();

  /// [timeout] bounds the connection and each response step; a PR creation keeps its longer 10 s and 15 s bounds.
  Future<({int statusCode, String body})> _request(
    String method,
    Uri uri, {
    required Map<String, String> headers,
    String? body,
    Duration? timeout,
  }) {
    final runner = _apiRunner;
    if (runner != null) {
      return runner(method, uri, headers: headers, body: body);
    }

    return httpRequest(
      uri,
      method: method,
      headers: headers,
      body: body,
      connectionTimeout: timeout ?? const Duration(seconds: 10),
      timeout: timeout ?? const Duration(seconds: 15),
      factory: _httpClientFactory,
    );
  }

  String? _extractGitHubMessage(String body) {
    if (body.trim().isEmpty) {
      return null;
    }
    final decoded = jsonDecode(body);
    if (decoded is! Map<String, dynamic>) {
      return null;
    }
    final message = decoded['message'];
    if (message is! String || message.trim().isEmpty) {
      return null;
    }
    // A 422 says only "Validation Failed" at the top level; the reason
    // ("No commits between main and …") is in `errors[].message`.
    final errors = decoded['errors'];
    final reasons = errors is List
        ? errors
              .whereType<Map<String, dynamic>>()
              .map((e) => e['message'])
              .whereType<String>()
              .where((m) => m.trim().isNotEmpty)
              .toList()
        : const <String>[];
    return reasons.isEmpty ? message.trim() : '${message.trim()}: ${reasons.join('; ')}';
  }
}

sealed class _GitHubAccess {
  const new();
}

final class _GitHubAccessGranted extends _GitHubAccess {
  final GitHubRepositoryRef repo;
  final String token;
  final Map<String, String> headers;

  const new(this.repo, this.token, this.headers);
}

final class _GitHubAccessRefused extends _GitHubAccess {
  final PrCreationFailed failure;

  const new(this.failure);
}
