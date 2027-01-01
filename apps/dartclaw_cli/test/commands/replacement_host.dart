import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/conversation/session_findings.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:test/test.dart';

import 'installation_live_support.dart' as capture;

import '../../../../packages/dartclaw_runtime/test/integration/memory_review_fixture.dart';
import '../../../../packages/dartclaw_runtime/test/integration/team_conversations_fixture.dart';
import '../../../../packages/dartclaw_runtime/test/mcp/mcp_test_support.dart';

final dispatches = File('${File(cli).parent.path}/dispatches');
const fireName = 'restore-once';
const dispatchPrompt = 'recovery-dispatch $fireName';
const job = {
  'id': fireName,
  'prompt': dispatchPrompt,
  'schedule': {'type': 'once', 'at': '2099-12-01T10:00:00Z'},
  'delivery': 'none',
};

Future<String> queueAction(Host host, PostgresBackend writer) async {
  final store = PendingScheduleChangeStore(File('${host.root.path}/pending-schedule-changes.json'));
  await store.add(
    PendingScheduleChange(
      changeId: 'proposal',
      jobId: 'parked',
      kind: PendingChangeKind.created,
      job: {...job, 'id': 'parked', 'type': 'prompt'},
      requester: 'owner',
      requestedAt: DateTime.now(),
    ),
  );
  await host.config.writeAsString('scheduling:\n  jobs: [${jsonEncode(job)}]\n', mode: FileMode.append);
  final parsed = ScheduledJob.fromConfig(job);
  final id = (await ScheduleFires(writer).enqueue(
    jobId: parsed.id,
    definition: parsed.definition,
    destination: parsed.destination,
    sessionKey: parsed.sessionKey,
    once: true,
  ))!;
  return 'schedule:$id';
}

