import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'atomic_write.dart';
import 'postgres_backend.dart';
import 'postgres_schema_gate.dart';
import 'uuid_validation.dart';

/// The conversation owner publishes a verified draft together with its original.
/// The file ID is immutable across branches. Each use belongs to one session lifetime.
final class PostgresAttachments {
  new(this._backend) : _volume = PostgresInstallation(_backend.installation!.attachments);

  final PostgresBackend _backend;
  final PostgresInstallation _volume;

  /// Rechecks the current reader against the source channel grant at the point of use.
  bool Function(Session session, String sender, String scope)? channelAccess;

  Future<void> _checkVolume() => _validateVolume(_backend, _volume);

  /// Checks the isolated attachment copy without publishing a draft or changing grants.
  static Future<int> verifyRestore(DatabaseBackend db, PostgresInstallation installation) async {
    final volume = PostgresInstallation(installation.attachments);
    await _validateVolume(db, volume);
    final rows = await db.query("SELECT id,manifest FROM attachment_files WHERE stage='ready'");
    for (final row in rows) {
      final metadata = jsonDecode(row['manifest']! as String) as Map<String, dynamic>;
      await _verify(_payload(volume, row['id']! as String), metadata);
    }
    return rows.length;
  }

  static Future<void> _validateVolume(DatabaseBackend db, PostgresInstallation volume) async {
    final path = volume.marker.parent.path;
    if (await FileSystemEntity.type(path, followLinks: false) != FileSystemEntityType.directory ||
        !Platform.isWindows && (await volume.marker.parent.stat()).mode & 0x1ff != 0x1c0) {
      throw StateError('Attachment directory unavailable');
    }
    final marker = await volume.readIdentity();
    if (marker == null ||
        marker != (await db.query('SELECT installation_id FROM dartclaw_schema')).single['installation_id']) {
      throw StateError('Attachment directory belongs to another installation');
    }
  }

  File _file(String id) => _payload(_volume, id);
  static File _payload(PostgresInstallation volume, String id) {
    if (!isValidUuid(id)) throw StateError('Invalid attachment identity');
    return File(p.join(volume.marker.parent.path, id));
  }

  /// The ID binds the expected bytes to this upload before any file operation (ADR-074).
  Future<void> stage(
    String sessionId,
    Map<String, dynamic> metadata,
    List<int> bytes, {
    int? expectedLifetime,
    Future<void> Function(String id)? beforeWrite,
    Future<void> Function(String id)? afterWrite,
  }) => _backend.writer!.admit(() async {
    final id = metadata['id'] as String;
    final target = _file(id);
    await _checkVolume();
    await _backend.transaction((tx) async {
      final lifetime =
          (await tx.query('SELECT lifetime FROM sessions WHERE id=? FOR UPDATE', [sessionId])).single['lifetime']!
              as int;
      if (expectedLifetime != null && expectedLifetime != lifetime) throw StateError('Conversation lifetime changed');
      await tx.execute("INSERT INTO attachment_files (id,manifest,stage) VALUES (?,?,'writing')", [
        id,
        jsonEncode(metadata),
      ]);
      await tx.execute("INSERT INTO attachment_uses (session_id,lifetime,attachment_id,message_id) VALUES (?,?,?,'')", [
        sessionId,
        lifetime,
        id,
      ]);
    });
    await beforeWrite?.call(id);
    _backend.writer!.checkAdmission();
    await _checkVolume();
    await atomicWriteBytes(target, bytes, restrictPermissions: true);
    await afterWrite?.call(id);
    await _verify(target, metadata);
    if (!await _publish(id)) throw StateError('Upload lost its destination');
  });

  // A clear may have retired the draft while the upload was outside PostgreSQL. No removal ID is assigned
  // here, so an operator can match the retired upload to its original target until collection claims it.
  Future<bool> _publish(String id) async {
    final row = await _backend.query(
      """
      UPDATE attachment_files SET
        stage=CASE WHEN live THEN 'ready' ELSE 'retired' END
      FROM (SELECT EXISTS(SELECT 1 FROM attachment_uses WHERE attachment_id=?) AS live) grants
      WHERE id=? AND stage='writing' RETURNING stage
      """,
      [id, id],
    );
    return row.firstOrNull?['stage'] == 'ready';
  }

