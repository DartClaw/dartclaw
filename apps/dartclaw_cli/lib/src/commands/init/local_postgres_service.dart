import 'dart:io';

typedef ProcessRun = Future<ProcessResult> Function(String executable, List<String> arguments);

/// A PostgreSQL server installed on this host whose lifecycle the OS service
/// manager owns.
///
/// `init` only hands the server to that manager once; it never supervises,
/// restarts or stops it (ADR-060 §2).
abstract interface class LocalPostgresService {
  /// The installed server's start command, such as `brew services start
  /// postgresql@18`, or `null` when no startable server is installed.
  Future<List<String>?> startCommand();

  /// Runs [command] and waits until the server accepts connections, answering
  /// whether it does.
  Future<bool> start(List<String> command);
}

/// The newest Homebrew `postgresql@<major>` formula, 14 or later.
class HomebrewPostgresService implements LocalPostgresService {
  final ProcessRun _run;
  final Duration _readyTimeout;
  final Duration _pollInterval;

  new({
    ProcessRun? run,
    Duration readyTimeout = const Duration(seconds: 30),
    Duration pollInterval = const Duration(milliseconds: 500),
  }) : _run = run ?? Process.run,
       _readyTimeout = readyTimeout,
       _pollInterval = pollInterval;

  static final _formulaPattern = RegExp(r'^postgresql@(\d+)$');

  @override
  Future<List<String>?> startCommand() async {
    final formula = await _newestFormula();
    return formula == null ? null : ['brew', 'services', 'start', formula];
  }

  @override
  Future<bool> start(List<String> command) async {
    final started = await _runOrNull(command.first, command.sublist(1));
    if (started == null || started.exitCode != 0) return false;
    final prefix = await _runOrNull('brew', ['--prefix', command.last]);
    if (prefix == null || prefix.exitCode != 0) return false;
    final pgIsReady = '${(prefix.stdout as String).trim()}/bin/pg_isready';
    final deadline = DateTime.now().add(_readyTimeout);
    while (DateTime.now().isBefore(deadline)) {
      final probe = await _runOrNull(pgIsReady, ['-q']);
      if (probe != null && probe.exitCode == 0) return true;
      await Future<void>.delayed(_pollInterval);
    }
    return false;
  }

  Future<String?> _newestFormula() async {
    final listed = await _runOrNull('brew', ['list', '--formula', '-1']);
    if (listed == null || listed.exitCode != 0) return null;
    String? newest;
    var newestMajor = 13;
    for (final line in (listed.stdout as String).split('\n')) {
      final match = _formulaPattern.firstMatch(line.trim());
      final major = match == null ? null : int.parse(match[1]!);
      if (major != null && major > newestMajor) {
        newest = line.trim();
        newestMajor = major;
      }
    }
    return newest;
  }

  /// A host without Homebrew is an answer, not a failure.
  Future<ProcessResult?> _runOrNull(String executable, List<String> arguments) async {
    try {
      return await _run(executable, arguments);
    } on ProcessException {
      return null;
    }
  }
}
