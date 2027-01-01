@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show initEmbeddedTemplates, resetTemplates;
import 'package:dartclaw_testing/dartclaw_testing.dart' show TestPostgresInstallation;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:dartclaw_runtime/src/conversation/turn_attachments.dart';
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_runtime/src/runtime/channel_wiring.dart';
import 'package:uuid/uuid.dart';

import 'team_conversations_fixture.dart';
import 'temporary_storage_probe.dart';

void main() {
  setUpAll(initEmbeddedTemplates);
  tearDownAll(resetTemplates);

  test('keeps temporary attachments out of durable stores', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await fixture.serve(initialize: true);
    final persistent = await app.newSoloSession();
    const control = 'positive-durable-marker-2765';
    final durable = jsonDecode(
      await (await app.upload(persistent, utf8.encode(control), filename: '$control.txt')).readAsString(),
    ) as Map<String, dynamic>;
    await app.webExchange(persistent, 'inventory $control', 'recorded', attachments: [durable]);
    await app.settled(persistent);
    final observer = await fixture.observe();
    final root = PostgresInstallation(fixture.root).attachments;
    final before = await root.list(recursive: true).map((f) => f.path).toSet();
    final sessions = app.runtime.sessionService;
    final temp = await sessions.createSession(retention: ConversationRetention.process);
    const secret = 'PRIVATE-VOLATILE-0027';
    final moved = await root.rename('${root.path}.offline');
    final upload = await app.upload(temp.id, utf8.encode(secret), filename: '$secret.txt');
    expect(upload.statusCode, 201);
    final draft = jsonDecode(await upload.readAsString()) as Map<String, dynamic>;
    expect(await root.exists(), isFalse);
    final response = await app.webExchange(temp.id, 'one live input', 'ephemeral', attachments: [draft]);
    await app.settled(temp.id);
    expect(response.text, contains(secret));
    expect((await app.runtime.messageService.getMessages(temp.id)).first.metadata, contains(draft['id']));
    final retired = await app.call('POST', '/api/sessions/${temp.id}/end-temporary');
    expect(retired.statusCode, 204);
    expect(await sessions.getSession(temp.id), isNull);
    await moved.rename(root.path);
    expect(await root.list(recursive: true).map((f) => f.path).toSet(), before);
    await app.close();
    final next = await fixture.serve();
    expect(await next.runtime.sessionService.getSession(temp.id), isNull);
    await expectLater(
      next.runtime.messageService.conversations!.attachments!.open(temp.id, draft['id'] as String),
      throwsStateError,
    );
    expect((await next.call('GET', '/api/sessions/${temp.id}/attachments/limits')).statusCode, 404);
    await expectTemporaryAbsent(fixture.root, observer, {
      secret,
      temp.id,
      draft['id']! as String,
      draft['digest']! as String,
      base64Encode(utf8.encode(secret)),
    }, durableControl: control);
    expect(await observer.query('SELECT id FROM attachment_files'), [
      {'id': durable['id']},
    ]);
    expect(await observer.query('SELECT * FROM attachment_uses WHERE session_id=?', [temp.id]), isEmpty);
  });

  test('preserves grouped sources and web draft attachment handling', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await fixture.serve(initialize: true);
    final sid = await app.newSoloSession();
    final store = app.runtime.messageService.conversations!.attachments!;
    final text = List<int>.filled(20001, 65)..last = 66;
    final picture = Uint8List(5 * 1024 * 1024)..[0] = 137;
    final over = Uint8List(picture.length + 1)..[0] = 138;
    final slack = await app.message('project kickoff');
    await app.reply('admitted');
    final source = await app.session(firstThread);
    final grant = app.channels.findingsProvenance(source, alexOne)!;
    final messages = [
      for (final (i, author) in [alexOne, alexTwo].indexed)
        ChannelMessage(
          id: '$slack-$i',
          channelType: ChannelType.slack,
          senderJid: author,
          groupJid: team,
          text: 'source $i',
          attachments: [
            ChannelAttachment(filename: 'equal.txt', mediaType: 'text/plain', bytes: utf8.encode('body $i')),
          ],
        ),
    ];
    final grouped = dispatchChannelTurn(
      sessions: app.runtime.sessionService,
      messages: app.runtime.messageService,
      turnManagerGetter: () => app.runtime.server!.turns,
      sessionKey: source.channelKey!,
      message: 'source 0\nsource 1',
      channelType: ChannelType.slack,
      senderJid: alexOne,
      groupJid: team,
      provenance: grant,
      admittingPolicy: app.channels.allowlistRows!.rowFor(grant.admittingRow!),
      originals: messages,
    );
    await app.claude.waitForNextRequest();
    final user = (await app.runtime.messageService.getMessages(source.id)).last;
    final groups = (jsonDecode(user.metadata!)['channelSources'] as List).cast<Map<String, dynamic>>();
    expect(groups.map((g) => g['senderId']), [alexOne, alexTwo]);
    for (final (i, g) in groups.indexed) {
      final ref = (g['attachments'] as List).single as Map<String, dynamic>;
      final original = await store.open(source.id, ref['id'] as String);
      expect((original.metadata['senderId'], original.metadata['sourceId']), (messages[i].senderJid, messages[i].id));
      expect(utf8.decode(original.bytes), 'body $i');
    }
    expect(user.metadata, isNot(contains('body 0')));
    expect(user.metadata!.length, lessThan(3500));
    final prompt = (await app.claude.replyNext('Both admitted')).text;
    expect(prompt, contains('body 0'));
    expect(prompt, contains('body 1'));
    expect(await grouped, 'Both admitted');

    final uploads = <Map<String, dynamic>>[];
    for (final (name, type, bytes) in [
      ('draft.tmp', 'text/plain', utf8.encode('draft only')),
      ('script.txt', 'text/plain', text),
      ('fits.png', 'image/png', picture),
      ('large.jpeg', 'image/jpeg', over),
      ('ceiling.bin', 'application/octet-stream', Uint8List(10 * 1024 * 1024)),
    ]) {
      final response = await app.upload(sid, bytes, filename: name, mediaType: type);
      expect(response.statusCode, 201);
      uploads.add(jsonDecode(await response.readAsString()) as Map<String, dynamic>);
    }
    expect((await app.upload(sid, Uint8List(10 * 1024 * 1024 + 1))).statusCode, 413);
    final limits = await app.call('GET', '/api/sessions/$sid/attachments/limits');
    expect(jsonDecode(await limits.readAsString()), {'max_attachment_bytes': 10 * 1024 * 1024});
    Future<int> discard(String identity) async =>
        (await app.call('DELETE', '/api/sessions/$sid/attachments/$identity')).statusCode;
    final draft = uploads.removeAt(0)['id']! as String;
    expect(await discard(draft), 200);
    await expectLater(store.open(sid, draft), throwsStateError);
    expect(await File(p.join(fixture.root.path, 'attachments', draft)).exists(), isFalse);
    final sent = await app.webExchange(sid, 'inspect', 'reviewed', attachments: uploads);
    await app.settled(sid);
    expect(sent.text, contains('A' * 20000));
    expect(sent.text, isNot(contains('A' * 20000 + 'B')));
    expect(sent.text, contains('[Attachment content truncated]'));
    expect(sent.text, contains('large.jpeg'));
    expect(sent.text, contains('ceiling.bin'));
    expect(sent.blocks.where((b) => b['type'] == 'image').single['source']['data'], base64Encode(picture));
    expect(await discard(uploads.first['id']! as String), 409);
    expect(
      await app.db.query("SELECT message_id FROM attachment_uses WHERE session_id=? AND message_id<>''", [sid]),
      hasLength(4),
    );
    final stored = await app.runtime.messageService.getMessages(sid);
    expect(stored.first.metadata!.length, lessThan(2500));
    expect(stored.first.metadata, isNot(contains('AAAAAA')));
    expect((await store.open(sid, uploads.first['id'] as String)).bytes, text);
  });

  test('retires the last attachment use before deletion', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await fixture.serve(initialize: true);
    final sid = await app.newSoloSession();
    final store = app.runtime.messageService.conversations!.attachments!;
    final bytes = utf8.encode('shared original');
    final ref = jsonDecode(await (await app.upload(sid, bytes)).readAsString()) as Map<String, dynamic>;
    final unrelated = jsonDecode(await (await app.upload(sid, bytes)).readAsString()) as Map<String, dynamic>;
    final id = ref['id'] as String;
    final path = File(p.join(fixture.root.path, 'attachments', id));
    await app.webExchange(sid, 'accepted', 'fine', attachments: [ref]);
    final settled = await app.settled(sid);
    final boundary = (await app.runtime.messageService.getMessages(sid)).last;
    final fork = await app.call(
      'POST',
      '/api/sessions/$sid/messages/${boundary.id}/branch',
      body: {'kind': 'fork', 'mutation_id': const Uuid().v4(), 'conversation_revision': settled.revision},
    );
    final body = await fork.readAsString();
    expect(fork.statusCode, 201, reason: body);
    final forkId = (jsonDecode(body) as Map)['destinationSessionId'] as String;
    expect((await store.open(forkId, id)).bytes, bytes);
    expect(await app.db.query('SELECT message_id FROM attachment_uses WHERE attachment_id=?', [id]), hasLength(2));
    final separate = await app.newSoloSession();
    final control = jsonDecode(await (await app.upload(separate, bytes)).readAsString()) as Map<String, dynamic>;
    await expectLater(store.open(forkId, unrelated['id'] as String), throwsStateError);
    expect((await app.submit(sid, 'running', [])).statusCode, 200);
    await app.claude.waitForNextRequest();
    expect((await app.submit(sid, 'pending file', [ref])).statusCode, 202);
    final protected = await app.runtime.sessionService.getConversationState(sid);
    final queued = protected.queue.single;
    expect(
      await app.db.query(
        "SELECT message_id FROM attachment_uses WHERE attachment_id=? AND message_id LIKE 'pending:%'",
        [id],
      ),
      [
        {'message_id': 'pending:${queued.submissionId}'},
      ],
    );
    final outcome = app.runtime.server!.turns.waitForOutcome(sid, protected.submissions[1].turnId!);
    final separateId = control['id'] as String;
    final staleId = unrelated['id'] as String;
    final sessions = app.runtime.sessionService;
    Future<void> retire(String selected) async {
      await sessions.clearCurrentLifetime(
        selected,
        await sessions.getConversationState(selected),
        DateTime.now().toUtc(),
      );
      await expectLater(store.open(selected, id), throwsStateError);
    }

    await retire(sid);
    await app.claude.replyNext('retired');
    await outcome;
    expect((await store.open(forkId, id)).bytes, bytes);
    await retire(forkId);
    expect(await path.exists(), isTrue);
    expect(await store.collect(id), isFalse);
    expect(await path.exists(), isTrue);
    await store.release(sid, protected.lifetime, queued.submissionId);
    expect(await path.exists(), isTrue);
    final parked = (await app.db.query('SELECT removal_id,stage FROM attachment_files WHERE id=?', [id])).single;
    expect(parked['stage'], 'retired');
    expect(parked['removal_id'], isNotEmpty);
    await expectLater(store.share(forkId, separate, [id]), throwsStateError);
    await expectLater(
      store.collect(
        staleId,
        beforeRemoval: (op) async {
          expect(op, isNot(parked['removal_id']));
          throw StateError('cut before unlink');
        },
      ),
      throwsA(isA<StateError>().having((e) => e.message, 'cut', contains('cut before unlink'))),
    );
    final delayed = File(p.join(fixture.root.path, 'attachments', staleId));
    expect(await delayed.exists(), isTrue);
    final waiting = (await app.db.query('SELECT removal_id FROM attachment_files WHERE id=?', [staleId])).single;
    await store.reconcile();
    expect((await app.db.query('SELECT removal_id,stage FROM attachment_files WHERE id=?', [staleId])).single, {
      ...waiting,
      'stage': 'removing',
    });
    expect(await store.collect(staleId), isFalse);
    expect(await delayed.exists(), isTrue);
    await delayed.delete();
    await expectLater(
      store.collect(
        id,
        afterRemoval: (op) async {
          expect(op, parked['removal_id']);
          expect(await path.exists(), isFalse);
          throw StateError('cut after unlink');
        },
      ),
      throwsA(isA<StateError>().having((e) => e.message, 'cut', contains('cut after unlink'))),
    );
    await app.close();
    final next = await fixture.serve();
    final replacement = next.runtime.messageService.conversations!.attachments!;
    await replacement.reconcile();
    expect(await next.db.query('SELECT removal_id,stage FROM attachment_files WHERE id=?', [id]), [
      {'removal_id': parked['removal_id'], 'stage': 'removed'},
    ]);
    expect(await replacement.collect(id, afterRemoval: (_) => fail('deletion replayed')), isFalse);
    expect(await next.db.query('SELECT removal_id,stage FROM attachment_files WHERE id=?', [staleId]), [
      {...waiting, 'stage': 'removed'},
    ]);
    expect((await replacement.open(separate, separateId)).bytes, bytes);
    expect(await path.exists(), isFalse);
  });

  test('refuses a missing store or unverifiable payload', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await fixture.serve(initialize: true);
    final sid = await app.newSoloSession();
    final store = app.runtime.messageService.conversations!.attachments!;
    final bytes = utf8.encode('private-dispatch-text');
    final draft = await app.upload(sid, bytes);
    expect(draft.statusCode, 201);
    final metadata = jsonDecode(await draft.readAsString()) as Map<String, dynamic>;
    final id = metadata['id']! as String;
    final root = PostgresInstallation(fixture.root).attachments;
    final file = File(p.join(root.path, id));
    final saved = '${root.path}.saved';
    final reader = await fixture.observe();
    for (final cut in ['missing', 'other', 'absent', 'damaged', 'revoked']) {
      final sid2 = await app.newSoloSession();
      final upload = await app.upload(sid2, bytes);
      final handle = jsonDecode(await upload.readAsString()) as Map<String, dynamic>;
      final queuedFile = File(p.join(root.path, handle['id'] as String));
      expect((await app.submit(sid2, 'busy', [])).statusCode, 200);
      await app.claude.waitForNextRequest();
      expect((await app.submit(sid2, 'scheduled $cut', [handle])).statusCode, 202);
      final submitted = await app.runtime.sessionService.getConversationState(sid2);
      final queued = submitted.queue.single;
      final old = app.claude.requests.length;
      switch (cut) {
        case 'missing':
          await root.rename(saved);
        case 'other':
          await root.rename(saved);
          await root.create();
          chmodOwnerOnlyDirSync(root.path);
          await secureWriteFile(PostgresInstallation(root).marker, const Uuid().v4());
          await File(p.join(root.path, 'sentinel')).writeAsString('keep');
        case 'absent':
          await queuedFile.rename('${queuedFile.path}.absent');
        case 'damaged':
          await queuedFile.writeAsBytes([...bytes]..[0] ^= 1);
        case 'revoked':
          expect((await store.open(sid2, handle['id'] as String)).bytes, bytes);
          await app.db.execute('DELETE FROM attachment_uses WHERE session_id=? AND attachment_id=?', [
            sid2,
            handle['id'],
          ]);
      }
      await expectLater(store.open(sid2, handle['id'] as String), throwsStateError);
      if (cut == 'missing' || cut == 'other') {
        final before = await reader.query('SELECT id FROM attachment_files');
        expect((await app.upload(sid, bytes)).statusCode, 409);
        expect(await reader.query('SELECT id FROM attachment_files'), before);
        await expectLater(store.open(sid, id), throwsStateError);
      }
      final first = submitted.submissions.first;
      final outcome = app.runtime.server!.turns.waitForOutcome(sid2, first.turnId!);
      await app.claude.replyNext('finished');
      final cutResult = await outcome;
      expect(cutResult.status, TurnStatus.completed);
      final held = await awaitTeamState(() async {
        final state = await app.runtime.sessionService.getConversationState(sid2);
        final item = state.findSubmission(queued.submissionId)!;
        return item.workState == ConversationWorkState.held ? item : null;
      }, 'attachment refused for $cut');
      expect(held.commitState, SubmissionCommitState.integrityFailed, reason: '$cut ${held.detail}');
      expect(
        held.detail,
        contains(switch (cut) {
          'missing' || 'other' => 'directory',
          'revoked' => 'conversation',
          'absent' => 'missing',
          _ => 'integrity',
        }),
      );
      expect(app.claude.requests, hasLength(old));
      if (cut == 'other') {
        expect(await File(p.join(root.path, 'sentinel')).readAsString(), 'keep');
        expect(await root.list().length, 2);
        await root.delete(recursive: true);
      }
      if (cut == 'missing' || cut == 'other') await Directory(saved).rename(root.path);
      expect((await store.open(sid, id)).bytes, bytes);
      final ordinary = await app.newSoloSession();
      await app.webExchange(ordinary, 'still usable $cut', 'ok $cut');
      await app.settled(ordinary);
      expect(app.claude.requests, hasLength(old + 1));
    }
    expect(await file.exists(), isTrue);
  });

  test('reconciles an interrupted upload', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await fixture.serve(initialize: true);
    final sid = await app.newSoloSession();
    final store = app.runtime.messageService.conversations!.attachments!;
    final observer = await fixture.observe();
    final payload = utf8.encode('staged only');
    final draft = stagedAttachmentMetadata(
      id: const Uuid().v4(),
      filename: 'interrupted.log',
      mediaType: 'text/plain',
      bytes: payload,
      owner: 'draft',
    );
    final key = draft['id'] as String;
    Future<String> stage() => observer
        .query('SELECT stage FROM attachment_files WHERE id=?', [key])
        .then((r) => r.single['stage']! as String);
    await expectLater(
      store.stage(
        sid,
        draft,
        payload,
        beforeWrite: (id) async {
          expect(
            await observer.query(
              'SELECT session_id, lifetime, manifest FROM attachment_uses JOIN attachment_files ON id=attachment_id WHERE id=?',
              [id],
            ),
            [
              {'session_id': sid, 'lifetime': 0, 'manifest': jsonEncode(draft)},
            ],
          );
          expect(await File(p.join(fixture.root.path, 'attachments', id)).exists(), isFalse);
        },
        afterWrite: (id) async {
          expect(await stage(), 'writing');
          expect(await observer.query("SELECT * FROM attachment_uses WHERE message_id<>''"), isEmpty);
          await expectLater(store.open(sid, id), throwsStateError);
          throw StateError('lost upload response');
        },
      ),
      throwsA(isA<StateError>().having((e) => e.message, 'cut', contains('lost upload'))),
    );
    expect(await stage(), 'writing');
    expect(app.claude.requests, isEmpty);
    final lateBytes = Completer<void>();
    final paused = Completer<void>();
    final lateDraft = {...draft, 'id': const Uuid().v4()};
    final delayedId = lateDraft['id'] as String;
    final stale = store.stage(
      sid,
      lateDraft,
      payload,
      afterWrite: (id) async {
        paused.complete();
        await lateBytes.future;
      },
    );
    await paused.future;
    final delayedFile = File(p.join(fixture.root.path, 'attachments', delayedId));
    final late = await delayedFile.rename('${delayedFile.path}.inflight');
    await app.close();
    final next = await fixture.serve();
    expect(await stage(), 'ready');
    final fresh = next.runtime.messageService.conversations!.attachments!;
    expect((await fresh.open(sid, key)).bytes, payload);
    expect(await observer.query('SELECT stage FROM attachment_files WHERE id=?', [delayedId]), [
      {'stage': 'writing'},
    ]);
    await expectLater(fresh.open(sid, delayedId), throwsStateError);
    await expectLater(
      fresh.stage(sid, {...draft, 'id': const Uuid().v4()}, payload, expectedLifetime: 1),
      throwsStateError,
    );
    expect(await observer.query('SELECT id FROM attachment_files'), hasLength(2));
    await expectLater(fresh.stage(sid, lateDraft, payload), throwsA(isA<StorageException>()));
    expect(await delayedFile.exists(), isFalse);
    await late.rename(delayedFile.path);
    lateBytes.complete();
    await expectLater(stale, throwsStateError);
    expect(await observer.query('SELECT stage FROM attachment_files WHERE id=?', [delayedId]), [
      {'stage': 'writing'},
    ]);
    await fresh.reconcile();
    await fresh.reconcile();
    expect(
      await observer.query("SELECT id FROM attachment_files WHERE stage='ready'"),
      unorderedEquals([
        {'id': key},
        {'id': delayedId},
      ]),
    );
    expect(await observer.query('SELECT * FROM conversation_attempts'), isEmpty);
    expect(await observer.query("SELECT * FROM attachment_uses WHERE message_id<>''"), isEmpty);
    expect(next.claude.requests, isEmpty);
    await next.db.execute("ALTER TABLE conversation_chunks ADD CONSTRAINT reject_upload CHECK (text <> 'rollback')");
    await expectLater(
      next.runtime.messageService.insertMessage(
        sessionId: sid,
        role: 'user',
        content: 'rollback',
        metadata: jsonEncode({
          'attachments': [draft],
        }),
      ),
      throwsA(isA<StorageException>()),
    );
    expect(await observer.query('SELECT * FROM messages'), isEmpty);
    expect(await observer.query("SELECT * FROM attachment_uses WHERE message_id<>''"), isEmpty);
  });

  test('restores five files from one native message', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await fixture.serve(initialize: true);
    final observer = await fixture.observe();
    const length = 20 * 1024 * 1024;
    Uint8List payload(int i) => Uint8List(length)
      ..[0] = i
      ..[length - 1] = 211;
    app.slackDownload = (name) {
      final index = int.parse(name);
      expect(index, inInclusiveRange(1, 5));
      return payload(index);
    };
    await app.message('Inspect these files.', files: [for (var i = 1; i <= 6; i++) _slackFile(i, length)]);
    await app.claude.waitForNextRequest();
    final source = await app.session(firstThread);
    final receipt = await observer.query(
      '''
      SELECT m.id, m.metadata, a.turn_id, a.submission_id, r.attachment_id, b.manifest
      FROM messages m JOIN conversation_attempts a ON (m.session_id,m.lifetime,m.id)=(a.session_id,a.lifetime,a.request_id)
      JOIN attachment_uses r ON (m.session_id,m.lifetime,m.id)=(r.session_id,r.lifetime,r.message_id)
      JOIN attachment_files b ON r.attachment_id=b.id WHERE m.session_id=? ORDER BY b.manifest
    ''',
      [source.id],
    );
    expect(receipt, hasLength(5));
    expect(receipt.map((r) => r['turn_id']).toSet(), hasLength(1));
    final request = (await app.runtime.messageService.getMessages(source.id)).single;
    final metadata = jsonDecode(request.metadata!) as Map;
    final listed = (metadata['attachments'] as List).cast<Map<String, dynamic>>();
    expect(listed.map((a) => a['id']), unorderedEquals(receipt.map((r) => r['attachment_id'])));
    expect(metadata['senderId'], alexOne);
    expect(jsonEncode(app.claude.requests.single.frame), contains('report-5.bin'));
    for (final (i, item) in listed.indexed) {
      final manifest =
          jsonDecode(receipt.singleWhere((r) => r['attachment_id'] == item['id'])['manifest']! as String) as Map;
      expect(manifest['senderId'], alexOne);
      expect(manifest['id'], item['id']);
      expect(manifest['owner'], 'accepted');
      expect(
        (manifest['filename'], manifest['mediaType'], manifest['size'], manifest['digest']),
        ('report-${i + 1}.bin', 'application/octet-stream', length, 'sha256:${sha256.convert(payload(i + 1))}'),
      );
    }
    await app.reply('Stored together.');
    await app.message('Another conversation', thread: secondThread, files: [_slackFile(6, length + 1)]);
    await app.reply('Unrelated.');
    expect(await observer.query('SELECT id FROM attachment_files'), hasLength(5));
    final sessions = Directory(p.join(fixture.root.path, 'sessions'));
    expect(await sessions.exists(), isFalse);
    await app.close();
    await observer.close();

    final replacement = await fixture.database('restored', source: fixture.dsn);
    final destination = await fixture.root.createTemp('replacement-');
    await secureWriteFile(
      PostgresInstallation(destination).marker,
      await PostgresInstallation(fixture.root).marker.readAsString(),
    );
    final volume = Directory(p.join(destination.path, 'attachments'))..createSync();
    chmodOwnerOnlyDirSync(volume.path);
    await for (final file in Directory(p.join(fixture.root.path, 'attachments')).list()) {
      await (file as File).copy(p.join(volume.path, p.basename(file.path)));
    }
    expect(Directory(p.join(destination.path, 'sessions')).existsSync(), isFalse);
    final restored = await fixture.serve(dsn: replacement, dataDir: destination);
    final session = await restored.session(firstThread);
    expect(session.id, source.id);
    final sibling = await restored.session(secondThread);
    expect((await restored.runtime.messageService.getMessages(session.id)).first.metadata, request.metadata);
    final store = restored.runtime.messageService.conversations!.attachments!;
    final absent = File(p.join(volume.path, listed.first['id'] as String));
    final parked = await absent.rename('${absent.path}.withheld');
    final history = await restored.call('GET', '/api/sessions/${session.id}/messages');
    expect(history.statusCode, 200);
    final visible = await history.readAsString();
    final export = await restored.call(
      'POST',
      '/api/sessions/${session.id}/export',
      body: {'confirmed': true, 'durableCopyAccepted': true},
    );
    expect(export.statusCode, 200);
    final summary = await export.readAsString();
    for (final item in listed) {
      expect(visible, contains(item['filename']));
      expect(summary.replaceAll('\\', ''), contains(item['filename']));
      expect(summary, contains(item['digest']));
    }
    expect(summary.length, lessThan(16 * 1024));
    await parked.rename(absent.path);
    for (final (i, item) in listed.indexed) {
      final id = item['id'] as String;
      final file = await store.open(session.id, id);
      expect(file.bytes.length, length);
      expect('sha256:${sha256.convert(file.bytes)}', item['digest']);
      expect(file.metadata, containsPair('filename', 'report-${i + 1}.bin'));
      await expectLater(store.open(sibling.id, id), throwsStateError);
    }
    restored.channels.channelManager!.revokeGroup(ChannelType.slack, team);
    await expectLater(store.open(session.id, listed.first['id'] as String), throwsStateError);
  }, timeout: const Timeout(Duration(minutes: 3)));
}

Map<String, Object> _slackFile(int i, int length) => {
  'name': 'report-$i.bin',
  'mimetype': 'application/octet-stream',
  'size': length,
  'url_private_download': 'https://slack.com/synthetic-files/$i',
};

extension on TestPostgresInstallation {
  Future<TeamServe> serve({String? dsn, Directory? dataDir, bool initialize = false}) async {
    final backend = await const InstallationOpener().call(
      DartclawConfig(
        server: ServerConfig(dataDir: (dataDir ?? root).path),
        database: DatabaseConfig(url: dsn ?? this.dsn, urlEnvVars: const ['DARTCLAW_DATABASE_URL']),
      ),
      initialize: initialize,
    );
    final app = TeamServe(dataDir ?? root);
    addTearDown(app.close);
    await app.restart(dreaming: false, backend: backend);
    return app;
  }
}