  static Future<Uint8List> _verify(File target, Map<String, dynamic> manifest) async {
    if (await FileSystemEntity.type(target.path, followLinks: false) != FileSystemEntityType.file ||
        await target.length() != manifest['size']) {
      throw StateError('Attachment is missing or has the wrong size');
    }
    final bytes = await target.readAsBytes();
    if (bytes.length != manifest['size'] || 'sha256:${sha256.convert(bytes)}' != manifest['digest']) {
      throw StateError('Attachment integrity check failed');
    }
    return bytes;
  }

  Future<Map<String, dynamic>> metadata(String sessionId, String id) async {
    final listed = await manifest(sessionId, id: id);
    if (listed.isEmpty) throw StateError('Attachment unavailable in this conversation');
    return listed.single;
  }

  /// History and export omit drafts. An exact handle can resolve its own staged draft.
  Future<List<Map<String, dynamic>>> manifest(String sessionId, {String? id, Set<String>? visibleMessages}) async {
    if (visibleMessages?.isEmpty == true) return [];
    final selected = visibleMessages == null ? '' : 'AND r.message_id IN (SELECT jsonb_array_elements_text(?::jsonb))';
    final rows = await _backend.query(
      """
      SELECT DISTINCT b.id,b.manifest,s.metadata FROM sessions s JOIN attachment_uses r
      ON (s.id,s.lifetime)=(r.session_id,r.lifetime) JOIN attachment_files b ON b.id=r.attachment_id
      WHERE s.id=? AND b.stage='ready' AND r.message_id NOT LIKE 'pending:%'
      AND ${id == null ? "r.message_id<>''" : 'b.id=?'} $selected
      ORDER BY b.id
    """,
      [sessionId, ?id, if (visibleMessages != null) jsonEncode(visibleMessages.toList())],
    );
    return [for (final row in rows) _authorized(row)];
  }

  /// Export may stat an admitted payload but must never read its bytes or follow a replaced path.
  Future<bool> availableForExport(String id, int size) async {
    try {
      await _checkVolume();
      final file = _file(id);
      return await FileSystemEntity.type(file.path, followLinks: false) == FileSystemEntityType.file &&
          await file.length() == size;
    } on FileSystemException {
      return false;
    } on StateError {
      return false;
    }
  }

  Map<String, dynamic> _authorized(Map<String, Object?> row) {
    final manifest = jsonDecode(row['manifest']! as String) as Map<String, dynamic>;
    if (manifest['id'] != row['id']) throw StateError('Attachment identity changed');
    final session = Session.fromJson(jsonDecode(row['metadata']! as String) as Map<String, dynamic>);
    if ((session.type == SessionType.channel || manifest.containsKey('scope')) &&
        !(channelAccess?.call(session, manifest['senderId'] as String? ?? '', manifest['scope'] as String? ?? '') ??
            false)) {
      throw StateError('Channel attachment access revoked');
    }
    return manifest;
  }

  /// Reopens one verified payload in its authorized conversation.
  Future<({Map<String, dynamic> metadata, Uint8List bytes})> open(String sessionId, String id) async {
    final entry = await metadata(sessionId, id);
    await _checkVolume();
    final bytes = await _verify(_file(id), entry);
    await metadata(sessionId, id);
    return (metadata: entry, bytes: bytes);
  }

