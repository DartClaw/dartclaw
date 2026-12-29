import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// A `github.com` repository as a checkout's `origin`, with a local bare repository answering every fetch and push.
///
/// Git runs a stand-in for `ssh`, so nothing leaves the machine. An `insteadOf` rewrite would not do: it also replaces
/// the push URL a publish resolves, which then names no GitHub repository.
final class GitHubSshRemote {
  /// Points `origin` of [checkout] at [repository] (`owner/name`) served by [bareRepo], and keeps the stand-in in
  /// [scriptDir].
  new install({
    required String checkout,
    required String repository,
    required String bareRepo,
    required Directory scriptDir,
  }) : _served = File(p.join(scriptDir.path, 'served.log')) {
    final ssh = File(p.join(scriptDir.path, 'ssh'))
      ..writeAsStringSync(
        '#!/bin/sh\n'
        r'service=${2%% *}'
        '\n'
        "printf '%s\\n' \"\$service\" >> '${_served.path}'\n"
        "exec git \"\${service#git-}\" '$bareRepo'\n",
      );
    _run('chmod', ['+x', ssh.path], scriptDir.path);
    _run('git', ['remote', 'set-url', 'origin', 'git@github.com:$repository.git'], checkout);
    _run('git', ['config', 'core.sshCommand', "'${ssh.path}'"], checkout);
    _run('git', ['config', 'ssh.variant', 'simple'], checkout);
  }

  final File _served;

  /// How often a client connected to push.
  int get pushes =>
      _served.existsSync() ? _served.readAsLinesSync().where((service) => service == 'git-receive-pack').length : 0;

  static void _run(String executable, List<String> arguments, String workingDirectory) {
    final result = Process.runSync(executable, arguments, workingDirectory: workingDirectory);
    if (result.exitCode != 0) fail('$executable ${arguments.join(' ')} failed: ${result.stderr}');
  }
}
