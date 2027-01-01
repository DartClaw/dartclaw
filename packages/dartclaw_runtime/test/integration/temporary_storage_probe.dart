import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:test/test.dart';

/// Compare independent database and disk observations with a durable control in the same instance.
Future<void> expectTemporaryAbsent(
  Directory root,
  DatabaseBackend observer,
  Set<String> forbidden, {
  required String durableControl,
  String? durableAttachment,
}) async {
  final controls = <String>{};
  for (final row in await observer.query('SELECT tablename FROM pg_tables WHERE schemaname=current_schema()')) {
    final table = row['tablename']! as String;
    for (final item in await observer.query('SELECT row_to_json(t)::text AS doc FROM "$table" t')) {
      final doc = item['doc'] as String;
      for (final token in forbidden) {
        expect(doc.contains(token), isFalse, reason: 'disclosed in $table: $token');
      }
      if (doc.contains(durableControl) || doc.contains(durableAttachment ?? durableControl)) controls.add(table);
    }
  }
  expect(controls, containsAll(['messages', 'attachment_files', 'conversation_chunks']));
  var durableBytes = false;
  await for (final entry in root.list(recursive: true, followLinks: false)) {
    if (entry is! File) continue;
    final text = latin1.decode(await entry.readAsBytes());
    for (final token in forbidden) {
      expect(text.contains(token) || entry.path.contains(token), isFalse, reason: 'disclosed in ${entry.path}');
    }
    if (text.contains(durableAttachment ?? durableControl)) durableBytes = true;
  }
  expect(durableBytes, isTrue);
}
