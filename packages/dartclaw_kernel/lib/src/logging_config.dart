import 'package:collection/collection.dart';

/// Configuration for the logging subsystem.
class LoggingConfig {
  /// Level used when neither the config file nor a CLI flag sets one.
  static const defaultLevel = 'INFO';

  /// format.
  final String format;

  /// file.
  final String? file;

  /// The level the config file or a CLI flag set, or null when neither did, so
  /// a consumer can choose its own default (the standalone workflow terminal
  /// uses WARNING) without overriding an operator's explicit choice.
  final String? configuredLevel;

  /// redactPatterns.
  final List<String> redactPatterns;

  /// [level] null means the config sets none; see [configuredLevel].
  const new({this.format = 'human', this.file, String? level, this.redactPatterns = const []})
    : configuredLevel = level;

  /// Default configuration.
  const new defaults() : this();

  /// Lowest severity written out: [configuredLevel], else [defaultLevel].
  String get level => configuredLevel ?? defaultLevel;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LoggingConfig &&
          format == other.format &&
          file == other.file &&
          configuredLevel == other.configuredLevel &&
          const ListEquality<String>().equals(redactPatterns, other.redactPatterns);

  @override
  int get hashCode => Object.hash(format, file, configuredLevel, Object.hashAll(redactPatterns));
}
