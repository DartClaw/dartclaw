@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/src/conversation/turn_completion.dart';
import 'package:dartclaw_runtime/src/conversation/turn_attachments.dart';
import 'package:dartclaw_core/src/memory/memory_corpus_service.dart' show MemoryCorpusTransition;
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show WorkflowEffects, WorkflowRun, DatabaseWorkflowRunRepository;
import 'package:test/test.dart';

import 'installation_live_support.dart' show databaseSnapshot, snapshot;
import 'installed_server_fixture.dart';
import '../../../../packages/dartclaw_runtime/test/integration/memory_review_fixture.dart';

const _secret = 'ProtectedContentQ243';

void main() {
  setUpAll(InstalledServer.compile);
  late TestPostgresInstallation fixture;
  late InstalledServer app;
  setUp(() async {
    fixture = await TestPostgresInstallation.create(addTearDown);
    app = await InstalledServer.create(fixture);
  });

  String output(ProcessResult result, {int code = 0}) {
    final report = '${result.stdout}${result.stderr}';
    expect(result.exitCode, code, reason: report);
    for (final secret in [_secret, app.token, Uri.parse(fixture.dsn).userInfo.split(':').last]) {
      expect(report, isNot(contains(secret)));
      expect(app.logs.join('\n'), isNot(contains(secret)));
    }
    return code == 0 ? result.stdout as String : report;
  }

  Future<Map<String, dynamic>> inspect(String ref, {bool offline = true}) async {
    final report = output(await app.command(['status', if (offline) '--offline', '--operation', ref]));
    return jsonDecode(report.trim().split('\n').last) as Map<String, dynamic>;
  }

  Future<String> resolve(
    Map<String, dynamic> expected,
    String action, {
    String? receipt,
    bool excluded = false,
    Map<String, dynamic>? result,
    int code = 0,
    String? dsn,
  }) async {
    final proof = File('${fixture.root.path}/protected.json');
    await secureWriteFile(
      proof,
      jsonEncode({
        'expected': expected,
        'action': action,
        'receipt': ?receipt,
        'result': ?result,
        if (excluded) 'excludedLateCompletion': true,
      }),
    );
    return output(await app.command(['resolve', '--input', proof.path], dsn: dsn), code: code);
  }

  Future<String> queued(PostgresBackend backend, String job) async => (await ScheduleFires(
    backend,
  ).enqueue(jobId: job, definition: 'digest-$job', destination: 'destination-$job', sessionKey: _secret, once: false))!;

  test('records owner dispositions once under the offline writer', () async {
    final owner = await fixture.open();
    final pending = await queued(owner, 'restored');
    final unsent = await queued(owner, 'proven');
    final recorded = await queued(owner, 'previous');
    final effects = ScheduleFires(owner);
    await effects.claim(recorded, 'execution');
    await effects.interrupt(recorded);
    await owner.close();
    final read = ScheduleFires(await fixture.observe());
    final receipt = await inspect('schedule:$recorded');
    await app.start();
    expect(await resolve(receipt, 'confirm', receipt: _secret, code: 1), contains('serving instance owns'));
    expect((await read.inspect(recorded))!.state, 'uncertain');
    await app.close();
    final outstanding = output(await app.command(['status', '--offline']));
    for (final id in [pending, unsent, recorded]) {
      expect(outstanding, contains('schedule:$id'));
    }
    for (final id in [pending, unsent]) {
      final expected = await inspect('schedule:$id');
      expect(expected['state'], 'queued');
      expect(await resolve(expected, 'hold'), contains('uncertain'));
    }
    await app.start();
    final selected = await inspect('schedule:$pending', offline: false);
    expect(selected['conflict'], isTrue);
    expect(
      await ScheduleFires(await fixture.observe()).enqueue(
        jobId: 'restored',
        definition: 'digest-restored',
        destination: 'destination-restored',
        sessionKey: _secret,
        once: false,
      ),
      isNull,
    );
    await app.close();
    for (var i = 0; i < 2; i++) {
      expect(await resolve(selected, 'confirm', receipt: _secret), contains('confirmed'));
    }
    expect((await read.inspect(pending))!.revision, (selected['revision'] as int) + 1);
    expect((await read.inspect(pending))!.receipt, _secret);
    final negative = await inspect('schedule:$unsent');
    expect(await resolve(negative, 'no-effect', excluded: true), contains('resumable'));
    await app.start();
    expect((await inspect('schedule:$pending', offline: false))['state'], 'confirmed');
    expect((await inspect('schedule:$unsent', offline: false))['state'], 'resumable');
    await app.close();
    final resumable = await inspect('schedule:$unsent');
    expect(await resolve(resumable, 'resume'), contains('queued'));
    await resolve(resumable, 'resume', code: 1);
    final next = await fixture.open();
    final process = ScheduleFires(next);
    expect(await queued(next, 'proven'), unsent);
    await process.claim(unsent, 'execution');
    var sends = 0;
    Future<String> receiver(String input) async {
      sends++;
      return 'receiver-$input';
    }

    await process.executed(unsent, await receiver(unsent));
    expect((await read.inspect(unsent))!.receipt, 'receiver-$unsent');
    await expectLater(process.claim(unsent, 'execution'), throwsStateError);
    expect(sends, 1);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('inspects and resolves each installed owner without replay', () async {
    final owner = await fixture.open();
    final history = PostgresConversations(owner, language: 'simple');
    final reviews = await ReviewFixture.open(conversations: history, dataDir: fixture.root);
    final proposal = await reviews.prepare();
    reviews.crashAt = MemoryCorpusTransition.commitMarkerReplaced;
    expect((await reviews.decide(proposal)).json['status'], 'outcomeUnknown');
    final pendingReview = (await history.unresolvedReviews()).single['id'];
    await reviews.close();
    final session = (await SessionService(baseDir: app.sessions.path, conversations: history).createSession()).id;
    final request = await TurnCompletion.admit(
      MessageService(baseDir: app.sessions.path, conversations: history),
      sessionId: session,
      turnId: 'synthetic-turn',
      content: _secret,
    );
    final marker = TurnStateStore.postgres(owner);
    await marker.set(session, 'synthetic-turn', DateTime.utc(2026, 1, 1));
    expect((await inspect('provider:synthetic-turn'))['state'], 'no_match');
    expect((await marker.getAll())[session]!.turnId, 'synthetic-turn');
    await history.claimProvider(session, 'synthetic-turn', request.id, _secret);
    await history.reconcileProviders();
    final bytes = utf8.encode(_secret);
    const fileId = '220bb183-fe8e-4482-b401-0637fd98afa1';
    final draft = stagedAttachmentMetadata(
      id: fileId,
      filename: _secret,
      mediaType: 'text/plain',
      bytes: bytes,
      owner: 'draft',
    );
    await expectLater(
      PostgresAttachments(owner).stage(session, draft, bytes, afterWrite: (_) async => throw StateError('lost')),
      throwsStateError,
    );
    final corpus = MemoryCorpusService(workspaceDir: '${fixture.root.path}/workspace');
    addTearDown(corpus.close);
    final imports = KnowledgeImports(owner, corpus, WikiPageStore(workspaceDir: corpus.workspaceDir));
    await imports.accept('attachment-independent', 'opaque', 'test', {
      'findings': [_secret],
      'source': _secret,
      'job': 'daily',
      'event': 'event',
    });
    await expectLater(
      imports.resume('attachment-independent', 'opaque', (_, _, _, _, _, _) async => throw StateError('lost')),
      throwsStateError,
    );
    final now = DateTime.now().toUtc();
    await DatabaseWorkflowRunRepository(owner).insert(
      WorkflowRun(
        id: 'run-proof',
        definitionName: 'witness',
        status: WorkflowRunStatus.completed,
        startedAt: now,
        updatedAt: now,
        completedAt: now,
      ),
    );
    int calls = 0;
    late String operation;
    await expectLater(
      WorkflowEffects(owner).dispatch('run-proof', 'bash:proof:{}', [_secret], (id) async {
        operation = id;
        calls++;
        throw StateError('lost reply');
      }),
      throwsStateError,
    );
    final task = Task(
      id: 'task-proof',
      title: _secret,
      description: _secret,
      createdAt: now,
      status: TaskStatus.running,
    );
    await DatabaseTaskRepository(owner).insert(task);
    final tasks = TaskEffects(owner);
    final taskEffect = await tasks.claim(task, 'worker', _secret);
    final claimed = await inspect('task:${taskEffect.id}');
    expect(claimed['state'], 'claimed');
    expect(claimed['conflict'], true);
    await tasks.reconcile();
    final channels = ChannelClaims(owner);
    await ChannelClaims.send(channels, ['alert', _secret], [_secret], () => true, () async {
      calls++;
      return false;
    });
    final channel = (await channels.unresolved()).single;
    await owner.close();
    final evidence = await fixture.observe();
    for (final ref in [
      'attachment:$fileId',
      'review:$pendingReview',
      'import:attachment-independent',
      'workflow:$operation',
      'task:${taskEffect.id}',
      'channel:${channel.id}',
      'provider:synthetic-turn',
    ]) {
      final view = await inspect(ref);
      expect(view['owner'], ref.split(':').first, reason: ref);
      expect(view['conflict'], true, reason: ref);
      switch (view['owner']) {
        case 'import':
          await resolve(view, 'verify', code: 1);
          final answer = await resolve(view, 'no-effect', excluded: true);
          expect(await resolve(view, 'no-effect', excluded: true), answer);
          await resolve(view, 'verify', code: 1);
          await resolve({...view, 'revision': 0}, 'no-effect', excluded: true, code: 1);
          await resolve({...view, 'state': 'writing'}, 'no-effect', excluded: true, code: 1);
          expect((await inspect(ref))['revision'], (view['revision'] as int) + 1);
        case 'review' || 'attachment':
          final disposition = await resolve(view, 'verify');
          expect(await resolve(view, 'verify'), disposition);
          await resolve(await inspect(ref), 'verify', code: 1);
          await resolve({...view, 'revision': -1}, 'verify', code: 1);
          await resolve({...view, 'target': 'unrelated'}, 'verify', code: 1);
          await resolve(view, 'no-effect', excluded: true, code: 1);
        case 'workflow':
          await resolve(view, 'confirm', receipt: _secret, result: {'exitCode': 0}, code: 1);
          expect(await inspect(ref), view);
          await resolve(
            view,
            'confirm',
            receipt: _secret,
            result: {
              'success': true,
              'outputs': {
                'proof.status': 'success',
                'proof.exitCode': 0,
                'proof.tokenCount': 0,
                'proof.workdir': '/repo',
              },
            },
          );
        case 'task':
          await resolve(view, 'confirm', receipt: 'interrupted');
          final settled = await TaskEffects(evidence).inspect(taskEffect.id);
          await resolve(view, 'confirm', receipt: 'interrupted');
          await resolve(view, 'confirm', receipt: 'accepted', code: 1);
          expect(await TaskEffects(evidence).inspect(taskEffect.id), settled);
        default:
          await resolve(view, 'confirm', receipt: _secret);
      }
      expect((await inspect(ref))['conflict'], isNot(true), reason: ref);
    }
    expect((await WorkflowEffects(evidence).inspect(operation))!.receipt, _secret);
    expect((await TaskEffects(evidence).inspect(taskEffect.id))!.receipt, 'interrupted');
    expect((await ChannelClaims(evidence).inspect(channel.id))!.receipt, _secret);
    expect(
      (await PostgresConversations(evidence, language: 'simple').inspectProvider('synthetic-turn'))!.receipt,
      _secret,
    );
    expect(calls, 2);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('repeats verified unlink against the same attachment removal', () async {
    final db = await fixture.open();
    final history = PostgresConversations(db, language: 'simple');
    final session = await SessionService(baseDir: app.sessions.path, conversations: history).createSession();
    final bytes = utf8.encode(_secret);
    const id = 'a904f8f2-4d3d-4c09-9de9-aa78f758b4ee';
    final files = PostgresAttachments(db);
    await files.stage(
      session.id,
      stagedAttachmentMetadata(id: id, filename: _secret, mediaType: 'text/plain', bytes: bytes, owner: 'draft'),
      bytes,
    );
    await db.transaction((tx) => PostgresAttachments.retire(tx, session.id, 0));
    await expectLater(files.collect(id, afterRemoval: (_) async => throw StateError('lost reply')), throwsStateError);
    await db.close();
    final original = await inspect('attachment:$id');
    expect(original['state'], 'removing');
    final answer = await resolve(original, 'verify');
    expect(answer, contains('removed'));
    expect(await resolve(original, 'verify'), answer);
    await resolve({...original, 'state': 'writing'}, 'verify', code: 1);
    await resolve({...original, 'target': 'different removal'}, 'verify', code: 1);
    expect((await inspect('attachment:$id'))['target'], original['target']);
  });

  test('repeats the retirement of an interrupted upload whose draft was cleared', () async {
    final db = await fixture.open();
    final sessions = SessionService(
      baseDir: app.sessions.path,
      conversations: PostgresConversations(db, language: 'simple'),
    );
    final bytes = utf8.encode(_secret);
    const cleared = '5e0c4a53-2a0c-4a56-8c1f-0f4f8c0a2f11';
    const published = '0b7f4c1e-3f0e-4e55-9d7d-6c2c5d1f7a22';
    late String remaining;
    for (final id in [cleared, published]) {
      remaining = (await sessions.createSession()).id;
      await expectLater(
        PostgresAttachments(db).stage(
          remaining,
          stagedAttachmentMetadata(id: id, filename: _secret, mediaType: 'text/plain', bytes: bytes, owner: 'draft'),
          bytes,
          afterWrite: (_) async => throw StateError('lost'),
        ),
        throwsStateError,
      );
      if (id == cleared) await sessions.deleteSession(remaining);
    }
    await db.close();
    final original = await inspect('attachment:$cleared');
    expect(original['state'], 'writing');
    for (var i = 0; i < 3; i++) {
      expect(await resolve(original, 'verify'), contains('retired'));
    }
    for (final changed in [
      {'target': 'unrelated'},
      {'revision': 1},
      {'phase': 'unrelated'},
      {'state': 'removing'},
    ]) {
      await resolve({...original, ...changed}, 'verify', code: 1);
    }
    expect((await inspect('attachment:$cleared'))['state'], 'retired');

    final other = await inspect('attachment:$published');
    expect(await resolve(other, 'verify'), contains('ready'));
    final later = await fixture.open();
    await SessionService(
      baseDir: app.sessions.path,
      conversations: PostgresConversations(later, language: 'simple'),
    ).deleteSession(remaining);
    expect(await PostgresAttachments(later).collect(cleared), isTrue);
    await later.close();
    expect((await inspect('attachment:$published'))['state'], 'retired');
    await resolve(other, 'verify', code: 1);
    expect((await inspect('attachment:$cleared'))['state'], 'removed');
  });

  for (final (crash, outcome) in [
    (MemoryCorpusTransition.beforeCommitMarker, 'rolled_back'),
    (MemoryCorpusTransition.commitMarkerReplaced, 'committed'),
  ]) {
    test('reports a $outcome review after its conversation was deleted', () async {
      final db = await fixture.open();
      final history = PostgresConversations(db, language: 'simple');
      final reviews = await ReviewFixture.open(conversations: history, dataDir: fixture.root);
      final proposal = await reviews.prepare();
      reviews.crashAt = crash;
      expect((await reviews.decide(proposal)).json['status'], 'outcomeUnknown');
      final id = (await history.unresolvedReviews()).single['id'];
      await reviews.sessions.deleteSession(reviews.sessionId);
      await reviews.close();
      await db.close();
      final pending = await inspect('review:$id');
      expect(pending['state'], 'pending');
      expect(await resolve(pending, 'verify'), contains('Disposition: $outcome'));
      expect((await inspect('review:$id'))['state'], 'no_match');
      await resolve(pending, 'verify', code: 1);
    });
  }

  test('refuses the settled revision of an import held at a later finding', () async {
    final db = await fixture.open();
    final corpus = MemoryCorpusService(workspaceDir: '${fixture.root.path}/workspace');
    addTearDown(corpus.close);
    await seedCanonicalMemory(corpus.workspaceDir);
    final files = MemoryFileService(corpusService: corpus);
    final imports = KnowledgeImports(db, corpus, WikiPageStore(workspaceDir: corpus.workspaceDir));
    await imports.accept('two-findings', 'digest', 'page', {
      'findings': ['Venue is booked.', _secret],
      'source': _secret,
      'job': 'daily',
      'event': 'event',
    });
    var calls = 0;
    await expectLater(
      imports.resume('two-findings', 'digest', (text, source, event, job, witness, check) async {
        if (++calls == 2) throw StateError('lost');
        final index = InMemoryFullTextIndex();
        await createMemoryHandlers(
          memoryIndex: index,
          memoryFile: files,
          searchBackend: LexicalSearchBackend(index: index),
        ).observe({
          'text': text,
          'role': 'observation',
        }, MemoryCaptureContext(sourceLocator: source, importWitness: witness, beforeImport: check));
      }),
      throwsStateError,
    );
    expect(calls, 2);
    await corpus.close();
    await db.close();
    final held = await inspect('import:two-findings');
    expect(held['state'], 'observing');
    await resolve({...held, 'revision': (held['revision'] as int) - 1}, 'verify', code: 1);
    expect(await inspect('import:two-findings'), held);
  });

  test('repeats a positive import receipt without trusting a later page', () async {
    final db = await fixture.open();
    final corpus = MemoryCorpusService(workspaceDir: '${fixture.root.path}/workspace');
    final pages = WikiPageStore(workspaceDir: corpus.workspaceDir);
    await pages.pageFile('receipt').parent.create(recursive: true);
    final imports = KnowledgeImports(db, corpus, pages);
    addTearDown(corpus.close);
    const id = 'receipt-after-page';
    const digest = 'fixture-revision';
    await imports.accept(id, digest, 'page', {
      'source': _secret,
      'domains': <String>[],
      'facts': [],
      'findings': [],
      'slug': 'receipt',
      'outcome': WikiPageOutcome.created.name,
      'markdown': 'published',
      'reviewed': null,
    });
    final monitor = await fixture.observe();
    await monitor.execute("ALTER TABLE knowledge_imports ADD CONSTRAINT lost_receipt CHECK (phase!='archive')");
    await expectLater(
      imports.resume(id, digest, (_, _, _, _, _, _) async => fail('unexpected dispatch')),
      throwsA(isA<StorageException>()),
    );
    await monitor.execute('ALTER TABLE knowledge_imports DROP CONSTRAINT lost_receipt');
    await db.close();
    final pending = await inspect('import:$id');
    expect(pending['state'], 'writing');
    final page = pages.pageFile('receipt');
    expect(await page.readAsString(), 'published');
    await resolve(pending, 'no-effect', excluded: true, code: 1);
    final answer = await resolve(pending, 'verify');
    expect(answer, contains('archive'));
    await page.writeAsString('later edit');
    expect(await resolve(pending, 'verify'), answer);
    await resolve(pending, 'no-effect', excluded: true, code: 1);
    expect(await page.readAsString(), 'later edit');
    expect((await inspect('import:$id'))['revision'], (pending['revision'] as int) + 1);
  });

  test('rejects stale conflicting and inconclusive evidence', () async {
    final writer = await fixture.open();
    final channels = ChannelClaims(writer);
    final outstanding = Completer<String>();
    final waiting = Completer<void>();
    final independent = <String>[];
    Future<String?> send(PostgresBackend db, String op) =>
        ChannelClaims.send(ChannelClaims(db), ['alert', op], ['destination'], () => true, () async {
          independent.add(op);
          if (op == 'first') {
            waiting.complete();
            return outstanding.future;
          }
          ChannelClaims.received('unrelated-receiver');
          return 'sent';
        });
    final previous = send(writer, 'first');
    await waiting.future;
    final original = (await channels.unresolved()).single;
    await writer.close();
    final read = ChannelClaims(await fixture.observe());
    final fresh = await fixture.open();
    await ChannelClaims(fresh).reconcile();
    final expected = (await read.inspect(original.id))!;
    await fresh.close();
    final view = await inspect('channel:${original.id}');
    for (final evidence in [
      view,
      {...view, 'revision': -1},
      {...view, 'target': 'unrelated'},
    ]) {
      final inconclusive = identical(evidence, view);
      await resolve(evidence, inconclusive ? 'no-effect' : 'confirm', receipt: inconclusive ? null : _secret, code: 1);
      expect(await read.inspect(original.id), expected);
      expect(independent, ['first']);
    }
    await app.start();
    expect((await inspect('channel:${original.id}', offline: false))['conflict'], true);
    await app.close();
    final resumed = await fixture.open();
    expect(await send(resumed, 'first'), isNull);
    expect(await send(resumed, 'second'), 'sent');
    await resumed.close();
    outstanding.complete(_secret);
    expect(await previous, isNull);
    expect(await read.inspect(original.id), expected);
    await resolve(view, 'confirm', receipt: await outstanding.future);
    await resolve(view, 'confirm', receipt: 'conflict', code: 1);
    expect((await read.inspect(original.id))!.receipt, _secret);
    expect(independent, ['first', 'second']);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('runs recovery commands through credential rotation and connection loss', () async {
    await app.start();
    await app.close();
    final owner = await fixture.open();
    final id = await queued(owner, 'rotated');
    await ScheduleFires(owner).claim(id, 'execution');
    await ScheduleFires(owner).interrupt(id);
    await owner.close();
    final before = await inspect('schedule:$id');
    final incompatible = await fixture.database('damaged', source: fixture.dsn);
    final empty = await fixture.database('empty');
    final other = await TestPostgresInstallation.create(addTearDown);
    await (await other.open(initialize: true)).close();
    await (await fixture.observe(dsn: incompatible))
        .execute('ALTER TABLE attachment_uses DROP COLUMN message_id CASCADE');
    final testCommands = [
      ['status', '--offline'],
      ['sessions', 'cleanup', '--enforce'],
      ['rebuild-index'],
    ];
    await resolve(before, 'confirm', receipt: _secret, code: 1, dsn: empty);
    for (final dsn in [empty, incompatible, other.dsn]) {
      final observer = await fixture.observe(dsn: dsn);
      final saved = await databaseSnapshot(observer);
      final files = await snapshot(fixture.root);
      for (final args in [
        ...testCommands,
        ['resolve', '--input', '${fixture.root.path}/protected.json'],
      ]) {
        expect(output(await app.command(args, dsn: dsn), code: 1), contains('restore matching'));
        expect(await databaseSnapshot(observer), saved);
        expect(await snapshot(fixture.root), files);
      }
    }
    final probe = await fixture.observe();
    const password = 'SyntheticReplacementQ9';
    final admin = await PostgresBackend.open(dsn: Platform.environment['DARTCLAW_TEST_POSTGRES_URL']!, poolSize: 1);
    addTearDown(admin.close);
    final uri = Uri.parse(fixture.dsn);
    final role = uri.userInfo.split(':').first;
    final replacement = uri.replace(userInfo: '$role:$password');
    await admin.execute('ALTER ROLE "$role" PASSWORD \'$password\'');
    for (final args in [
      ...testCommands,
      ['resolve', '--input', '${fixture.root.path}/protected.json'],
    ]) {
      final rejected = output(await app.command(args), code: 1);
      expect(rejected, isNot(contains(password)));
      if (args.first != 'resolve') output(await app.command(args, dsn: replacement.toString()));
    }
    expect((await ScheduleFires(probe).inspect(id))!.state, 'uncertain');
    final cut = await PostgresWireCut.listen(PostgresCut.commitReply);
    addTearDown(cut.close);
    cut.armAfter = 'UPDATE schedule_fires SET state=';
    final answer = resolve(
      before,
      'confirm',
      receipt: _secret,
      code: 1,
      dsn: replacement.replace(port: cut.port).toString(),
    );
    await cut.intercepted.future.timeout(const Duration(seconds: 15));
    cut.disconnect();
    final report = await answer;
    expect(report, contains('Outcome unknown'));
    expect(report, isNot(contains(password)));
    expect(cut.dispatches, 1);
    final observed = (await ScheduleFires(probe).inspect(id))!;
    expect(observed.receipt, _secret);
    final verified = output(
      await app.command(['status', '--offline', '--operation', 'schedule:$id'], dsn: replacement.toString()),
    );
    final reference = sha256.convert(utf8.encode(jsonEncode(['schedule', id, _secret]))).toString();
    expect(verified, contains('"receiptFingerprint":"$reference"'));
    await resolve(before, 'confirm', receipt: _secret, dsn: replacement.toString());
    expect(await ScheduleFires(probe).inspect(id), observed);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('checks the restored workspace against the installation', () async {
    final yaml = File('${fixture.root.path}/dartclaw.yaml');
    await yaml.writeAsString((await yaml.readAsString()).replaceFirst('agent:', 'agent:\n  agents:\n    research: {}'));
    final config = loadDartclawConfig(configPath: yaml.path, env: app.environment());
    final home = config.agent.definitions.singleWhere((a) => a.id == 'research').workspace!;
    await WorkspaceService(dataDir: fixture.root.path).prepareManagedAgents([home]);
    for (final directory in [config.workspaceDir, home.directory]) {
      await seedCanonicalMemory(
        directory,
        topics: const {
          'protected': [_secret],
        },
      );
    }
    final owner = await fixture.open();
    final pending = await queued(owner, 'manual');
    await owner.close();
    final clone = await fixture.database('restore', source: fixture.dsn);
    Future<String> report(int code) async =>
        output(await app.command(['status', '--offline', '--restore'], dsn: clone), code: code);
    final location = Directory(home.directory);
    final recovered = await location.rename('${fixture.root.path}/staged');
    expect(await report(1), contains('workspace_unverified'));
    expect(location.existsSync(), false);
    await recovered.rename(home.directory);
    final inventory = await report(0);
    final index = File('${home.directory}/MEMORY.md');
    final captured = await index.readAsString();
    await index.writeAsString('truncated');
    expect(await report(1), contains('workspace_unverified'));
    expect(await index.readAsString(), 'truncated');
    await index.writeAsString(captured);
    for (final value in [
      'owner',
      'agent:research',
      'schedule:$pending',
      'Attachments: verified',
      'Installation: verified',
    ]) {
      expect(inventory, contains(value));
    }
    final marker = PostgresInstallation(fixture.root);
    final old = await marker.attachments.rename('${fixture.root.path}/offline');
    expect(await report(1), contains('attachment_unverified'));
    await old.rename(marker.attachments.path);
    expect(await report(0), inventory);
  });

  test('reports live process and independent degradation signals', () async {
    await app.start();
    final config = loadDartclawConfig(configPath: '${fixture.root.path}/dartclaw.yaml', env: app.environment());
    final db = await PostgresBackend.open(dsn: fixture.dsn, poolSize: 1);
    addTearDown(db.close);
    final meter = UsageTracker(dataDir: fixture.root.path, kv: KvService.postgres(db));
    await meter.admit(
      'synthetic-attempt',
      timestamp: DateTime.now(),
      sessionId: null,
      agentName: _secret,
      provider: 'synthetic',
    );
    final corpus = MemoryCorpusService(workspaceDir: config.workspaceDir);
    addTearDown(corpus.close);
    final imports = KnowledgeImports(db, corpus, WikiPageStore(workspaceDir: config.workspaceDir));
    await imports.accept('pending-import', 'digest', _secret, {'private': _secret});
    final manifest = await corpus.manifest();
    await IndexHealthStore(workspaceDir: config.workspaceDir).recordDegraded(
      canonicalRevision: manifest.collectionRevision,
      canonicalFingerprint: manifest.fingerprint,
      stage: 'projection',
      reason: _secret,
    );
    final gap = await inspect('usage:synthetic-attempt', offline: false);
    expect(gap['state'], 'missing_reading');
    expect(gap['conflict'], false);
    expect(gap['proof'], 'metering_only');
    final result = output(await app.command(['status']));
    for (final signal in [
      'Storage: ready',
      'Budget: incomplete',
      'Index: degraded',
      'Retrieval: incomplete',
      'Import: pending',
      'import:pending-import',
    ]) {
      expect(result, contains(signal));
    }
    final health = await app.get('/health');
    expect(health, isNot(contains(_secret)));
    expect(health, isNot(contains('pending-import')));
    final admin = await PostgresBackend.open(dsn: Platform.environment['DARTCLAW_TEST_POSTGRES_URL']!, poolSize: 1);
    addTearDown(admin.close);
    final lock = Completer<void>();
    final waiting = Completer<void>();
    final blocker = db.transaction((tx) async {
      await tx.execute('LOCK TABLE dartclaw_schema IN ACCESS EXCLUSIVE MODE');
      waiting.complete();
      await lock.future;
    });
    try {
      await waiting.future;
      await admin.query(
        "SELECT pg_terminate_backend(pid) AS killed FROM pg_locks WHERE locktype='advisory' AND granted AND database=(SELECT oid FROM pg_database WHERE datname=?)",
        [Uri.parse(fixture.dsn).pathSegments.single],
      );
      for (var i = 0; i < 80; i++) {
        if ((await app.get('/health')).contains('ownership_unverified')) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      final paused = output(await app.command(['status']).timeout(const Duration(seconds: 5)));
      expect(paused, contains('running at'));
      expect(paused, contains('ownership_unverified'));
      expect(paused, contains('Details: unavailable'));
    } finally {
      lock.complete();
      await blocker;
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
  test('inspects one operation through the serving administrator boundary', () async {
    final yaml = File('${fixture.root.path}/dartclaw.yaml');
    const restricted = 'SyntheticLocalInstallX9Reader';
    await yaml.writeAsString(
      (await yaml.readAsString()).replaceFirst(
        'gateway:',
        'gateway:\n  mcp_clients:\n    - name: synthetic\n      token: \${FIXTURE_ACCESS_TOKEN}Reader',
      ),
    );
    final db = await fixture.open();
    final fires = ScheduleFires(db);
    final first = (await fires.enqueue(
      jobId: 'job-a',
      definition: 'digest-a',
      destination: 'target-a',
      sessionKey: _secret,
      once: false,
    ))!;
    final second = (await fires.enqueue(
      jobId: 'job-b',
      definition: 'digest-b',
      destination: 'target-b',
      sessionKey: _secret,
      once: false,
    ))!;
    await fires.claim(first, 'execution');
    await fires.claim(second, 'execution');
    await fires.executed(second, _secret);
    await db.close();
    await app.start();
    final probe = ScheduleFires(await fixture.observe());
    final snapshot = await probe.inspect(first);
    expect(snapshot!.state, 'uncertain');
    Future<String> see(String id) => app.command(['status', '--operation', 'schedule:$id']).then(output);
    final held = await see(first);
    expect(held, contains('"owner":"schedule"'));
    expect(held, contains('"state":"uncertain"'));
    expect(held, contains('"conflict":true'));
    expect(held, contains('"revision":${snapshot.revision}'));
    expect(held, isNot(contains(second)));
    final known = await see(second);
    expect(known, contains('"conflict":false'));
    expect(known, contains('"state":"confirmed"'));
    expect(await see('unknown'), contains('no_match'));
    for (final credential in [null, restricted]) {
      for (final id in [first, 'unknown']) {
        final denied = await app.request(
          'POST',
          '/api/operator/status',
          status: 401,
          body: {'operation': 'schedule:$id'},
          owner: credential != null,
          credential: credential,
        );
        expect(denied, isNot(contains(id)));
        expect(denied, isNot(contains('uncertain')));
      }
    }
    expect(await probe.inspect(first), snapshot);
    expect((await probe.inspect(second))!.receipt, _secret);
    expect(app.logs.join('\n'), isNot(contains(first)));
    await app.close();
    expect(output(await app.command(['status', '--operation', 'schedule:$first']), code: 1), contains('unavailable'));
  }, timeout: const Timeout(Duration(minutes: 2)));
}
