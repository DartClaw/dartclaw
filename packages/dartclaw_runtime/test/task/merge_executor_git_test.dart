import 'dart:io';

import 'package:dartclaw_runtime/src/task/merge_executor.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'task_executor_test_support.dart' show initGitRepo;

// CRLF, no final newline and bytes that are not UTF-8: a file that went through a stash, a checkout filter or a
// text rewrite would differ.
const _userBytes = [0x6d, 0x69, 0x6e, 0x65, 0x0d, 0x0a, 0xff, 0x00, 0xe5];

void main() {
  late Directory repo;

  Future<String> git(List<String> args) async {
    final result = await Process.run('git', args, workingDirectory: repo.path);
    if (result.exitCode != 0) fail('git ${args.join(' ')}: ${result.stderr}');
    return (result.stdout as String).trim();
  }

  File file(String path) => File(p.join(repo.path, path));

  File write(String path, List<int> bytes) => file(path)
    ..parent.createSync(recursive: true)
    ..writeAsBytesSync(bytes);

  /// Commits [paths] on a new [branch] from the current commit, then returns to `main`.
  Future<void> branchAdding(String branch, List<String> paths) async {
    await git(['checkout', '-q', '-b', branch]);
    for (final path in paths) {
      write(path, 'from $branch\n'.codeUnits);
    }
    await git(['add', '-f', ...paths]);
    await git(['commit', '-q', '-m', branch]);
    await git(['checkout', '-q', 'main']);
  }

  setUp(() async {
    repo = await initGitRepo();
    await git(['config', 'user.email', 'fixture@example.com']);
    await git(['config', 'user.name', 'Fixture']);
  });
  tearDown(() => repo.delete(recursive: true));

  Future<MergeResult> merge(MergeStrategy strategy, {String branch = 'task'}) =>
      MergeExecutor(projectDir: repo.path)
          .merge(branch: branch, baseRef: 'main', taskId: 't1', taskTitle: 'Title', strategy: strategy);

  Matcher refusesNaming(List<String> paths) => throwsA(
    isA<PreMergeInvariantException>()
        .having((e) => (e.reason as UntrackedOverlap).paths, 'paths', paths)
        .having((e) => e.detail, 'detail', stringContainsInOrder(paths)),
  );

  for (final strategy in MergeStrategy.values) {
    group('${strategy.name} merge', () {
      final collisions = <String, ({String added, String user, List<String> ignore})>{
        'an untracked file': (added: 'notes.md', user: 'notes.md', ignore: const []),
        'an untracked file with a non-ASCII name': (added: 'å b.md', user: 'å b.md', ignore: const []),
        'an ignored file': (added: 'local.env', user: 'local.env', ignore: const ['local.env']),
        'an ignored file where the branch adds a directory': (added: 'out/a', user: 'out', ignore: const ['out']),
        'an ignored directory where the branch adds a file': (added: 'out', user: 'out/mine', ignore: const ['out']),
      };
      for (final MapEntry(key: name, value: collision) in collisions.entries) {
        test('refuses and keeps $name byte for byte', () async {
          write('.git/info/exclude', '${collision.ignore.join('\n')}\n'.codeUnits);
          await branchAdding('task', [collision.added]);
          final base = await git(['rev-parse', 'main']);
          write(collision.user, _userBytes);

          await expectLater(merge(strategy), refusesNaming([collision.user]));

          expect(file(collision.user).readAsBytesSync(), _userBytes);
          expect(await git(['rev-parse', 'main']), base);
          expect(await git(['symbolic-ref', '--short', 'HEAD']), 'main');
          expect(await git(['stash', 'list']), isEmpty);

          file(collision.user).deleteSync();
          if (collision.user.contains('/')) file(collision.user).parent.deleteSync();
          expect(await merge(strategy), isA<MergeSuccess>(), reason: 'the merge lands once the file is out of the way');
        });
      }

      for (final ignored in [false, true]) {
        test(
          'keeps ${ignored ? 'an ignored' : 'an untracked'} file the base ref tracks when HEAD is elsewhere',
          () async {
            await branchAdding('task', ['work.md']);
            await git(['branch', 'elsewhere']);
            write('on-main.md', 'main\n'.codeUnits);
            await git(['add', 'on-main.md']);
            await git(['commit', '-q', '-m', 'main moves']);
            await git(['checkout', '-q', 'elsewhere']);
            if (ignored) write('.git/info/exclude', 'on-main.md\n'.codeUnits);
            write('on-main.md', _userBytes);

            await expectLater(merge(strategy), refusesNaming(['on-main.md']));

            expect(file('on-main.md').readAsBytesSync(), _userBytes);
            expect(await git(['symbolic-ref', '--short', 'HEAD']), 'elsewhere');
          },
        );
      }

      test('lands beside untracked and ignored files that are not in the way', () async {
        write('.git/info/exclude', 'cache/\n'.codeUnits);
        await branchAdding('task', ['docs/work.md']);
        write('docs/mine.md', _userBytes);
        write('cache/mine', _userBytes);

        expect(await merge(strategy), isA<MergeSuccess>());

        expect(await git(['show', 'main:docs/work.md']), 'from task');
        expect(file('docs/mine.md').readAsBytesSync(), _userBytes);
        expect(file('cache/mine').readAsBytesSync(), _userBytes);
      });

      final refusals = {
        'an unusable identity': (key: 'user.name', value: '', reason: 'ident'),
        'a failing signer': (key: 'commit.gpgSign', value: 'true', reason: 'sign'),
      };
      for (final MapEntry(key: cause, value: refusal) in refusals.entries) {
        test('refuses a commit Git rejects for $cause, restores the checkout and can merge afterwards', () async {
          write('.git/info/exclude', 'cache/\n'.codeUnits);
          await branchAdding('task', ['docs/work.md']);
          await branchAdding('second', ['second.md']);
          write('docs/mine.md', _userBytes);
          write('cache/mine', _userBytes);
          final base = await git(['rev-parse', 'main']);
          final status = await git(['status', '--porcelain', '--ignored']);
          await git(['config', 'gpg.program', 'false']);
          await git(['config', refusal.key, refusal.value]);

          await expectLater(
            merge(strategy),
            throwsA(
              isA<PreMergeInvariantException>()
                  .having((e) => e.reason, 'reason', isA<RefusedByGit>())
                  .having((e) => e.detail, 'detail', contains(refusal.reason)),
            ),
          );

          expect(await git(['rev-parse', 'main']), base);
          expect(await git(['status', '--porcelain', '--ignored']), status);
          expect(file('.git/MERGE_HEAD').existsSync(), isFalse);
          expect(file('docs/mine.md').readAsBytesSync(), _userBytes);
          expect(file('cache/mine').readAsBytesSync(), _userBytes);

          await git(['config', '--unset', refusal.key]);
          await git(['config', 'user.name', 'Fixture']);
          expect(await merge(strategy, branch: 'second'), isA<MergeSuccess>());
          expect(await merge(strategy), isA<MergeSuccess>());
        });
      }

      test('refuses uncommitted changes to a tracked file and keeps them', () async {
        await branchAdding('task', ['work.md']);
        write('README.md', _userBytes);

        await expectLater(
          merge(strategy),
          throwsA(isA<PreMergeInvariantException>().having((e) => e.reason, 'reason', isA<UncleanIndex>())),
        );

        expect(file('README.md').readAsBytesSync(), _userBytes);
      });
    });
  }
}