Future<void> replace(TestPostgresInstallation fixture, Host source) async {
  // SQL pins absolute artifact and private journal paths. Mount the new empty
  // directory at the original binding only after the prior home is excluded.
  final root = source.root;
  final target = Host(root, await fixture.database('replacement'));
  final original = await serve(source, fixture);
  await seedThread(original);
  final corrected = await correct(original);
  await historicalReads(original, corrected);
  final erased = await uploadConversation(original);
  await original.message('Single-reader route', sender: pat, recipient: 'D0PAT', thread: null);
  await original.reply('Direct only');
  await checkThread(original);
  final edited = await queuedEdit(original);
  await original.close();
  final owner = await fixture.open();
  final approval = await approve(source, owner);
  final withdrawalDigest = await admitEvidence(owner);
  final fire = await queueAction(source, owner);
  await owner.close();
  final expected = await source.inspect(fire);
  expect(expected['target'], isNotEmpty);
  expect(expected['state'], 'queued');
  final inventory = await source.inventory();
  expect(inventory, contains(fire));
  final captured = DateTime.now();
  final originalDb = await fixture.observe();
  final expectation = await digest(originalDb);
  final review = 'review:${(await originalDb.query('SELECT id FROM review_operations')).single['id']}';
  final recorded = await source.inspect(review);
  expect(recorded['state'], 'committed');
  final backupId = await backup(source, expectation);
  await originalDb.close();
  final observed = await fixture.observe();
  final external = ScheduleFires(observed);
  await source.restart(
    starts: 1,
    check: (_, _) async {
      await awaitTeamState(
        () async => (await external.inspect(fire.split(':').last))?.state == 'confirmed' ? true : null,
        'receiver receipt',
      );
    },
  );
  final receipt = await source.inspect(fire);
  expect(receipt['state'], 'confirmed');
  final accepted = (await dispatches.readAsLines()).single;
  expect(accepted, startsWith('accepted:$fireName:'));
  final proof = (await external.inspect(fire.split(':').last))!;
  expect(proof.receipt, isNotEmpty);
  final later = await serve(source, fixture);
  await replay(later, erased, team);
  await later.close();
  await applyWithdrawal(source, observed, withdrawalDigest);
  await observed.close();
  final decisions = (
    deleted: erased,
    revoked: team,
    fingerprint: receipt['target'],
    fireId: receipt['id'],
    digest: withdrawalDigest,
  );
  final admin = await PostgresBackend.open(dsn: Platform.environment['DARTCLAW_TEST_POSTGRES_URL']!, poolSize: 1);
  await admin.execute('ALTER DATABASE "${Uri.parse(source.url).pathSegments.single}" ALLOW_CONNECTIONS false');
  await admin.close();
  await source.root.rename('${scratch.path}/prior-host');
  await source.root.create();
  final lost = DateTime.now();
  await recover(target);
  expect(await copiedFiles(target), backupId.files);
  final replacementDb = await fixture.observe(dsn: target.url);
  expect(await digest(replacementDb), expectation);
  expect(await target.inspect(review), recorded);
  print(
    'Recovery ID ${backupId.id}: verified all relational rows and ${backupId.files.length} protected files at capture.',
  );
  await attachmentTrial(target, fixture, erased.session, erased.file);
  expect(await target.inventory(), inventory);
  expect(await target.command(['doctor']), contains('[pass] database.schema'));
  expect(await target.inspect(fire), expected);
  await target.resolveSchedule(expected, 'hold');
  final parked = await target.inspect(fire);
  expect(parked['state'], 'uncertain');
  expect(parked['conflict'], true);
  expect(await target.command(['resolve', '--input', '${scratch.path}/expected.json'], code: 1), isNotEmpty);
  expect(await target.inspect(fire), parked);
  if (stage == 'workspaces') await workspaces(target, fixture, approval);
  // Coverage through exclusion is independent of the restored queue. Keep the
  // host offline while the later decisions are still withheld.
  expect(await dispatches.readAsLines(), [accepted]);
  expect(await replacementDb.query('SELECT id FROM sessions WHERE id=?', [erased.session]), hasLength(1));
  expect(parked['id'], decisions.fireId);
  expect(parked['target'], decisions.fingerprint);
  final mutation = ScheduleMutationService(writer: ConfigWriter(configPath: target.config.path));
  final spent = ScheduledJob.fromConfig((await mutation.readJobs()).single);
  expect(spent.id, fireName);
  expect(spent.definition, proof.definition);
  await applyWithdrawal(target, replacementDb, decisions.digest);
  final joined = await serve(target, fixture);
  await checkThread(joined);
  await historicalReads(joined, corrected);
  expect(await joined.runtime.sessionService.getSession(erased.session), isNotNull);
  await replay(joined, decisions.deleted, decisions.revoked);
  final parkedEdit = await joined.runtime.sessionService.getConversationState(edited);
  expect(parkedEdit.submissions.last.revisionId, 'edit-once');
  expect(parkedEdit.submissions.last.message, 'accepted edit');
  print(
    'History: original allowed, sibling refused, erased ID absent, revoked ID/search/file refused, owner retained history.',
  );
  print('Task interrupted, edit revision retained, current and historical citations match, reader domains enforced.');
  final history = await joined.session(firstThread);
  final controlId = (await joined.runtime.messageService.getMessages(history.id)).last.id;
  await joined.close();
  expect(await target.config.readAsString(), isNot(contains(decisions.revoked)));
  expect(await target.command(['rebuild-index']), isNotEmpty);
  await target.restart(
    check: (client, endpoint) async {
      Future<HttpClientResponse> read(String id) async {
        final req = await client.getUrl(endpoint.resolve('/api/sessions/$id/messages'));
        req.headers.set('Authorization', 'Bearer $ownerToken');
        return req.close();
      }

      final deleted = await read(decisions.deleted.session);
      expect(deleted.statusCode, 404);
      await deleted.drain<void>();
      final control = await read(history.id);
      expect(control.statusCode, 200);
      expect(await control.transform(utf8.decoder).join(), contains(controlId));
    },
  );
  expect(await target.inventory(), contains('Installation: verified'));
  expect(await target.inspect(fire), parked);
  expect(await dispatches.readAsLines(), [accepted]);
  await mutation.removeSpent(spent.id, spent.definition);
  expect(await mutation.readJobs(), isEmpty);
  final confirmation = (await dispatches.readAsLines()).single;
  await target.resolveSchedule(parked, 'confirm', receipt: confirmation);
  final settled = await target.inspect(fire);
  expect(settled['state'], 'confirmed');
  expect((await ScheduleFires(replacementDb).inspect(fire.split(':').last))!.receipt, confirmation);
  await target.resolveSchedule(parked, 'confirm', receipt: confirmation);
  expect(await target.inspect(fire), settled);
  expect(await dispatches.readAsLines(), [accepted]);
  await target.restart(starts: 1);
  expect(await dispatches.readAsLines(), [accepted]);
  expect(await EvidenceStore(replacementDb).recordByLocator(withdrawal.toString()), isNull);
  print('Offline evidence owner: withdrawal and purge matched the protected pre-change digest on both copies.');
  final proposals = PendingScheduleChangeStore(File('${root.path}/pending-schedule-changes.json'));
  await proposals.load();
  expect(proposals.values.single.changeId, 'proposal');
  print('Schedule: one dispatch, held over two starts, receipt confirmed once, proposal parked.');
  print(
    'Observed recovery-point age ${lost.difference(captured).inMilliseconds} ms, recovery ${DateTime.now().difference(lost).inMilliseconds} ms.',
  );
}

