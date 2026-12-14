import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' show Task;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowPullRequest, readPullRequestHandoff;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../helpers/factories.dart';

typedef _ApiCall = ({String method, Uri uri, String? body});
typedef _GhCall = ({
  List<String> arguments,
  String workingDirectory,
  Map<String, String> environment,
  String? body,
  Map<String, List<int>> files,
});

const _token = 'ghp_handoff_token';
const _created = (statusCode: 201, body: '{"html_url":"https://github.com/u/my-app/pull/7","number":7}');
const _patched = (statusCode: 200, body: '{}');

void main() {
  late Directory handoff;

  setUp(() => handoff = Directory.systemTemp.createTempSync('pr_attachment_upload_'));
  tearDown(() => handoff.deleteSync(recursive: true));

  Future<WorkflowPullRequest> writeHandoff({
    String base = 'main',
    String head = 'dartclaw/workflow/run-1',
    String imagePath = 'login.png',
    bool includeImageAlias = false,
  }) async {
    File(p.join(handoff.path, imagePath))
      ..parent.createSync(recursive: true)
      ..writeAsBytesSync([1, 2, 3]);
    File(p.join(handoff.path, 'login-flow.mp4')).writeAsBytesSync([4, 5, 6]);
    final file = File(p.join(handoff.path, 'pull-request.json'))
      ..writeAsStringSync(
        jsonEncode({
          'schemaVersion': '2',
          'base': base,
          'head': head,
          'headSha': 'a' * 40,
          'title': 'Show the login error',
          'body':
              'Why.\n\n![The login error state]($imagePath)\n\nThe login flow.\n![login-flow.mp4](login-flow.mp4)'
              '${includeImageAlias ? '\n\n![Same image](./$imagePath)' : ''}'
              '\n\n## Ship summary\n\nPRD: -',
          'attachments': [
            {'path': imagePath, 'alt': 'The login error state'},
            if (includeImageAlias) {'path': './$imagePath', 'alt': 'Same image'},
            {'path': 'login-flow.mp4', 'alt': null},
          ],
        }),
      );
    return readPullRequestHandoff(file.path);
  }

  ({PrCreator creator, List<_ApiCall> api, List<_GhCall> gh}) creator({
    required List<({int statusCode, String body})> responses,
    required ProcessResult Function(List<String> arguments) gh,
  }) {
    final apiCalls = <_ApiCall>[];
    final ghCalls = <_GhCall>[];
    var index = 0;
    return (
      creator: PrCreator(
        credentials: const CredentialsConfig(
          entries: {'github-main': CredentialEntry.githubToken(token: _token, repository: 'u/my-app')},
        ),
        apiRunner: (method, uri, {required headers, body}) async {
          apiCalls.add((method: method, uri: uri, body: body));
          return responses[index++];
        },
        gitHubCli: (arguments, {required workingDirectory, required environment}) async {
          final bodyIndex = arguments.indexOf('--body-file');
          ghCalls.add((
            arguments: arguments,
            workingDirectory: workingDirectory,
            environment: environment,
            body: bodyIndex < 0 ? null : File(arguments[bodyIndex + 1]).readAsStringSync(),
            files: {
              for (var i = 0; i < arguments.length - 1; i++)
                if (arguments[i] == '--attach')
                  arguments[i + 1]: File(p.join(workingDirectory, arguments[i + 1].split('#').first)).readAsBytesSync(),
            },
          ));
          return gh(arguments);
        },
      ),
      api: apiCalls,
      gh: ghCalls,
    );
  }

  ProcessResult ghResult(int exitCode, {String stdout = '', String stderr = ''}) =>
      ProcessResult(0, exitCode, stdout, stderr);
  ProcessResult modernGh(List<String> arguments, {int editExit = 0}) => arguments.first == '--version'
      ? ghResult(0, stdout: 'gh version 2.105.0 (2026-11-17)\n')
      : ghResult(
          editExit,
          stdout: 'https://github.com/u/my-app/pull/7\n',
          stderr: editExit == 0 ? '' : 'upload failed',
        );

  Future<PrCreationResult> create(PrCreator creator, WorkflowPullRequest pullRequest) => creator.create(
    project: makeProject(remoteUrl: 'git@github.com:u/my-app.git', credentialsRef: 'github-main'),
    task: Task(id: 'task-1', title: 'T', description: 'D', createdAt: DateTime.now()),
    branch: 'dartclaw/workflow/run-1',
    pullRequest: pullRequest,
  );

  String sentBody(List<_ApiCall> api, int index) =>
      (jsonDecode(api[index].body!) as Map<String, dynamic>)['body'] as String;

  test('the created body keeps the handoff\'s image references for gh to rewrite', () async {
    final fixture = creator(responses: [_created], gh: modernGh);

    await create(fixture.creator, await writeHandoff());

    final body = sentBody(fixture.api, 0);
    expect(body, startsWith('_Created by DartClaw task task-1_'));
    expect(body, contains('![The login error state](login.png)'));
    expect(body, contains('![login-flow.mp4](login-flow.mp4)'));
    expect(body, endsWith('## Ship summary\n\nPRD: -'));
  });

  test('uploads the attachments with gh pr edit, the token in the environment only', () async {
    final fixture = creator(responses: [_created, _created], gh: modernGh);
    final pullRequest = await writeHandoff(imagePath: 'screens/login.png');
    final directory = pullRequest.handoff!.directory;
    final originalBody = File(p.join(directory, pullRequestBodyFileName))..writeAsStringSync('Keep this file');

    for (var attempt = 0; attempt < 2; attempt++) {
      final result = await create(fixture.creator, pullRequest);
      expect(result, isA<PrCreated>().having((r) => r.warnings, 'warnings', isEmpty));
    }

    final edits = fixture.gh.where((call) => call.arguments.first == 'pr').toList();
    expect(edits.map((call) => call.workingDirectory).toSet(), hasLength(2));
    expect(originalBody.readAsStringSync(), 'Keep this file');
    final edit = edits.last;
    final bodyFile = p.join(edit.workingDirectory, pullRequestBodyFileName);
    expect(edit.arguments, [
      'pr',
      'edit',
      '7',
      '--repo',
      'github.com/u/my-app',
      '--body-file',
      bodyFile,
      '--attach',
      'screens/login.png#The login error state',
      '--attach',
      'login-flow.mp4',
    ]);
    for (final call in edits) {
      expect(call.workingDirectory, isNot(directory));
      expect(Directory(call.workingDirectory).existsSync(), isFalse);
      expect(call.files, {
        'screens/login.png#The login error state': [1, 2, 3],
        'login-flow.mp4': [4, 5, 6],
      });
    }
    expect(edit.environment, containsPair('GH_TOKEN', _token));
    expect(edit.environment, containsPair('GH_HOST', 'github.com'));
    expect(edit.environment, containsPair('GH_PROMPT_DISABLED', '1'));
    for (final call in fixture.gh) {
      expect(call.arguments.join(' '), isNot(contains(_token)));
    }
    expect(edit.body, sentBody(fixture.api, 0));
    expect(fixture.api.map((c) => c.method), ['POST', 'POST'], reason: 'a full upload needs no body repair');
  });

  test('two relative attachment paths to the same file keep both references', () async {
    final fixture = creator(responses: [_created, _patched], gh: modernGh);
    final pullRequest = await writeHandoff(includeImageAlias: true);

    final result = await create(fixture.creator, pullRequest) as PrCreated;

    expect(result.warnings, isEmpty);
    expect(fixture.gh.last.body, contains('![Same image](./login.png)'));
    expect(fixture.gh.last.files, containsPair('./login.png#Same image', [1, 2, 3]));
    expect(fixture.api.map((call) => call.method), ['POST']);
  });

  test('gh missing: the pull request stays, every reference is removed and each file is a warning', () async {
    final fixture = creator(
      responses: [_created, _patched],
      gh: (_) => throw const ProcessException('gh', ['--version'], 'No such file or directory'),
    );

    final result = await create(fixture.creator, await writeHandoff());

    expect(result, isA<PrCreated>());
    expect((result as PrCreated).warnings, [
      'login.png was not uploaded: gh is not installed',
      'login-flow.mp4 was not uploaded: gh is not installed',
    ]);
    expect(fixture.api.last.method, 'PATCH');
    expect(fixture.api.last.uri.path, '/repos/u/my-app/pulls/7');
    final repaired = (jsonDecode(fixture.api.last.body!) as Map<String, dynamic>)['body'] as String;
    expect(repaired, isNot(contains('](login.png)')));
    expect(repaired, isNot(contains('](login-flow.mp4)')));
    expect(repaired, contains('The login flow.'));
    expect(repaired, endsWith('## Ship summary\n\nPRD: -'));
  });

  test('gh without --attach is treated as unavailable', () async {
    final fixture = creator(
      responses: [_created, _patched],
      gh: (_) => ghResult(0, stdout: 'gh version 2.98.1 (2026-08-01)\n'),
    );

    final result = await create(fixture.creator, await writeHandoff()) as PrCreated;

    expect(result.warnings, everyElement(contains('gh 2.98 has no --attach (needs 2.99 or later)')));
    expect(fixture.gh, hasLength(1), reason: 'no edit is attempted');
    expect(fixture.api.last.method, 'PATCH');
  });

  test('a partial upload reads the pull request body to find and unlink the files that did not upload', () async {
    const uploadedBody =
        '_Created by DartClaw task task-1_\n\n---\nWhy.\n\n'
        '![The login error state](https://github.com/user-attachments/assets/abc)\n\n'
        'The login flow.\n![login-flow.mp4](login-flow.mp4)\n\n## Ship summary\n\nPRD: -';
    final fixture = creator(
      responses: [
        _created,
        (statusCode: 200, body: jsonEncode({'body': uploadedBody})),
        _patched,
      ],
      gh: (arguments) => modernGh(arguments, editExit: 1),
    );

    final result = await create(fixture.creator, await writeHandoff()) as PrCreated;

    expect(result.warnings, ['login-flow.mp4 was not uploaded: gh pr edit failed: upload failed']);
    expect(fixture.api.map((c) => c.method), ['POST', 'GET', 'PATCH']);
    final repaired = (jsonDecode(fixture.api.last.body!) as Map<String, dynamic>)['body'] as String;
    expect(repaired, contains('https://github.com/user-attachments/assets/abc'));
    expect(repaired, isNot(contains('](login-flow.mp4)')));
  });

  test('an attachment changed after validation is not uploaded and its reference is left out', () async {
    final fixture = creator(responses: [_created], gh: modernGh);
    final pullRequest = await writeHandoff();
    File(p.join(handoff.path, 'login-flow.mp4')).writeAsBytesSync([0]);

    final result = await create(fixture.creator, pullRequest) as PrCreated;

    expect(result.warnings, ['login-flow.mp4 was not uploaded: it changed after publish validated the handoff']);
    expect(fixture.gh.last.arguments, isNot(contains('login-flow.mp4')));
    final uploadedBody = fixture.gh.last.body;
    expect(uploadedBody, isNot(contains('](login-flow.mp4)')));
    expect(uploadedBody, contains('](login.png)'));
  });

  test('a handoff base or head other than the pull request\'s is reported, and DartClaw\'s wins', () async {
    final fixture = creator(responses: [_created], gh: modernGh);

    final result = await create(fixture.creator, await writeHandoff(base: 'develop', head: 'feat/login')) as PrCreated;

    final payload = jsonDecode(fixture.api.first.body!) as Map<String, dynamic>;
    expect((payload['base'], payload['head']), ('main', 'dartclaw/workflow/run-1'));
    expect(result.warnings, [
      allOf(contains('base "develop"'), contains('"main"')),
      allOf(contains('head "feat/login"'), contains('"dartclaw/workflow/run-1"')),
    ]);
  });
}