  /// Promotes staged references in the original's transaction. No file I/O under SQL locks.
  Future<void> accept(DatabaseBackend tx, Message message, int lifetime, {bool replacing = false}) async {
    if (replacing) {
      final retained = message.metadata == null ? null : jsonDecode(message.metadata!);
      final ids = retained is Map && retained['attachments'] is List
          ? [for (final item in retained['attachments'] as List) (item as Map)['id'] as String]
          : const <String>[];
      await _release(
        tx,
        'session_id=? AND lifetime=? AND message_id=? ${ids.isEmpty ? '' : 'AND attachment_id NOT IN (${List.filled(ids.length, '?').join(',')})'}',
        [message.sessionId, lifetime, message.id, ...ids],
      );
    }
    final raw = message.metadata;
    if (raw == null || !raw.contains('"attachments"')) return;
    final metadata = jsonDecode(raw);
    if (metadata is! Map || metadata['attachments'] is! List) return;
    final admitted = <String>{};
    for (final item in metadata['attachments'] as List) {
      final id = (item as Map)['id'] as String;
      final rows = await tx.query(
        '''
      SELECT b.manifest FROM attachment_files b JOIN attachment_uses r ON r.attachment_id=b.id
      WHERE b.id=? AND b.stage='ready' AND r.session_id=? AND r.lifetime=? AND r.message_id NOT LIKE 'pending:%' LIMIT 1 FOR UPDATE OF b
      ''',
        [id, message.sessionId, lifetime],
      );
      if (rows.isEmpty) throw StateError('Attachment has no active grant');
      final manifest = jsonDecode(rows.single['manifest']! as String) as Map;
      for (final key in ['filename', 'digest', 'size', 'mediaType']) {
        if (item[key] != manifest[key]) throw StateError('Attachment manifest changed');
      }
      if (!admitted.add(id)) continue;
      await tx.execute(
        'INSERT INTO attachment_uses (session_id,lifetime,attachment_id,message_id) VALUES (?,?,?,?) ON CONFLICT DO NOTHING',
        [message.sessionId, lifetime, id, message.id],
      );
      await tx.execute(
        "DELETE FROM attachment_uses WHERE session_id=? AND lifetime=? AND attachment_id=? AND message_id=''",
        [message.sessionId, lifetime, id],
      );
    }
  }

  /// Only an unclaimed web draft may be discarded by its uploader.
  Future<bool> discard(String sessionId, String id, int lifetime) async {
    final changed = await _backend.transaction(
      (tx) => _release(
        tx,
        """
      session_id=? AND lifetime=? AND attachment_id=? AND message_id='' AND EXISTS
      (SELECT 1 FROM sessions WHERE id=? AND lifetime=?) AND attachment_id IN
      (SELECT id FROM attachment_files WHERE stage='ready' AND manifest::jsonb->>'owner'='draft')
    """,
        [sessionId, lifetime, id, sessionId, lifetime],
      ),
    );
    if (changed) await collect(id);
    return changed;
  }

  /// A branch shares the payload. Its new grant starts as a draft until the destination commits.
  Future<void> share(String source, String destination, Iterable<String> ids) =>
      _backend.transaction((tx) => shareWithin(tx, source, destination, ids));

  /// Admit the same verified grants inside the branch transaction.
  static Future<void> shareWithin(DatabaseBackend tx, String source, String destination, Iterable<String> ids) async {
    final target = (await tx.query('SELECT lifetime FROM sessions WHERE id=? FOR UPDATE', [destination])).single;
    if (target['lifetime'] != 0) throw StateError('Branch was cleared');
    for (final id in ids) {
      final valid = await tx.query(
        '''
        SELECT 1 FROM attachment_uses r JOIN sessions s ON (s.id,s.lifetime)=(r.session_id,r.lifetime)
        JOIN attachment_files f ON f.id=r.attachment_id
        WHERE r.session_id=? AND f.id=? AND f.stage='ready' AND r.message_id<>'' AND r.message_id NOT LIKE 'pending:%'
        LIMIT 1 FOR UPDATE OF f
      ''',
        [source, id],
      );
      if (valid.isEmpty) throw StateError('The source no longer owns this attachment');
      await tx.execute("INSERT INTO attachment_uses VALUES (?,0,?,'') ON CONFLICT DO NOTHING", [destination, id]);
    }
  }

  /// An operation can outlive the session's active history while its claim is uncertain.
  static Future<void> hold(DatabaseBackend tx, String sessionId, int lifetime, String id, String operation) async {
    final count = await tx.execute(
      '''
      INSERT INTO attachment_uses SELECT DISTINCT s.id,s.lifetime,r.attachment_id,?
      FROM sessions s JOIN attachment_uses r ON (s.id,s.lifetime)=(r.session_id,r.lifetime)
      JOIN attachment_files f ON f.id=r.attachment_id
      WHERE s.id=? AND s.lifetime=? AND f.id=? AND f.stage='ready' AND r.message_id NOT LIKE 'pending:%'
    ''',
      ['pending:$operation', sessionId, lifetime, id],
    );
    if (count == 0) throw StateError('Cannot reserve this attachment');
  }