final scratch = File(cli).parent.parent;

Future<String> tool(String command, List<String> args, [Host? host]) async {
  final database = host == null ? null : Uri.parse(host.url);
  final executable = command.startsWith('pg_')
      ? [
          'docker',
          'exec',
          Platform.environment['REHEARSAL_POSTGRES']!,
          command,
          if (database != null) ...['-U', database.userInfo.split(':').first, '-d', database.pathSegments.single],
        ]
      : [command];
  final result = await Process.run(executable.first, [...executable.skip(1), ...args], workingDirectory: scratch.path);
  expect(result.exitCode, 0, reason: '$command: ${result.stderr}');
  return result.stdout as String;
}

const archive = 'dartclaw-files.tar.gz';
const dump = '/tmp/dartclaw.dump';

Future<Map<String, String>> copiedFiles(Host host) async {
  final files = await capture.snapshot(host.root);
  return {
    for (final file in files.entries)
      if (file.value case final List<int> bytes) file.key: sha256.convert(bytes).toString(),
  };
}

Future<({String id, Map<String, String> files})> backup(Host source, String rows) async {
  await tool('pg_dump', ['--format=custom', '--file=$dump'], source);
  final entries = [
    'dartclaw.yaml',
    '.dartclaw-installation',
    'attachments',
    'workspace',
    'logs',
    for (final entry in [
      'agents',
      'projects.json',
      'credentials',
      'pending-schedule-changes.json',
      'workflows',
      'tasks',
      'gateway_token',
    ])
      if (FileSystemEntity.typeSync('${source.root.path}/$entry') != FileSystemEntityType.notFound) entry,
  ];
  await tool('tar', ['-C', source.root.path, '-czf', archive, ...entries]);
  expect(await tool('pg_restore', ['--list', dump]), contains('schedule_fires'));
  expect(await tool('tar', ['-tzf', archive]), contains('pending-schedule-changes.json'));
  final all = await copiedFiles(source);
  final files = Map.fromEntries(all.entries.where((row) => entries.contains(row.key.split('/').first)));
  expect(
    files.keys,
    containsAll([
      'tasks/inspected/artifacts/summary',
      'pending-schedule-changes.json',
      'agents/research/identity.json',
      'dartclaw.yaml',
      '.dartclaw-installation',
    ]),
  );
  final sorted = files.keys.toList()..sort();
  final id = sha256.convert(
    utf8.encode(
      jsonEncode([
        rows,
        for (final file in sorted) [file, files[file]],
      ]),
    ),
  );
  return (id: id.toString(), files: files);
}

Future<void> recover(Host target) async {
  expect(target.root.listSync(), isEmpty);
  await tool('tar', ['-C', target.root.path, '-xzf', archive]);
  await tool('pg_restore', ['--exit-on-error', '--no-owner', dump], target);
  for (final excluded in ['sessions', 'kv.json', 'turn_state.json']) {
    expect(FileSystemEntity.typeSync('${target.root.path}/$excluded'), FileSystemEntityType.notFound);
  }
}

extension Recovery on Host {
  Future<String> inventory({int code = 0}) => command(['status', '--offline', '--restore'], code: code);

  Future<Map<String, dynamic>> inspect(String id) async {
    final status = await command(['status', '--offline', '--operation', id]);
    return jsonDecode(status.trim().split('\n').last) as Map<String, dynamic>;
  }

  Future<void> resolveSchedule(Map<String, dynamic> expected, String action, {String? receipt}) async {
    final file = File('${scratch.path}/expected.json');
    await secureWriteFile(file, jsonEncode({'expected': expected, 'action': action, 'receipt': ?receipt}));
    await command(['resolve', '--input', file.path]);
  }
}

