import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:test/test.dart';

void main() {
  test('a valid drop keeps source identity, fields and per-record labels', () {
    final drop = EvidenceDrop.parse(
      [
        _snapshot,
        jsonEncode({
          ..._record,
          'external_id': ' commit:% ö/ ',
          'title': 'Original title',
          'source': 'git:dartclaw',
          'metadata': {
            'nested': [1, true],
          },
          'domains': [' Eng ', 'eng'],
        }),
        jsonEncode({
          ..._record,
          'external_id': 'two',
          'domains': ['sales'],
        }),
        jsonEncode({..._record, 'external_id': 'three', 'domains': <String>[]}),
        jsonEncode({..._record, 'external_id': 'four'}),
        '',
      ].join('\r\n'),
    );

    expect(drop.source, 'git:dartclaw');
    expect(drop.mode, EvidenceDropMode.snapshot);
    expect(drop.records.map((record) => record.domains.values), [
      ['eng'],
      ['sales'],
      [],
      [],
    ]);
    final first = drop.records.first;
    expect(first.externalId, ' commit:% ö/ ');
    expect(first.title, 'Original title');
    expect(first.body, 'Original body\nwith a newline.');
    expect(first.author, 'Kim');
    expect(first.url, 'https://example.test/dartclaw/commit/abc');
    expect(first.createdAt, DateTime.utc(2026, 11, 1, 10, 0));
    expect(first.metadata, {
      'nested': [1, true],
    });
  });

  test('invalid records name the first offending line', () {
    final second = {..._record, 'external_id': 'two'};
    final noAuthor = Map<String, Object?>.of(second)..remove('author');
    for (final (value, detail) in [
      ('{broken', 'JSON'),
      (jsonEncode(noAuthor), 'author'),
      (jsonEncode({...second, 'source': 'different'}), 'source'),
      (
        jsonEncode({
          ...second,
          'domains': ['Eng team'],
        }),
        'Eng team',
      ),
      (
        jsonEncode({
          ...second,
          'domain': ['eng'],
        }),
        'domain',
      ),
      (jsonEncode(_record), 'external_id'),
      (jsonEncode({...second, 'url': '/commit/abc'}), 'url'),
      (jsonEncode({...second, 'url': 'https:commit/abc'}), 'url'),
      (jsonEncode({...second, 'url': 'javascript:alert(1)'}), 'url'),
      (jsonEncode({...second, 'created_at': '2026-02-30T10:00:00Z'}), 'created_at'),
      (jsonEncode({...second, 'external_id': 'x\u0000y'}), 'external_id'),
      (jsonEncode({...second, 'external_id': ' '}), 'external_id'),
      (jsonEncode({...second, 'title': null}), 'title'),
      (jsonEncode({...second, 'title': 'x\u0000y'}), 'title'),
      (jsonEncode({...second, 'domains': null}), 'domains'),
      (jsonEncode({...second, 'metadata': []}), 'metadata'),
      (jsonEncode({...second, 'metadata': 0}).replaceFirst('"metadata":0', '"metadata":{"x":1e400}'), 'invalid JSON'),
      (
        jsonEncode({...second, 'external_id': 'placeholder'}).replaceFirst('"placeholder"', r'"\ud800"'),
        'invalid JSON',
      ),
      (jsonEncode({...second, 'metadata': 0}).replaceFirst('"metadata":0', r'"metadata":{"\ud800":1}'), 'invalid JSON'),
      ('', 'blank'),
    ]) {
      _expectError('$_snapshot\n${jsonEncode(_record)}\n$value\n', 3, detail);
    }
  });

  test('requires a header and rejects invalid header fields', () {
    for (final (value, detail) in [
      ('', 'header'),
      (jsonEncode(_record), 'external_id'),
      ('{"source":"git:dartclaw","mode":"replace"}', 'mode'),
      ('{"source":" ","mode":"append"}', 'source'),
      ('{"source":"x","mode":"append","wipe":null}', 'wipe'),
      ('{"source":"x","mode":"append","extra":true}', 'extra'),
    ]) {
      _expectError(value, 1, detail);
    }
  });

  test('only an empty snapshot can declare a wipe', () {
    _expectError('$_snapshot\n', 1, 'wipe');
    final wipe = EvidenceDrop.parse('{"source":"x","mode":"snapshot","wipe":true}\n');
    expect(wipe.records, isEmpty);
    expect(wipe.mode, EvidenceDropMode.snapshot);
    _expectError('{"source":"x","mode":"snapshot","wipe":true}\n${jsonEncode(_record)}', 1, 'wipe');
    _expectError('{"source":"x","mode":"append","wipe":true}', 1, 'wipe');
    expect(EvidenceDrop.parse('{"source":"x","mode":"append","wipe":false}').records, isEmpty);
  });

  test('the worked evidence drop in the inbox recipe parses unchanged', () async {
    final library = await Isolate.resolvePackageUri(Uri.parse('package:dartclaw_runtime/dartclaw_runtime.dart'));
    final guide = File.fromUri(library!.resolve('../../../docs/guide/recipes/04-knowledge-inbox.md'))
        .readAsStringSync();
    final blocks = RegExp(r'```jsonl\r?\n([\s\S]*?)```').allMatches(guide);
    final worked = EvidenceDrop.parse(blocks.single.group(1)!);
    expect(worked.source, 'git:dartclaw');
    expect(worked.mode, EvidenceDropMode.snapshot);
    expect(worked.records.single.domains.values, ['eng']);
  });
}

const _snapshot = '{"source":"git:dartclaw","mode":"snapshot"}';
const _record = {
  'external_id': 'one',
  'author': 'Kim',
  'body': 'Original body\nwith a newline.',
  'url': 'https://example.test/dartclaw/commit/abc',
  'created_at': '2026-11-01T11:00:00+01:00',
};

void _expectError(String value, int line, String detail) {
  expect(
    () => EvidenceDrop.parse(value),
    throwsA(
      isA<FormatException>()
          .having((error) => error.message, 'line', startsWith('line $line:'))
          .having((error) => error.message, 'reason', contains(detail)),
    ),
  );
}