  /// Releases the named operation without dispatching it.
  Future<void> release(String sessionId, int lifetime, String operation) =>
      _backend.transaction((tx) => releasePending(tx, sessionId, lifetime, operation));

  static Future<void> releasePending(DatabaseBackend tx, String sessionId, int lifetime, String operation) async {
    await _release(tx, 'session_id=? AND lifetime=? AND message_id=?', [sessionId, lifetime, 'pending:$operation']);
  }

  /// Lifetime retirement and original removal share the conversation lock.
  static Future<void> retire(DatabaseBackend tx, String sessionId, int lifetime) async {
    await _release(tx, "session_id=? AND lifetime=? AND message_id NOT LIKE 'pending:%'", [sessionId, lifetime]);
  }

  static Future<bool> _release(DatabaseBackend tx, String condition, List<Object?> values) async {
    final rows = await tx.query('DELETE FROM attachment_uses WHERE $condition RETURNING attachment_id', values);
    for (final id in (rows.map((r) => r['attachment_id']! as String).toSet().toList()..sort())) {
      // Another branch may be releasing its own membership in the same writer pool.
      await tx.query('SELECT id FROM attachment_files WHERE id=? FOR UPDATE', [id]);
      await tx.execute(
        """
        UPDATE attachment_files SET stage='retired',removal_id=? WHERE id=? AND stage='ready'
        AND NOT EXISTS (SELECT 1 FROM attachment_uses WHERE attachment_id=?)
      """,
        [const Uuid().v4(), id, id],
      );
    }
    return rows.isNotEmpty;
  }

  /// Claims deletion before unlink. An interrupted unlink keeps its original operation ID.
  Future<bool> collect(
    String id, {
    Future<void> Function(String operation)? beforeRemoval,
    Future<void> Function(String operation)? afterRemoval,
  }) => _backend.writer!.admit(() async {
    await _checkVolume();
    final pending = (await _backend.query(
      """
      UPDATE attachment_files SET stage='removing',removal_id=COALESCE(removal_id,?) WHERE id=? AND stage='retired'
      AND NOT EXISTS (SELECT 1 FROM attachment_uses WHERE attachment_id=?) RETURNING removal_id,manifest
    """,
      [const Uuid().v4(), id, id],
    )).firstOrNull;
    if (pending == null) return false;
    final operation = pending['removal_id']! as String;
    final target = _file(id);
    await _verify(target, jsonDecode(pending['manifest']! as String) as Map<String, dynamic>);
    await beforeRemoval?.call(operation);
    _backend.writer!.checkAdmission();
    await _checkVolume();
    await target.delete();
    await afterRemoval?.call(operation);
    return _confirmRemoved(id, operation);
  });

  Future<bool> _confirmRemoved(String id, String operation) async {
    await _checkVolume();
    if (await FileSystemEntity.type(_file(id).path, followLinks: false) != FileSystemEntityType.notFound) return false;
    return await _backend.execute(
          "UPDATE attachment_files SET stage='removed' WHERE id=? AND removal_id=? AND stage='removing'",
          [id, operation],
        ) ==
        1;
  }

  /// A negative observation cannot rule out a late write. Keep such IDs held (ADR-074).
  Future<void> reconcile({String? operationId}) async {
    for (final row in await _backend.query("SELECT id,removal_id FROM attachment_files WHERE stage='removing'")) {
      try {
        if (operationId != null && operationId != row['id']) continue;
        await _confirmRemoved(row['id']! as String, row['removal_id']! as String);
      } on FileSystemException {
        continue;
      } on StateError {
        continue;
      }
    }
    for (final row in await _backend.query("SELECT id,manifest FROM attachment_files WHERE stage='writing'")) {
      final id = row['id']! as String;
      if (operationId != null && operationId != id) continue;
      try {
        await _checkVolume();
        await _verify(_file(id), jsonDecode(row['manifest']! as String) as Map<String, dynamic>);
      } on FileSystemException {
        continue;
      } on StateError {
        continue;
      }
      await _publish(id);
    }
  }
}
