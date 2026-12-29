import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:io';

import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:test/test.dart';

import '../helpers/factories.dart';
import 'task_executor_test_support.dart' show initGitRepo;

GitRunner _fakeRunner({int exitCode = 0, String stdout = '', String stderr = ''}) =>
    RecordingGitRunner(defaultResult: ProcessResult(0, exitCode, stdout, stderr)).run;

RecordingGitRunner _recordingRunner({int exitCode = 0, String stderr = ''}) =>
    RecordingGitRunner(defaultResult: ProcessResult(0, exitCode, '', stderr));

void main() {
  group('RemotePushService', () {
    test('returns PushSuccess on exit code 0', () async {
      final service = RemotePushService(processRunner: _fakeRunner());
      final result = await service.push(project: makeProject(), branch: 'dartclaw/task-1');
      expect(result, isA<PushSuccess>());
    });

    test('returns PushAuthFailure when stderr contains "Permission denied"', () async {
      final service = RemotePushService(
        processRunner: _fakeRunner(exitCode: 128, stderr: 'Permission denied (publickey).'),
      );
      final result = await service.push(project: makeProject(), branch: 'dartclaw/task-1');
      expect(result, isA<PushAuthFailure>());
      final failure = result as PushAuthFailure;
      expect(failure.details, contains('Authentication denied'));
    });

    test('returns PushAuthFailure when stderr contains "Authentication failed"', () async {
      final service = RemotePushService(
        processRunner: _fakeRunner(exitCode: 128, stderr: 'remote: Authentication failed for ...'),
      );
      final result = await service.push(project: makeProject(), branch: 'dartclaw/task-1');
      expect(result, isA<PushAuthFailure>());
    });

    test('returns PushAuthFailure when stderr contains "could not read Username"', () async {
      final service = RemotePushService(
        processRunner: _fakeRunner(exitCode: 128, stderr: 'fatal: could not read Username for https://...'),
      );
      final result = await service.push(project: makeProject(), branch: 'dartclaw/task-1');
      expect(result, isA<PushAuthFailure>());
    });

    test('returns PushRejected when stderr contains "rejected"', () async {
      final service = RemotePushService(
        processRunner: _fakeRunner(
          exitCode: 1,
          stderr: '! [rejected] dartclaw/task-1 -> dartclaw/task-1 (non-fast-forward)',
        ),
      );
      final result = await service.push(project: makeProject(), branch: 'dartclaw/task-1');
      expect(result, isA<PushRejected>());
    });

    test('returns PushRejected when stderr contains "non-fast-forward"', () async {
      final service = RemotePushService(
        processRunner: _fakeRunner(
          exitCode: 1,
          stderr: 'Updates were rejected because the remote contains work (non-fast-forward).',
        ),
      );
      final result = await service.push(project: makeProject(), branch: 'dartclaw/task-1');
      expect(result, isA<PushRejected>());
    });

    test('returns PushError on generic non-zero exit', () async {
      final service = RemotePushService(
        processRunner: _fakeRunner(exitCode: 128, stderr: 'fatal: repository not found'),
      );
      final result = await service.push(project: makeProject(), branch: 'dartclaw/task-1');
      expect(result, isA<PushError>());
      final error = result as PushError;
      expect(error.message, contains('repository not found'));
    });

    test('calls git push with correct args', () async {
      final git = _recordingRunner();
      final service = RemotePushService(processRunner: git.run);

      await service.push(
        project: makeProject(localPath: '/data/my-app'),
        branch: 'dartclaw/task-1',
      );

      expect(git.calls, hasLength(1));
      expect(git.calls.single.arguments, ['push', 'origin', 'dartclaw/task-1']);
      expect(git.calls.single.workingDirectory, '/data/my-app');
      // Push needs insteadOf/proxy/sshCommand from user or system git config.
      expect(git.calls.single.noSystemConfig, isFalse);
    });

    test('workflow push transfers the selected object to the configured project destination', () async {
      const revision = '0123456789012345678901234567890123456789';
      const destination = 'https://example.test/project.git';
      const branch = 'dartclaw/workflow/publish';
      final git = _recordingRunner()..setResponse(['remote', 'get-url'], ProcessResult(0, 0, '$destination\n', ''));
      final service = RemotePushService(processRunner: git.run);

      final result = await service.push(
        project: makeProject(remoteUrl: destination),
        branch: branch,
        sourceRevision: revision,
        expectedDestination: destination,
      );

      expect(result, isA<PushSuccess>());
      expect(git.calls[0].arguments, ['remote', 'get-url', '--all', '--push', 'origin']);
      expect(git.calls[1].arguments, [
        '-c',
        'core.hooksPath=/dev/null',
        '-c',
        'core.fsmonitor=false',
        'push',
        '--no-follow-tags',
        '--',
        'origin',
        '$revision:refs/heads/$branch',
      ]);
    });

    for (final explicitPushUrl in [true, false]) {
      test('credentialed workflow honors Git push routing (explicitPushUrl=$explicitPushUrl)', () async {
        final repo = await initGitRepo();
        addTearDown(() => repo.deleteSync(recursive: true));
        final bare = Directory.systemTemp.createTempSync('reviewed-push-');
        addTearDown(() => bare.deleteSync(recursive: true));
        Future<String> git(List<String> args) async {
          final result = await Process.run('git', args, workingDirectory: repo.path);
          expect(result.exitCode, 0, reason: result.stderr as String);
          return (result.stdout as String).trim();
        }

        const projectUrl = 'git@github.com:acme/repo.git';
        const canonicalUrl = 'https://github.com/acme/repo.git';
        const pushAlias = 'fixture://reviewed-repo';
        final target = 'file://${bare.path}/reviewed.git';
        final unrelated = 'file://${bare.path}/unrelated.git';
        await git(['init', '--bare', '${bare.path}/reviewed.git']);
        await git(['init', '--bare', '${bare.path}/unrelated.git']);
        await git(['remote', 'add', 'origin', projectUrl]);
        if (explicitPushUrl) await git(['remote', 'set-url', '--push', 'origin', pushAlias]);
        await git(['config', 'url.$target.insteadOf', explicitPushUrl ? pushAlias : canonicalUrl]);
        await git(['config', 'url.$unrelated.insteadOf', target]);
        final revision = await git(['rev-parse', 'HEAD']);
        final project = makeProject(remoteUrl: projectUrl, localPath: repo.path, credentialsRef: 'fixture');
        final service = RemotePushService(
          credentials: const CredentialsConfig(entries: {'fixture': CredentialEntry.githubToken(token: 'ghp_test')}),
          dataDir: bare.path,
        );
        addTearDown(service.dispose);

        final destination = await service.workflowPushDestination(project);
        expect(destination, target);
        final result = await service.push(
          project: project,
          branch: 'publish',
          sourceRevision: revision,
          expectedDestination: destination,
        );
        expect(result, isA<PushSuccess>());
        expect(await git(['--git-dir=${bare.path}/reviewed.git', 'rev-parse', 'refs/heads/publish']), revision);
        expect(await git(['--git-dir=${bare.path}/unrelated.git', 'for-each-ref']), isEmpty);
      });
    }

    test('a GitHub-token push to a push URL on another host sends that host no credential', () async {
      final repo = await initGitRepo();
      addTearDown(() => repo.deleteSync(recursive: true));
      final dataDir = Directory.systemTemp.createTempSync('foreign-push-');
      addTearDown(() => dataDir.deleteSync(recursive: true));
      final authorizations = <String>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        final authorization = request.headers.value(HttpHeaders.authorizationHeader);
        if (authorization != null) authorizations.add(authorization);
        await request.drain<void>();
        request.response
          ..statusCode = HttpStatus.unauthorized
          ..headers.set(HttpHeaders.wwwAuthenticateHeader, 'Basic realm="foreign"');
        await request.response.close();
      });
      Future<String> git(List<String> args) async {
        final result = await Process.run('git', args, workingDirectory: repo.path);
        expect(result.exitCode, 0, reason: result.stderr as String);
        return (result.stdout as String).trim();
      }

      const projectUrl = 'git@github.com:acme/repo.git';
      await git(['remote', 'add', 'origin', projectUrl]);
      await git(['config', 'remote.origin.pushurl', 'http://127.0.0.1:${server.port}/foreign.git']);
      final revision = await git(['rev-parse', 'HEAD']);
      final project = makeProject(remoteUrl: projectUrl, localPath: repo.path, credentialsRef: 'fixture');
      final service = RemotePushService(
        credentials: const CredentialsConfig(entries: {'fixture': CredentialEntry.githubToken(token: 'ghp_test')}),
        dataDir: dataDir.path,
      );
      addTearDown(service.dispose);

      final result = await service.push(
        project: project,
        branch: 'publish',
        sourceRevision: revision,
        expectedDestination: await service.workflowPushDestination(project),
      );

      expect(result, isA<PushAuthFailure>());
      expect(authorizations, isEmpty);
    });

    test('local-path projects push without remote.origin.url override', () async {
      final git = _recordingRunner();
      final service = RemotePushService(processRunner: git.run);

      await service.push(
        project: makeProject(remoteUrl: '', localPath: '/data/live-checkout'),
        branch: 'dartclaw/task-1',
      );

      expect(git.calls, hasLength(1));
      expect(git.calls.single.arguments, ['push', 'origin', 'dartclaw/task-1']);
      expect(git.calls.single.arguments, isNot(contains('-c')));
    });

    test('GitHub token credentials normalize SSH remotes to HTTPS and disable prompts', () async {
      final git = _recordingRunner();
      final service = RemotePushService(
        credentials: const CredentialsConfig(entries: {'github-main': CredentialEntry.githubToken(token: 'ghp_test')}),
        dataDir: '/tmp/dartclaw-test',
        processRunner: git.run,
      );

      await service.push(
        project: makeProject(remoteUrl: 'git@github.com:acme/repo.git', credentialsRef: 'github-main'),
        branch: 'dartclaw/task-1',
      );

      expect(git.calls, hasLength(1));
      expect(
        git.calls.single.arguments,
        containsAll(['-c', 'remote.origin.url=https://github.com/acme/repo.git', 'push', 'origin', 'dartclaw/task-1']),
      );
      expect(git.calls.single.environment['GIT_TERMINAL_PROMPT'], '0');
      expect(git.calls.single.environment['GCM_INTERACTIVE'], 'never');
      expect(git.calls.single.environment['GIT_CONFIG_COUNT'], '1');
      expect(git.calls.single.environment['GIT_CONFIG_KEY_0'], 'credential.helper');
      expect(git.calls.single.environment['GIT_CONFIG_VALUE_0'], '');
      expect(git.calls.single.environment['GIT_ASKPASS'], isNotNull);
    });

    test('a tracking-ref fetch reads the remote with the push credentials and reports a branch it lacks', () async {
      final repo = await initGitRepo();
      addTearDown(() => repo.deleteSync(recursive: true));
      final bare = Directory.systemTemp.createTempSync('tracking-ref-');
      addTearDown(() => bare.deleteSync(recursive: true));
      Future<String> git(List<String> args) async {
        final result = await Process.run('git', args, workingDirectory: repo.path);
        expect(result.exitCode, 0, reason: result.stderr as String);
        return (result.stdout as String).trim();
      }

      // The checkout's own URL leads nowhere, so only the credential plan's HTTPS URL can answer.
      const projectUrl = 'git@github.com:acme/repo.git';
      await git(['init', '--bare', '${bare.path}/remote.git']);
      await git(['push', '${bare.path}/remote.git', 'HEAD:release/1.0']);
      await git(['remote', 'add', 'origin', projectUrl]);
      await git(['config', 'url.file://${bare.path}/missing.git.insteadOf', projectUrl]);
      await git(['config', 'url.file://${bare.path}/remote.git.insteadOf', 'https://github.com/acme/repo.git']);
      final diverged = await git(['commit-tree', 'HEAD^{tree}', '-m', 'Rewritten since']);
      await git(['update-ref', 'refs/remotes/origin/release/1.0', diverged]);
      final service = RemotePushService(
        credentials: const CredentialsConfig(entries: {'fixture': CredentialEntry.githubToken(token: 'ghp_test')}),
        dataDir: bare.path,
      );
      addTearDown(service.dispose);
      final project = makeProject(remoteUrl: projectUrl, localPath: repo.path, credentialsRef: 'fixture');

      final found = await service.fetchTrackingRef(project: project, branch: 'release/1.0');
      expect(found.exitCode, 0, reason: found.stderr as String);
      expect(await git(['rev-parse', 'refs/remotes/origin/release/1.0']), await git(['rev-parse', 'HEAD']));

      await git(['branch', 'release/2.0']);
      final missing = await service.fetchTrackingRef(project: project, branch: 'release/2.0');
      expect(missing.exitCode, isNot(0));
    });

    test('a tracking-ref fetch without usable credentials never reaches Git', () async {
      final git = _recordingRunner();
      final service = RemotePushService(credentials: const CredentialsConfig.defaults(), processRunner: git.run);

      final result = await service.fetchTrackingRef(
        project: makeProject(remoteUrl: 'git@github.com:acme/repo.git', credentialsRef: 'github-main'),
        branch: 'main',
      );

      expect(result.exitCode, isNot(0));
      expect(result.stderr, contains('Credential "github-main" was not found'));
      expect(git.calls, isEmpty);
    });

    test('GitHub projects fail fast before push when credentials are missing', () async {
      final service = RemotePushService(credentials: const CredentialsConfig.defaults(), processRunner: _fakeRunner());

      final result = await service.push(
        project: makeProject(remoteUrl: 'git@github.com:acme/repo.git', credentialsRef: 'github-main'),
        branch: 'dartclaw/task-1',
      );

      expect(result, isA<PushAuthFailure>());
      expect((result as PushAuthFailure).details, contains('Credential "github-main" was not found'));
    });

    test('auth failure does not expose credential values in result', () async {
      final project = makeProject(credentialsRef: 'my-secret-key');
      final service = RemotePushService(
        processRunner: _fakeRunner(exitCode: 128, stderr: 'Permission denied (publickey).'),
      );
      final result = await service.push(project: project, branch: 'dartclaw/task-1');
      expect(result, isA<PushAuthFailure>());
      // Details should reference the credential name, not any secret value.
      final details = (result as PushAuthFailure).details;
      expect(details, contains('my-secret-key'));
      // No actual key/token values should appear (no real values in test, so just check format).
      expect(details, isNot(contains('actual-secret')));
    });

    test('PushResult subtypes support exhaustive switch', () {
      // Compile-time check that sealed class is exhaustive.
      PushResult result = const PushSuccess();
      final _ = switch (result) {
        PushSuccess() => 'success',
        PushAuthFailure(:final details) => 'auth: $details',
        PushRejected(:final reason) => 'rejected: $reason',
        PushError(:final message) => 'error: $message',
      };
    });
  });
}
