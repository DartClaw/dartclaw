import 'dart:convert';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import '../util/datetime_format.dart';
import 'evidence_locator.dart';
import 'evidence_record.dart';
import 'evidence_store.dart';

/// One validated JSONL drop of attributed evidence from a single source.
final class EvidenceDrop._(final String source, final EvidenceDropMode mode, final List<EvidenceRecordInput> records) {
  /// The filename suffix the knowledge inbox uses to recognize a drop.
  static const suffix = '.evidence.jsonl';

  static const _headerKeys = {'source', 'mode', 'wipe'};
  static const _recordKeys = {
    'external_id',
    'body',
    'url',
    'author',
    'created_at',
    'title',
    'domains',
    'metadata',
    'source',
  };
  static final _control = RegExp(r'[\x00-\x1f\x7f]');

  /// Parses a complete drop. The caller bounds its UTF-8 bytes before parsing.
  ///
  /// Throws [FormatException] naming the line and reason when the drop is invalid.
  static EvidenceDrop parse(String text) {
    final lines = const LineSplitter().convert(text).iterator;
    if (!lines.moveNext()) throw const FormatException('line 1: missing drop header');
    final (source, mode, wipe) = _atLine(1, () {
      final header = _object(lines.current, _headerKeys);
      final source = _identity(header['source'], 'source');
      final mode = switch (header['mode']) {
        'snapshot' => EvidenceDropMode.snapshot,
        'append' => EvidenceDropMode.append,
        _ => throw const FormatException('mode must be snapshot or append'),
      };
      final wipe = header.containsKey('wipe') ? header['wipe'] : false;
      if (wipe is! bool) throw const FormatException('wipe must be a boolean');
      if (wipe && mode != EvidenceDropMode.snapshot) throw const FormatException('wipe requires snapshot mode');
      return (source, mode, wipe);
    });
    final externalIds = <String>{};
    final records = <EvidenceRecordInput>[];
    for (var line = 2; lines.moveNext(); line++) {
      if (wipe) throw const FormatException('line 1: wipe requires an empty snapshot');
      records.add(
        _atLine(line, () {
          final json = _object(lines.current, _recordKeys);
          if (json.containsKey('source') && json['source'] != source) {
            throw const FormatException('record source must equal the header source');
          }
          final id = _identity(json['external_id'], 'external_id');
          EvidenceLocator(source, id).validateSize();
          if (!externalIds.add(id)) throw const FormatException('duplicate external_id');
          final url = _requiredText(json['url'], 'url');
          final uri = Uri.tryParse(url);
          if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http') || uri.host.isEmpty) {
            throw const FormatException('url must be an absolute HTTP or HTTPS URL');
          }
          final createdAt = json['created_at'];
          final instant = createdAt is String ? tryParseIsoInstant(createdAt) : null;
          if (instant == null) throw const FormatException('created_at must be an ISO-8601 instant');
          final metadata = json.containsKey('metadata') ? json['metadata'] : const <String, Object?>{};
          if (metadata is! Map<String, Object?>) throw const FormatException('metadata must be an object');
          return EvidenceRecordInput(
            externalId: id,
            body: _requiredText(json['body'], 'body'),
            url: url,
            author: _requiredText(json['author'], 'author'),
            createdAt: instant,
            title: json.containsKey('title') ? _text(json['title'], 'title') : null,
            domains: json.containsKey('domains')
                ? DomainLabels.parse(json['domains'], field: 'domains')
                : DomainLabels.empty,
            metadata: metadata,
          );
        }),
      );
    }
    if (mode == EvidenceDropMode.snapshot && records.isEmpty && !wipe) {
      throw const FormatException('line 1: an empty snapshot requires wipe: true');
    }
    return EvidenceDrop._(source, mode, List.unmodifiable(records));
  }

  static T _atLine<T>(int line, T Function() parse) {
    try {
      return parse();
    } on FormatException catch (error) {
      throw FormatException('line $line: ${error.message}');
    }
  }

  static Map<String, Object?> _object(String line, Set<String> keys) {
    if (line.trim().isEmpty) throw const FormatException('blank line');
    final Object? decoded;
    try {
      decoded = jsonDecode(
        line,
        reviver: (Object? key, Object? value) {
          // Reject values that cannot round-trip through UTF-8 JSON.
          if ((value is double && !value.isFinite) || _hasUnpairedSurrogate(key) || _hasUnpairedSurrogate(value)) {
            throw const FormatException();
          }
          return value;
        },
      );
    } on FormatException {
      throw const FormatException('invalid JSON');
    }
    if (decoded is! Map<String, Object?>) throw const FormatException('expected a JSON object');
    for (final key in decoded.keys) {
      if (!keys.contains(key)) throw FormatException('unknown key: $key');
    }
    return decoded;
  }

  static bool _hasUnpairedSurrogate(Object? value) =>
      value is String && value.runes.any((rune) => rune >= 0xd800 && rune <= 0xdfff);

  static String _text(Object? value, String field) {
    if (value is! String || value.contains('\u0000')) {
      throw FormatException('$field must be a string without NUL characters');
    }
    return value;
  }

  static String _requiredText(Object? value, String field) {
    final text = _text(value, field);
    if (text.isEmpty) throw FormatException('$field must not be empty');
    return text;
  }

  static String _identity(Object? value, String field) {
    if (value is! String || value.trim().isEmpty || _control.hasMatch(value)) {
      throw FormatException('$field must be a non-blank string without control characters');
    }
    return value;
  }
}
