import 'dart:async';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart' show MessageRedactor;
import 'package:logging/logging.dart';

import 'log_formatter.dart';
import 'log_redactor.dart';

const suppressLogServiceOutputZoneKey = 'dartclaw.testing.suppressLogServiceOutput';

/// Configures Dart's `logging` package with structured formatters and outputs.
///
/// Call [install] to set up root logger listener. Call [dispose] to flush
/// and close file sink on shutdown.
class LogService {
  static bool suppressOutputForTests = false;

  final LogFormatter _formatter;
  final LogFormatter? _terminalFormatter;
  final IOSink? _fileSink;
  final Level _level;
  final Level _terminalLevel;
  final void Function(String line) _terminal;
  StreamSubscription<LogRecord>? _subscription;
  bool _suppressOutput = false;

  /// [level] gates every record, so the file sink receives everything at or
  /// above it; [terminalLevel] (default [level]) further gates the terminal
  /// sink, which [terminal] replaces (default `stderr.writeln`).
  new({
    required LogFormatter formatter,
    LogFormatter? terminalFormatter,
    IOSink? fileSink,
    Level level = Level.INFO,
    Level? terminalLevel,
    void Function(String line)? terminal,
  }) : _formatter = formatter,
       _terminalFormatter = terminalFormatter,
       _fileSink = fileSink,
       _level = level,
       _terminalLevel = terminalLevel ?? level,
       _terminal = terminal ?? _writeStderr;

  /// Convenience factory from string config values.
  ///
  /// When [redactor] is provided, it is used for all log redaction (ignoring
  /// [redactPatterns]). Otherwise the default redactor includes [redactPatterns].
  factory fromConfig({
    String format = 'human',
    String? logFile,
    String level = 'INFO',
    String? terminalLevel,
    void Function(String line)? terminal,
    List<String> redactPatterns = const [],
    LogRedactor? redactor,
  }) {
    final effectiveRedactor = redactor ?? LogRedactor(redactor: MessageRedactor(extraPatterns: redactPatterns));
    final formatter = switch (format) {
      'json' => JsonFormatter(redactor: effectiveRedactor),
      _ => HumanFormatter(redactor: effectiveRedactor),
    };

    IOSink? fileSink;
    if (logFile != null) {
      fileSink = File(logFile).openWrite(mode: FileMode.append);
    }

    return LogService(
      formatter: formatter,
      terminalFormatter: formatter is HumanFormatter && stderr.hasTerminal
          ? HumanFormatter(redactor: effectiveRedactor, colorize: true)
          : null,
      fileSink: fileSink,
      level: _parseLevel(level),
      terminalLevel: terminalLevel == null ? null : _parseLevel(terminalLevel),
      terminal: terminal,
    );
  }

  static Level _parseLevel(String name) =>
      Level.LEVELS.firstWhere((l) => l.name == name.toUpperCase(), orElse: () => Level.INFO);

  // Resolves `stderr` per call so an `IOOverrides` zone in force at [install] applies.
  static void _writeStderr(String line) => stderr.writeln(line);

  /// Installs the root logger listener. Replaces any previous listener
  /// installed by this service.
  void install() {
    Logger.root.level = _level;
    _subscription?.cancel();
    _suppressOutput = Zone.current[suppressLogServiceOutputZoneKey] == true;
    _subscription = Logger.root.onRecord.listen(_handleRecord);
  }

  void _handleRecord(LogRecord record) {
    late final plain = _formatter.format(record);
    if (record.level >= _terminalLevel && !_suppressOutput && !suppressOutputForTests) {
      _terminal(_terminalFormatter?.format(record) ?? plain);
    }
    _fileSink?.writeln(plain);
  }

  /// Flush and close file sink. Safe to call multiple times.
  Future<void> dispose() async {
    await _subscription?.cancel();
    _subscription = null;
    await _fileSink?.flush();
    await _fileSink?.close();
  }
}