Future<TeamServe> serve(Host host, TestPostgresInstallation fixture) async {
  final app = TeamServe(host.root);
  addTearDown(app.close);
  await app.restart(
    dreaming: false,
    backend: await fixture.open(dsn: host.url, dataDir: host.root),
  );
  return app;
}

Future<({String session, String branch, String file, int lifetime})> uploadConversation(TeamServe app) async {
  final id = await app.newSoloSession();
  final upload = await app.upload(id, utf8.encode('proof'));
  expect(upload.statusCode, 201);
  final payload = jsonDecode(await upload.readAsString()) as Map<String, dynamic>;
  await app.webExchange(id, 'launch file', 'received', attachments: [payload]);
  final answer = (await app.runtime.messageService.getMessages(id)).last;
  final source = await app.settled(id);
  final fork = await app.call(
    'POST',
    '/api/sessions/$id/messages/${answer.id}/branch',
    body: {'kind': 'fork', 'mutation_id': 'backup-fork', 'conversation_revision': source.revision},
  );
  final body = await fork.readAsString();
  expect(fork.statusCode, 201, reason: body);
  final branch = (jsonDecode(body) as Map)['destinationSessionId'] as String;
  final store = app.runtime.messageService.conversations!.attachments!;
  expect((await store.open(branch, payload['id'] as String)).bytes, utf8.encode('proof'));
  return (session: id, branch: branch, file: payload['id'] as String, lifetime: source.lifetime);
}

Future<String> queuedEdit(TeamServe app) async {
  final id = await app.newSoloSession();
  Future<int> submit(String text) async => (await app.call(
    'POST',
    '/api/sessions/$id/send',
    body: {'message': text, 'submission_id': text, 'revision_id': 'rev-$text'},
  )).statusCode;
  expect(await submit('active'), 200);
  await app.claude.waitForNextRequest();
  expect(await submit('waiting'), 202);
  final state = await app.runtime.sessionService.getConversationState(id);
  final pending = state.queue.single;
  final response = await app.call(
    'PATCH',
    '/api/sessions/$id/queue/${pending.queueId}',
    body: {'conversation_revision': state.revision, 'message': 'accepted edit', 'revision_id': 'edit-once'},
  );
  expect(response.statusCode, 200);
  expect((await app.runtime.sessionService.getConversationState(id)).queue.single.revisionId, 'edit-once');
  return id;
}

Future<void> seedThread(TeamServe app) async {
  app.slackDownload = (_) => utf8.encode('recovery');
  await app.message(
    'Source material',
    files: [
      {
        'name': 'proof.txt',
        'mimetype': 'text/plain',
        'size': 8,
        'url_private_download': 'https://slack.com/synthetic-files/one',
      },
    ],
  );
  await app.reply('jettyquartz');
  await app.message('Sibling discussion', thread: secondThread);
  await app.reply('Visiting the harbor.');
  final tasks = app.runtime.taskService;
  final artifact = File('${app.directory.path}/tasks/inspected/artifacts/summary');
  await artifact.parent.create(recursive: true);
  await artifact.writeAsString('synthetic artifact');
  await tasks.create(
    id: 'inspected',
    origin: const RunOrigin(surface: 'web'),
    title: 'Review backup',
    description: 'Awaiting operator',
  );
  for (final state in [TaskStatus.queued, TaskStatus.running, TaskStatus.interrupted]) {
    await tasks.transition('inspected', state);
  }
  await tasks.addArtifact(
    id: 'backup-summary',
    taskId: 'inspected',
    name: 'summary',
    kind: ArtifactKind.document,
    path: artifact.path,
  );
}

