import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' show Task;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowPullRequest;
import 'package:test/test.dart';

import '../helpers/factories.dart';

Task _makeTask({
  String title = 'Implement feature X',
  String description = 'Build it well.',
  String? acceptanceCriteria,
}) => Task(
  id: 'task-1',
  title: title,
  description: description,
  createdAt: DateTime.now(),
  acceptanceCriteria: acceptanceCriteria,
);

typedef _ApiCall = ({String method, Uri uri, Map<String, String> headers, String? body});
typedef _ApiRunner = Future<({int statusCode, String body})> Function(
  String method,
  Uri uri, {
  required Map<String, String> headers,
  String? body,
});

_ApiRunner _recordingRunner(List<_ApiCall> calls, {List<({int statusCode, String body})> responses = const []}) {
  var index = 0;
  return (method, uri, {required headers, body}) async {
    calls.add((method: method, uri: uri, headers: headers, body: body));
    final response = responses[index++];
    return (statusCode: response.statusCode, body: response.body);
  };
}

void main() {
  group('PrCreator', () {
    test('returns PrCreationFailed when GitHub token credential is missing', () async {
      final creator = PrCreator();
      final result = await creator.create(
        project: makeProject(remoteUrl: 'git@github.com:u/my-app.git'),
        task: _makeTask(),
        branch: 'dartclaw/task-1',
        base: 'main',
      );

      expect(result, isA<PrCreationFailed>());
      final failed = result as PrCreationFailed;
      expect(failed.error, contains('credential'));
    });

    test('creates PR via GitHub REST API and returns html_url', () async {
      final calls = <_ApiCall>[];
      final creator = PrCreator(
        credentials: const CredentialsConfig(
          entries: {'github-main': CredentialEntry.githubToken(token: 'ghp_test', repository: 'u/my-app')},
        ),
        apiRunner: _recordingRunner(
          calls,
          responses: [(statusCode: 201, body: '{"html_url":"https://github.com/u/my-app/pull/42","number":42}')],
        ),
      );

      final result = await creator.create(
        project: makeProject(remoteUrl: 'git@github.com:u/my-app.git', credentialsRef: 'github-main'),
        task: _makeTask(),
        branch: 'dartclaw/task-1',
        base: 'main',
      );

      expect(result, isA<PrCreated>());
      expect((result as PrCreated).url, 'https://github.com/u/my-app/pull/42');
      expect(calls, hasLength(1));
      expect(calls.single.method, 'POST');
      expect(calls.single.uri.path, '/repos/u/my-app/pulls');
      expect(calls.single.headers['authorization'], 'Bearer ghp_test');
      final payload = jsonDecode(calls.single.body!) as Map<String, dynamic>;
      expect(payload['title'], 'Implement feature X');
      expect(payload['head'], 'dartclaw/task-1');
      expect(payload['base'], 'main');
      expect(payload['draft'], isNull);
    });

    test('creates the PR against the base it is given', () async {
      final calls = <_ApiCall>[];
      final creator = PrCreator(
        credentials: const CredentialsConfig(
          entries: {'github-main': CredentialEntry.githubToken(token: 'ghp_test', repository: 'u/my-app')},
        ),
        apiRunner: _recordingRunner(
          calls,
          responses: [(statusCode: 201, body: '{"html_url":"https://github.com/u/my-app/pull/43","number":43}')],
        ),
      );

      await creator.create(
        project: makeProject(
          remoteUrl: 'git@github.com:u/my-app.git',
          credentialsRef: 'github-main',
          defaultBranch: 'main',
        ),
        task: _makeTask(),
        branch: 'dartclaw/task-1',
        base: 'release/1.0',
      );

      final payload = jsonDecode(calls.single.body!) as Map<String, dynamic>;
      expect(payload['base'], 'release/1.0');
    });

    test('appends notes to the PR body under an Unresolved items heading', () async {
      final calls = <_ApiCall>[];
      final creator = PrCreator(
        credentials: const CredentialsConfig(
          entries: {'github-main': CredentialEntry.githubToken(token: 'ghp_test', repository: 'u/my-app')},
        ),
        apiRunner: _recordingRunner(
          calls,
          responses: [(statusCode: 201, body: '{"html_url":"https://github.com/u/my-app/pull/7","number":7}')],
        ),
      );

      await creator.create(
        project: makeProject(remoteUrl: 'git@github.com:u/my-app.git', credentialsRef: 'github-main'),
        task: _makeTask(),
        branch: 'dartclaw/task-1',
        base: 'main',
        notes: "Foreach step 'story-pipeline': 1 item(s) blocked (recoverable): S03",
      );

      final payload = jsonDecode(calls.single.body!) as Map<String, dynamic>;
      expect(payload['body'], contains('### Unresolved items'));
      expect(payload['body'], contains('S03'));
    });

    test('an authored pull request replaces the task title and body and its body ends the PR', () async {
      final calls = <_ApiCall>[];
      final creator = PrCreator(
        credentials: const CredentialsConfig(
          entries: {'github-main': CredentialEntry.githubToken(token: 'ghp_test', repository: 'u/my-app')},
        ),
        apiRunner: _recordingRunner(
          calls,
          responses: [(statusCode: 201, body: '{"html_url":"https://github.com/u/my-app/pull/10","number":10}')],
        ),
      );
      const shipSummary = '## Ship summary\n\nPRD: docs/prd.md\n\nUndo: revert the merge';

      await creator.create(
        project: makeProject(remoteUrl: 'git@github.com:u/my-app.git', credentialsRef: 'github-main'),
        task: _makeTask(),
        branch: 'dartclaw/workflow/run-1',
        base: 'main',
        notes: "Foreach step 'story-pipeline': 1 item(s) blocked (recoverable): S03",
        pullRequest: const WorkflowPullRequest(
          title: 'Add\n feature X\u001B[31m',
          body: '\u001B[31mIntent\u0007 and outcomes.\r\n\n| a | b |\n\t\n$shipSummary\n',
        ),
      );

      final payload = jsonDecode(calls.single.body!) as Map<String, dynamic>;
      final body = payload['body'] as String;
      expect(payload['title'], 'Add feature X');
      expect(body, isNot(contains('Build it well.')), reason: 'the task prompt is not the PR body');
      expect(body, startsWith('_Created by DartClaw task task-1_'));
      expect(body.indexOf('### Unresolved items'), lessThan(body.indexOf('Intent')));
      expect(body, contains('Intent and outcomes.\n\n| a | b |\n\t\n'));
      expect(body, endsWith(shipSummary));
      expect(body, isNot(contains('\u001B')));
      expect(body, isNot(contains('\u0007')));
      expect(body, isNot(contains('\r')));
    });

    test('omits the Unresolved items section when notes is null or blank', () async {
      final calls = <_ApiCall>[];
      final creator = PrCreator(
        credentials: const CredentialsConfig(
          entries: {'github-main': CredentialEntry.githubToken(token: 'ghp_test', repository: 'u/my-app')},
        ),
        apiRunner: _recordingRunner(
          calls,
          responses: [
            (statusCode: 201, body: '{"html_url":"https://github.com/u/my-app/pull/8","number":8}'),
            (statusCode: 201, body: '{"html_url":"https://github.com/u/my-app/pull/9","number":9}'),
          ],
        ),
      );

      final project = makeProject(remoteUrl: 'git@github.com:u/my-app.git', credentialsRef: 'github-main');
      await creator.create(project: project, task: _makeTask(), branch: 'dartclaw/task-1', base: 'main');
      await creator.create(project: project, task: _makeTask(), branch: 'dartclaw/task-1', base: 'main', notes: '   ');
      for (final call in calls) {
        final payload = jsonDecode(call.body!) as Map<String, dynamic>;
        expect(payload['body'], isNot(contains('### Unresolved items')));
      }
    });

    test('includes draft=true in create payload when project.pr.draft is true', () async {
      final calls = <_ApiCall>[];
      final creator = PrCreator(
        credentials: const CredentialsConfig(
          entries: {'github-main': CredentialEntry.githubToken(token: 'ghp_test', repository: 'u/my-app')},
        ),
        apiRunner: _recordingRunner(
          calls,
          responses: [(statusCode: 201, body: '{"html_url":"https://github.com/u/my-app/pull/1","number":1}')],
        ),
      );

      await creator.create(
        project: makeProject(
          remoteUrl: 'https://github.com/u/my-app.git',
          credentialsRef: 'github-main',
          pr: const PrConfig(draft: true),
        ),
        task: _makeTask(),
        branch: 'dartclaw/task-1',
        base: 'main',
      );

      final payload = jsonDecode(calls.single.body!) as Map<String, dynamic>;
      expect(payload['draft'], isTrue);
    });

    test('applies labels through the issues labels endpoint', () async {
      final calls = <_ApiCall>[];
      final creator = PrCreator(
        credentials: const CredentialsConfig(
          entries: {'github-main': CredentialEntry.githubToken(token: 'ghp_test', repository: 'u/my-app')},
        ),
        apiRunner: _recordingRunner(
          calls,
          responses: [
            (statusCode: 201, body: '{"html_url":"https://github.com/u/my-app/pull/1","number":99}'),
            (statusCode: 200, body: '[{"name":"agent"},{"name":"automated"}]'),
          ],
        ),
      );

      final result = await creator.create(
        project: makeProject(
          remoteUrl: 'git@github.com:u/my-app.git',
          credentialsRef: 'github-main',
          pr: const PrConfig(labels: ['agent', 'automated']),
        ),
        task: _makeTask(),
        branch: 'dartclaw/task-1',
        base: 'main',
      );

      expect(result, isA<PrCreated>());
      expect(calls, hasLength(2));
      expect(calls[1].uri.path, '/repos/u/my-app/issues/99/labels');
      expect(jsonDecode(calls[1].body!)['labels'], ['agent', 'automated']);
    });

    test('returns PrCreationFailed when GitHub returns non-201 for PR creation', () async {
      final creator = PrCreator(
        credentials: const CredentialsConfig(
          entries: {'github-main': CredentialEntry.githubToken(token: 'ghp_test', repository: 'u/my-app')},
        ),
        apiRunner: (method, uri, {required headers, body}) async =>
            (statusCode: 422, body: '{"message":"A pull request already exists for dartclaw/task-1."}'),
      );

      final result = await creator.create(
        project: makeProject(remoteUrl: 'git@github.com:u/my-app.git', credentialsRef: 'github-main'),
        task: _makeTask(),
        branch: 'dartclaw/task-1',
        base: 'main',
      );

      expect(result, isA<PrCreationFailed>());
      final failed = result as PrCreationFailed;
      expect(failed.error, contains('HTTP 422'));
      expect(failed.details, contains('already exists'));
    });

    test('includes GitHub validation error reasons in the failure details', () async {
      final creator = PrCreator(
        credentials: const CredentialsConfig(
          entries: {'github-main': CredentialEntry.githubToken(token: 'ghp_test', repository: 'u/my-app')},
        ),
        apiRunner: (method, uri, {required headers, body}) async => (
          statusCode: 422,
          body:
              '{"message":"Validation Failed","errors":[{"resource":"PullRequest","code":"custom",'
              '"message":"No commits between main and dartclaw/task-1"}]}',
        ),
      );

      final result = await creator.create(
        project: makeProject(remoteUrl: 'git@github.com:u/my-app.git', credentialsRef: 'github-main'),
        task: _makeTask(),
        branch: 'dartclaw/task-1',
        base: 'main',
      );

      final failed = result as PrCreationFailed;
      expect(failed.details, 'Validation Failed: No commits between main and dartclaw/task-1');
    });

    test('returns PrCreationFailed when label application fails', () async {
      final creator = PrCreator(
        credentials: const CredentialsConfig(
          entries: {'github-main': CredentialEntry.githubToken(token: 'ghp_test', repository: 'u/my-app')},
        ),
        apiRunner: _recordingRunner(
          [],
          responses: [
            (statusCode: 201, body: '{"html_url":"https://github.com/u/my-app/pull/1","number":1}'),
            (statusCode: 403, body: '{"message":"Resource not accessible by personal access token"}'),
          ],
        ),
      );

      final result = await creator.create(
        project: makeProject(
          remoteUrl: 'git@github.com:u/my-app.git',
          credentialsRef: 'github-main',
          pr: const PrConfig(labels: ['agent']),
        ),
        task: _makeTask(),
        branch: 'dartclaw/task-1',
        base: 'main',
      );

      expect(result, isA<PrCreationFailed>());
      final failed = result as PrCreationFailed;
      expect(failed.error, contains('labels'));
      expect(failed.details, contains('Created PR https://github.com/u/my-app/pull/1'));
    });

    test('sends the JSON body over a real HTTP connection', () async {
      // Regression: the shipped path (no apiRunner) used to set `request.encoding` after
      // `content-type`, which IOSink refuses, so every real publish failed before reaching GitHub.
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final seen = <({String method, String path, String? contentType, String body})>[];
      server.listen((request) async {
        seen.add((
          method: request.method,
          path: request.uri.path,
          contentType: request.headers.value('content-type'),
          body: await utf8.decoder.bind(request).join(),
        ));
        request.response
          ..statusCode = 201
          ..headers.contentType = ContentType.json
          ..write('{"html_url":"https://github.com/u/my-app/pull/7","number":7}');
        await request.response.close();
      });

      final creator = PrCreator(
        credentials: const CredentialsConfig(
          entries: {'github-main': CredentialEntry.githubToken(token: 'ghp_test', repository: 'u/my-app')},
        ),
        apiBaseUri: Uri.parse('http://${server.address.address}:${server.port}'),
      );

      final result = await creator.create(
        project: makeProject(remoteUrl: 'git@github.com:u/my-app.git', credentialsRef: 'github-main'),
        task: _makeTask(),
        branch: 'dartclaw/task-1',
        base: 'main',
      );

      expect(result, isA<PrCreated>(), reason: '$result');
      expect((result as PrCreated).url, 'https://github.com/u/my-app/pull/7');
      expect(seen, hasLength(1));
      expect(seen.single.method, 'POST');
      expect(seen.single.path, '/repos/u/my-app/pulls');
      expect(seen.single.contentType, startsWith('application/json'));
      final payload = jsonDecode(seen.single.body) as Map<String, dynamic>;
      expect(payload['head'], 'dartclaw/task-1');
    });

    test('PrCreationResult subtypes support exhaustive switch', () {
      PrCreationResult result = const PrCreated('https://example.com');
      final _ = switch (result) {
        PrCreated(:final url) => 'created: $url',
        PrCreationFailed(:final error, :final details) => 'failed: $error ($details)',
      };
    });
  });
}
