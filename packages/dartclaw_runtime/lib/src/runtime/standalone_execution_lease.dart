import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show PosixProcessInspectionException, posixProcessIdentity, terminateProcessIdentities;
import 'package:path/path.dart' as p;

/// Reports why standalone execution ownership could not be acquired.
final class StandaloneExecutionLeaseException implements Exception {
  const new(this.message);

  final String message;

  @override
  String toString() => message;
}

/// The process that owns standalone execution and the run it executes.
///
/// [runId] is null until the owner has created its run. Both are null when the
/// lease is held but its record cannot be read.
final class const StandaloneExecutionOwner({final int? pid, final String? runId});

typedef _OwnerRecord = ({StandaloneExecutionOwner owner, Map<int, String> processes});

/// Holds the standalone session and KV state under one execution process.
///
/// The lock file carries the owner's record: its process, its run, and every
/// agent process spawned under it, so another process can name the owner and
/// the next owner can end what a dead one left running.
///
/// The lock is a per-process POSIX record lock that closing any handle on the
/// file drops. The owning process therefore reads and writes the record only
/// through the held handle, and answers questions about itself from memory.
final class StandaloneExecutionLease {
  new _(this.path, this._file, this._processes);

  static const _fileName = 'execution.owner.lock';

  /// Held paths of this process, null while acquisition is in progress.
  static final Map<String, StandaloneExecutionLease?> _held = {};

  final String path;
  final RandomAccessFile _file;
  final DateTime _startedAt = DateTime.now();
  final Map<int, String> _processes;
  String? _runId;
  Future<void> _writes = Future.value();
  bool _released = false;

  /// Takes ownership of [standaloneDir], ending the agent processes a dead owner left running.
  static Future<StandaloneExecutionLease> acquire(String standaloneDir) async {
    final directory = Directory(p.absolute(standaloneDir));
    await directory.create(recursive: true);
    final canonicalDir = await directory.resolveSymbolicLinks();
    final path = p.join(canonicalDir, _fileName);
    if (_held.containsKey(path)) throw _refusal(canonicalDir, _ownerInThisProcess(path));

    _held[path] = null;
    RandomAccessFile? file;
    try {
      file = await File(path).open(mode: FileMode.append);
      try {
        await file.lock(FileLock.exclusive);
      } on FileSystemException {
        final record = await _readRecord(file);
        if (record == null) rethrow;
        throw _refusal(canonicalDir, record.owner);
      }
      // The new record keeps the dead owner's processes until they have ended,
      // so an acquisition that fails or dies here leaves them to the next one.
      final previous = await _readRecord(file);
      final lease = StandaloneExecutionLease._(path, file, {...?previous?.processes});
      await lease._writeRecord();
      await lease._endInheritedProcesses(canonicalDir);
      return _held[path] = lease;
    } catch (error) {
      try {
        await file?.close();
      } finally {
        _held.remove(path);
      }
      if (error is FileSystemException) {
        throw StandaloneExecutionLeaseException(
          'Could not acquire standalone workflow execution lock for $canonicalDir: $error. '
          'Another execution may already be active; its process and run are unknown.',
        );
      }
      rethrow;
    }
  }

  /// Reports the current owner of [standaloneDir], or null when none is alive.
  ///
  /// Never waits for the owner and never creates a file or directory.
  static Future<StandaloneExecutionOwner?> probe(String standaloneDir) async {
    final directory = Directory(p.absolute(standaloneDir));
    if (!directory.existsSync()) return null;
    final path = p.join(await directory.resolveSymbolicLinks(), _fileName);
    if (_held.containsKey(path)) return _ownerInThisProcess(path);
    if (!File(path).existsSync()) return null;

    final file = await File(path).open();
    try {
      await file.lock(FileLock.shared);
      return null;
    } on FileSystemException {
      return (await _readRecord(file))?.owner ?? const StandaloneExecutionOwner();
    } finally {
      await file.close();
    }
  }