Future<void> checkThread(TeamServe app) async {
  final dm = (await app.runtime.sessionService.listSessions(type: SessionType.channel))
      .where((s) => s.channelKey!.contains(pat))
      .single;
  expect((await app.runtime.messageService.getMessages(dm.id)).last.content, 'Direct only');
  final source = await app.session(firstThread);
  final sibling = await app.session(secondThread);
  final saved = await app.runtime.messageService.getMessages(source.id);
  expect(saved, hasLength(2));
  final id = saved.last.id;
  final file = ((jsonDecode(saved.first.metadata!) as Map)['attachments'] as List).single as Map;
  final handle = file['id'] as String;
  final store = app.runtime.messageService.conversations!.attachments!;
  expect((await store.open(source.id, handle)).bytes, utf8.encode('recovery'));
  await expectLater(store.open(sibling.id, handle), throwsStateError);
  for (final reader in [source, sibling]) {
    final actor = await app.caller(reader, alexOne);
    for (final args in [
      {'query': 'jettyquartz'},
      {'message_id': id},
    ]) {
      final output = resultText(toolResult(await callTool(actor, 'conversation_lookup', arguments: args)));
      final found = (jsonDecode(output) as Map)['sources'] as List;
      if (reader == source) {
        expect((found.single as Map)['message_id'], id);
      } else {
        expect(found, isEmpty);
      }
    }
  }
  expect((await app.runtime.taskService.get('inspected'))!.status, TaskStatus.interrupted);
  final taskResponse = await app.call('GET', '/api/tasks/inspected');
  expect(taskResponse.statusCode, 200);
  final artifacts = (jsonDecode(await taskResponse.readAsString()) as Map)['artifacts'] as List;
  final summary = artifacts.cast<Map<String, dynamic>>().singleWhere((artifact) => artifact['id'] == 'backup-summary');
  expect(summary['content'], 'synthetic artifact');
}

Future<String> digest(PostgresBackend backend) async {
  final tables = await backend.query(
    'SELECT tablename FROM pg_tables WHERE schemaname=current_schema() ORDER BY tablename',
  );
  final byTable = <String, Object>{};
  for (final table in tables) {
    final name = table['tablename']! as String;
    byTable[name] = await backend.query(
      'SELECT to_jsonb(t)::text AS item FROM "${name.replaceAll('"', '""')}" t ORDER BY item',
    );
  }
  expect(
    byTable.keys,
    containsAll(['schedule_fires', 'messages', 'conversation_work', 'review_operations', 'attachment_files']),
  );
  return sha256.convert(utf8.encode(jsonEncode(byTable))).toString();
}

Future<Map<String, dynamic>> fact(TeamServe app, String name, Map<String, Object?> args, {String? reader}) async {
  final answer = reader == null ? await app.rpc(name, args) : await app.rpc(name, args, token: 'reader-$reader');
  expect(answer['isError'], isNot(true), reason: resultText(answer));
  return resultPayload(answer);
}

Future<(int, int)> correct(TeamServe app) async {
  Future<int> publish(String value, String from, String label) async =>
      (await fact(app, 'kg_add', {
            'entity': 'Pier',
            'predicate': label == 'eng' ? 'opening' : 'other',
            'value': value,
            'valid_from': from,
            'source': 'reviewed-plan',
            'domains': [label],
          }))['id']
          as int;
  final old = await publish('Monday', '2000-01-01', 'eng');
  expect(
    (await fact(app, 'kg_invalidate', {'id': old, 'invalidated_at': '2001-01-01', 'reason': 'superseded'}))['status'],
    'invalidated',
  );
  final current = await publish('Thursday', '2002-01-01', 'eng');
  await publish('restricted', '2003-01-01', 'sales');
  return (old, current);
}

Future<void> historicalReads(TeamServe app, (int, int) refs) async {
  for (final (date, id) in [('2000-06-01', refs.$1), (null, refs.$2)]) {
    final result = await fact(app, 'kg_query', {'entity': 'Pier', 'as_of': ?date}, reader: 'eng');
    final citation = (result['facts'] as List).single as Map;
    expect(citation['id'], id);
    expect(citation['value'], date == null ? 'Thursday' : 'Monday');
    if (date != null) expect(citation['invalidated_at'], startsWith('2001-01-01'));
  }
  final narrow = await fact(app, 'kg_timeline', {'entity': 'Pier'}, reader: 'eng');
  expect((narrow['facts'] as List).map((row) => (row as Map)['id']), [refs.$1, refs.$2]);
  final restricted = await fact(app, 'kg_query', {'entity': 'Pier'}, reader: 'sales');
  expect(((restricted['facts'] as List).single as Map)['value'], 'restricted');
}

const researchId = 'research';
AgentWorkspace home(Host host) =>
    AgentWorkspace(agentId: researchId, directory: AgentWorkspace.managedDirectoryFor(host.root.path, researchId));

Future<ReviewFixture> reviewAt(Host host, PostgresBackend writer, String id) async {
  final review = ReviewFixture.restored(host.root, id, PostgresConversations(writer, language: 'english'));
  await review.agentCorpus.close();
  review.agentCorpus = MemoryCorpusService(workspaceDir: home(host).directory);
  return review;
}

