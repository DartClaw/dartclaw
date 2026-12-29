import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_runtime/src/runtime/standalone_execution_lease.dart';

/// Takes the standalone lease of a directory in a process of its own.
///
/// `<dir>` acquires and releases. `<dir> <runId> [executable args...]` records
/// the run, starts the given command under the lease, prints `held <agent pid>`
/// (or `held -`), and releases when a line or EOF arrives on stdin. A refusal
/// prints its message and exits 3.
Future<void> main(List<String> args) async {
  final StandaloneExecutionLease lease;
  try {
    lease = await StandaloneExecutionLease.acquire(args.first);
  } on StandaloneExecutionLeaseException catch (error) {
    stdout.writeln(error.message);
    exitCode = 3;
    return;
  }
  if (args.length > 1) {
    await lease.recordRun(args[1]);
    final agent = args.length > 2 ? await lease.startProcess(args[2], args.sublist(3)) : null;
    stdout.writeln('held ${agent?.pid ?? '-'}');
    await stdout.flush();
    await stdin.transform(utf8.decoder).transform(const LineSplitter()).isEmpty;
  }
  await lease.release();
}