  /// Names [runId] as the run this owner executes.
  Future<void> recordRun(String runId) {
    _runId = runId;
    return _writeRecord();
  }

  /// Starts an agent process and records it, so the next owner can end it if this one dies.
  Future<Process> startProcess(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
    bool includeParentEnvironment = true,
  }) async {
    final process = await Process.start(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      environment: environment,
      includeParentEnvironment: includeParentEnvironment,
    );
    try {
      // Null when the process already exited, or on a platform without process identities.
      final identity = await posixProcessIdentity(process.pid);
      if (identity != null) {
        _processes[process.pid] = identity;
        await _writeRecord();
      }
      return process;
    } catch (_) {
      // An agent no later owner could find must not outlive this one.
      process.kill(ProcessSignal.sigkill);
      rethrow;
    }
  }

  Future<void> release() async {
    if (_released) return;
    _released = true;
    try {
      await _writes;
      await _file.truncate(0);
      await _file.unlock();
    } finally {
      try {
        await _file.close();
      } finally {
        _held.remove(path);
      }
    }
  }

  Future<void> _endInheritedProcesses(String canonicalDir) async {
    if (_processes.isEmpty) return;
    final Map<int, String> survivors;
    try {
      survivors = await terminateProcessIdentities(_processes);
    } on PosixProcessInspectionException catch (error) {
      throw StandaloneExecutionLeaseException(
        'Could not confirm that the previous standalone owner\'s agent processes ${_processes.keys.join(', ')} '
        'have stopped for $canonicalDir: $error',
      );
    }
    if (survivors.isNotEmpty) {
      throw StandaloneExecutionLeaseException(
        'The previous standalone owner\'s agent processes ${survivors.keys.join(', ')} did not stop for $canonicalDir. '
        'Stop them and try again.',
      );
    }
    _processes.clear();
    await _writeRecord();
  }

  /// Rewrites the record after any write in progress, because parallel steps
  /// spawn concurrently and the handle refuses overlapping operations.
  Future<void> _writeRecord() {
    if (_released) throw StateError('The standalone execution lease was already released');
    final write = _writes.then((_) async {
      final record = utf8.encode(
        '${jsonEncode({
          'pid': pid,
          'runId': _runId,
          'startedAt': _startedAt.toIso8601String(),
          'processes': {for (final entry in _processes.entries) '${entry.key}': entry.value},
        })}\n',
      );
      // Overwriting before truncating keeps the first line whole for a reader,
      // and for the next owner if this process dies in between.
      await _file.setPosition(0);
      await _file.writeFrom(record);
      await _file.truncate(record.length);
    });
    _writes = write.then((_) {}, onError: (_) {});
    return write;
  }

  static StandaloneExecutionOwner _ownerInThisProcess(String path) =>
      StandaloneExecutionOwner(pid: pid, runId: _held[path]?._runId);

  static StandaloneExecutionLeaseException _refusal(String canonicalDir, StandaloneExecutionOwner owner) =>
      StandaloneExecutionLeaseException(
        'A standalone workflow execution is already active for $canonicalDir: process ${owner.pid} '
        '${owner.runId == null ? 'is starting a run' : 'owns run ${owner.runId}'}.',
      );

  /// The record's first line, or null when it is empty, unreadable or being rewritten.
  static Future<_OwnerRecord?> _readRecord(RandomAccessFile file) async {
    try {
      await file.setPosition(0);
      final content = utf8.decode(await file.read(await file.length()));
      if (content.isEmpty) return null;
      if (jsonDecode(LineSplitter.split(content).first) case {
        'pid': final int pid,
        'runId': final String? runId,
        'processes': final Map<String, dynamic> processes,
      }) {
        return (
          owner: StandaloneExecutionOwner(pid: pid, runId: runId),
          processes: {for (final entry in processes.entries) int.parse(entry.key): entry.value as String},
        );
      }
    } on FormatException {
      // The owner is rewriting the record.
    } on FileSystemException {
      // Windows file locks also refuse reads.
    }
    return null;
  }
}