Future<(String, String, Object)> approve(Host source, PostgresBackend writer) async {
  final managed = home(source);
  await seedCanonicalMemory(
    managed.directory,
    topics: const {
      'launch': ['Tuesday'],
    },
  );
  final fixture = await reviewAt(source, writer, '');
  try {
    final session = await fixture.sessions.createSession(workspace: managed);
    await fixture.exchange('Named launch update', inSession: session.id);
    final summary = (await fixture.service.prepare(session.id)).summary!;
    final id = summary.reviewId!;
    final proposal = await fixture.service.reviewDetail(session.id, id, principal: managed.storagePrincipal);
    final approval = await fixture.service.decideReview(
      session.id,
      id,
      MemoryReviewAction.approve,
      proposal!['decision']! as String,
      principal: managed.storagePrincipal,
    );
    expect(approval.status, MemoryReviewStatus.saved);
    expect(
      (await fixture.service.reviewReversal(session.id, id, principal: managed.storagePrincipal)).status,
      MemoryReversalStatus.preview,
    );
    return (session.id, id, approval.receipt!);
  } finally {
    await fixture.close();
  }
}

Future<void> workspaces(Host target, TestPostgresInstallation fixture, (String, String, Object) approval) async {
  final (session, id, receipt) = approval;
  final agent = home(target);
  final folder = Directory(agent.directory);
  final original = await folder.rename('${scratch.path}/agent-copy');
  final principal = agent.storagePrincipal;
  Future<void> check({required bool available}) async {
    final writer = await fixture.open(dsn: target.url, dataDir: target.root);
    final review = await reviewAt(target, writer, session);
    try {
      Future<MemoryReversal> reverse([String? key]) =>
          review.service.reviewReversal(session, id, principal: principal, decision: key);
      final shown = await review.service.reviewDetail(session, id, principal: principal);
      final preview = await reverse();
      if (!available) {
        expect(shown, isNull);
        expect(preview.status, MemoryReversalStatus.unavailable);
        expect((await reverse('unsatisfied')).status, MemoryReversalStatus.unavailable);
        return;
      }
      expect(shown!['receipt'], receipt);
      expect(preview.status, MemoryReversalStatus.preview);
      final result = await reverse(preview.decision);
      expect(result.status, MemoryReversalStatus.reversed);
      expect(result.receipt, isNotNull);
      expect((await reverse(preview.decision)).receipt, result.receipt);
      final corpus = await review.agentCorpus.readCorpus();
      expect(
        [
          for (final topic in corpus.topics)
            for (final entry in topic.entries) entry.content,
        ],
        ['Tuesday'],
      );
      expect(
        await writer.query("SELECT id FROM review_operations WHERE review_id=? AND status='committed'", [id]),
        hasLength(2),
      );
    } finally {
      await review.close();
      await writer.close();
    }
  }

  for (final trial in ['missing', 'other']) {
    if (trial == 'other') {
      await seedCanonicalMemory(
        folder.path,
        topics: const {
          'launch': ['Thursday'],
        },
      );
    }
    expect(await target.inventory(code: 1), contains('workspace_unverified'));
    await check(available: false);
    if (trial == 'missing') {
      expect(folder.existsSync(), isFalse);
    } else {
      await folder.delete(recursive: true);
    }
  }
  await original.rename(folder.path);
  expect(await target.inventory(), contains('Workspace agent:research'));
  await check(available: true);
  print('Workspaces: missing and wrong homes refused, restored approval reversed once with a stable receipt.');
}

Future<void> attachmentTrial(Host target, TestPostgresInstallation fixture, String adminSession, String id) async {
  final file = File('${target.root.path}/attachments/$id');
  final service = await fixture.open(dsn: target.url, dataDir: target.root);
  final store = PostgresAttachments(service);
  final expected = (await store.metadata(adminSession, id))['digest'];
  final withheld = await file.rename('${scratch.path}/staged-attachment');
  await expectLater(store.open(adminSession, id), throwsStateError);
  await service.close();
  expect(await target.inventory(code: 1), contains('attachment_unverified'));
  await withheld.rename(file.path);
  expect('sha256:${sha256.convert(await file.readAsBytes())}', expected);
  print('Withheld attachment refused by installed inventory. Restored bytes match the original manifest.');
}

