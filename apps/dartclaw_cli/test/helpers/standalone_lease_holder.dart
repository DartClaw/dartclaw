import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Another process that owns a standalone data directory while it executes a run.
final class StandaloneLeaseHolder {
  new _(this._process);

  /// Bounds a missing signal; compiling the fixture is slow under parallel test load.
  static const _deadline = Duration(seconds: 60);

  final Process _process;

  int get pid => _process.pid;

  /// Starts a child process and returns once it holds the lease of [standaloneDir] for [runId].
  ///
  /// The current test's teardown kills the child if it is still running.
  static Future<StandaloneLeaseHolder> start(String standaloneDir, {required String runId}) async {
    final library = await Isolate.resolvePackageUri(Uri.parse('package:dartclaw_runtime/dartclaw_runtime.dart'));
    if (library == null) throw StateError('Could not resolve dartclaw_runtime package root');
    final packageRoot = p.dirname(p.dirname(library.toFilePath()));
    final fixture = p.join(packageRoot, 'test', 'runtime', 'fixtures', 'standalone_lease_probe.dart');

    final process = await Process.start(Platform.resolvedExecutable, [fixture, standaloneDir, runId]);
    addTearDown(() async {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
    });
    final errors = process.stderr.transform(utf8.decoder).join();
    final firstLine = await process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .firstWhere((_) => true, orElse: () => '')
        .timeout(_deadline);
    if (!firstLine.startsWith('held ')) {
      throw StateError('The child did not take the standalone lease: $firstLine\n${await errors}');
    }
    return StandaloneLeaseHolder._(process);
  }

  /// Releases the lease and waits for the child to exit.
  Future<void> release() async {
    await _process.stdin.close();
    final code = await _process.exitCode.timeout(_deadline);
    if (code != 0) throw StateError('The standalone lease holder exited with code $code');
  }
}