Future<void> replay(
  TeamServe app,
  ({String session, String branch, String file, int lifetime}) deleted,
  String group,
) async {
  final id = deleted.session;
  final session = await app.runtime.sessionService.getSession(id);
  expect(session, isNotNull);
  expect((await app.runtime.sessionService.getConversationState(id)).lifetime, deleted.lifetime);
  final history = await app.call('GET', '/api/sessions/$id/messages');
  expect(await history.readAsString(), contains('launch file'));
  await app.runtime.sessionService.deleteSession(id);
  expect(await app.runtime.sessionService.getSession(id), isNull);
  expect((await app.call('GET', '/api/sessions/$id/messages')).statusCode, 404);
  final bytes = app.runtime.messageService.conversations!.attachments!;
  await expectLater(bytes.open(id, deleted.file), throwsStateError);
  expect((await bytes.open(deleted.branch, deleted.file)).bytes, utf8.encode('proof'));
  final source = await app.session(firstThread);
  final original = (await app.runtime.messageService.getMessages(source.id));
  final ref = ((jsonDecode(original.first.metadata!) as Map)['attachments'] as List).single as Map;
  final reader = await app.caller(source, alexOne);
  final access = await app.call('DELETE', '/api/config/channels/slack/group-allowlist', body: {'entry': group});
  final result = await access.readAsString();
  expect(access.statusCode, 200, reason: result);
  expect(result, isNot(contains(group)));
  expect(app.channels.findingsProvenance(source, alexOne), isNull);
  for (final args in [
    {'query': 'jettyquartz'},
    {'message_id': original.last.id},
  ]) {
    final body = resultText(toolResult(await callTool(reader, 'conversation_lookup', arguments: args)));
    expect((jsonDecode(body) as Map)['status'], 'unavailable');
    expect((jsonDecode(body) as Map)['sources'], isEmpty);
  }
  await expectLater(bytes.open(source.id, ref['id'] as String), throwsStateError);
  final historyForOwner = await app.call('GET', '/api/sessions/${source.id}/messages');
  expect(historyForOwner.statusCode, 200);
  expect(await historyForOwner.readAsString(), contains(original.last.id));
}

const withdrawal = EvidenceLocator('slack:C0SEC', 'retired-source');

Future<String> admitEvidence(PostgresBackend writer) async {
  final store = EvidenceStore(writer);
  await store.applyDrop(
    source: withdrawal.source,
    mode: EvidenceDropMode.append,
    records: [
      EvidenceRecordInput(
        externalId: withdrawal.externalId,
        body: 'obsolete publication',
        url: 'https://example.invalid/replacement',
        author: 'Operator',
        createdAt: DateTime.utc(2026),
        domains: DomainLabels.parse(['eng'], field: 'domains'),
      ),
    ],
  );
  return (await store.currentDigest(withdrawal))!;
}

Future<void> applyWithdrawal(Host host, PostgresBackend observer, String expected) async {
  final store = EvidenceStore(observer);
  expect(await store.currentDigest(withdrawal), expected);
  final input = ['evidence', withdrawal.toString(), '--expect', expected];
  expect(await host.command([...input, '--withdraw']), contains('Withdrawn'));
  expect(await store.recordByLocator(withdrawal.toString()), isNull);
  expect(await host.command([...input, '--purge']), contains('Purged'));
  expect((await observer.query('SELECT body FROM evidence_records')).single['body'], '');
}

const ownerToken = 'SyntheticRestoreFixtureToken9';
final cli = Platform.environment['REHEARSAL_CLI']!;
final stage = Platform.environment['REHEARSAL_STAGE']!;

void main() {
  setUpAll(initEmbeddedTemplates);
  tearDownAll(resetTemplates);
  test('replacement host $stage', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final source = Host(fixture.root, fixture.dsn);
    await source.initialize();
    final db = await fixture.observe();
    final before = await identity(db);
    final marker = PostgresInstallation(source.root).marker;
    expect(before, [
      {'epoch': 2, 'installation_id': await marker.readAsString()},
    ]);
    await source.restart();
    expect(await identity(db), before);
    await db.close();
    final binary = await sha256.bind(File(cli).openRead()).single;
    final version = await source.command(['--version']);
    print('Installed AOT ${version.trim()} SHA-256 $binary');
    print('Fresh: epoch 2, same installation marker and schema, HTTP 200 and storage ready on both starts.');
    if (stage == 'fresh') return;
    await replace(fixture, source);
  });
}

Future<List<Map<String, Object?>>> identity(PostgresBackend db) =>
    db.query('SELECT epoch, installation_id::text FROM dartclaw_schema');

final class Host(final Directory root, final String url) {
  File get config => File('${root.path}/dartclaw.yaml');
  Map<String, String> get environment => {
    'HOME': root.path,
    'PATH': '${File(cli).parent.path}:/usr/bin:/bin',
    'DARTCLAW_HOME': root.path,
    'DARTCLAW_DATABASE_URL': url,
    'ANTHROPIC_API_KEY': 'SyntheticRestoreFixtureX9',
  };

  Future<String> command(List<String> args, {int code = 0}) async {
    final result = await Process.run(
      cli,
      args,
      workingDirectory: root.path,
      environment: environment,
      includeParentEnvironment: false,
    );
    final output = '${result.stdout}${result.stderr}';
    expect(result.exitCode, code, reason: '${args.first}: $output');
    return output;
  }

  Future<void> initialize() async {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();
    await secureWriteFile(config, '''
data_dir: \${DARTCLAW_HOME}
host: 127.0.0.1
port: $port
database:
  url: \${DARTCLAW_DATABASE_URL}
agent:
  provider: claude
  agents:
    research:
      tools: [Read, memory_read, memory_apply]
channels:
  slack:
    enabled: false
    group_allowlist:
      - id: $team
        development: true
providers:
  claude:
    executable: ${File(cli).parent.path}/claude
    pool_size: 1
container:
  enabled: false
gateway:
  auth_mode: token
  token: $ownerToken
search:
  backend: lexical
credentials:
  anthropic:
    api_key: \${ANTHROPIC_API_KEY}
''');
    final provider = File('${File(cli).parent.path}/claude');
    await provider.writeAsString('''#!${Platform.resolvedExecutable}
import 'dart:convert';
import 'dart:io';
Future<void> main(List<String> args) async {
  if (args.contains('--version')) {
    print('2.1.80');
    return;
  }
  await for (final line in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    final event = jsonDecode(line) as Map;
    if (event['type'] == 'control_request') {
      print(jsonEncode({'type': 'control_response', 'response': {'subtype':'success','request_id':event['request_id'],'response':{}}}));
    } else if (event['type'] == 'user') {
      if (line.contains('$dispatchPrompt')) {
        final receipt = 'accepted:$fireName:\${DateTime.now().microsecondsSinceEpoch}';
        await File('${dispatches.path}').writeAsString('\$receipt\\n', mode: FileMode.append);
      }
      print(jsonEncode({'type':'system','subtype':'init','session_id':'synthetic-session'}));
      print(jsonEncode({'type':'result','result':'Fixture response','is_error':false,'session_id':'synthetic-session','usage':{'input_tokens':7,'output_tokens':3}}));
    }
  }
}
''');
    expect((await Process.run('chmod', ['700', provider.path])).exitCode, 0);
    expect(await command(['doctor', '--fix']), contains('[pass] database.schema'));
    expect(await command(['doctor']), contains('[pass] database.schema'));
  }

  Future<void> restart({int starts = 2, Future<void> Function(HttpClient, Uri)? check}) async {
    final port = RegExp(r'^port: (\d+)$', multiLine: true).firstMatch(await config.readAsString())!.group(1);
    for (var start = 0; start < starts; start++) {
      final child = await Process.start(
        cli,
        ['serve'],
        workingDirectory: root.path,
        environment: environment,
        includeParentEnvironment: false,
      );
      final logs = <String>[];
      for (final stream in [child.stdout, child.stderr]) {
        stream.transform(utf8.decoder).transform(const LineSplitter()).listen(logs.add);
      }
      final client = HttpClient();
      try {
        for (var n = 0; n < 200; n++) {
          try {
            final request = await client.getUrl(Uri.parse('http://127.0.0.1:$port/health'));
            final response = await request.close();
            expect(response.statusCode, 200);
            final health = jsonDecode(await response.transform(utf8.decoder).join()) as Map;
            if ((health['storage'] as Map)['ready'] == true) break;
          } on SocketException {
            // The listener binds after installation verification.
          }
          if (n == 199) fail('Writer not ready: ${logs.join("\\n")}');
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        await check?.call(client, Uri.parse('http://127.0.0.1:$port'));
      } finally {
        client.close(force: true);
        child.kill(ProcessSignal.sigint);
        expect(await child.exitCode.timeout(const Duration(seconds: 15)), 0, reason: logs.join('\n'));
      }
    }
  }
}
