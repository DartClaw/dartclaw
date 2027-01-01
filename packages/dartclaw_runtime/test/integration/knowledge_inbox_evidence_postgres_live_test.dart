@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart'
    show DartclawConfig, DatabaseBackend, DatabaseStatement, DomainLabels, McpClientConfig;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show KnowledgeInboxService, WikiPageStore;
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeTurnManager, TestPostgresInstallation;
import 'package:dartclaw_runtime/src/knowledge/knowledge_inbox_read_service.dart';
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart';
import 'package:dartclaw_runtime/src/mcp/context_engine_profile.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../../dartclaw_core/test/storage/postgres_live_support.dart';
import '../scheduling/shell_evidence_feed_fixture.dart';
import 'publication_import_postgres_live_test.dart' show ImportFixture;

void main() {
  test('retains same-name originals from processing time', () async {
    final fixture = await ImportFixture.create();
    final db = fixture.db;
    final owner = fixture.backend;
    fixture.clock = DateTime.utc(2026, 1, 1);
    final reports = fixture.inbox().scheduledJob().onExecute!;
    final archive = Directory(p.join(db.root.path, 'processed'));
    final reader = KnowledgeInboxReadService(workspaceDir: db.root.path);
    final authority = KnowledgeReadAuthority(
      kg: TemporalKnowledgeGraphService(owner),
      inbox: reader,
      mcpClients: [
        McpClientConfig(
          name: 'eng',
          tokenReference: 'eng',
          token: 'reader-token',
          domains: DomainLabels.parse(['eng'], field: 'domains'),
        ),
      ],
    );
    Future<String?> read(String path, String caller) => authority.readInboxFile(
      caller: McpCallerContext(authorityId: caller, sourceEvent: 'client'),
      tool: 'memory_read',
      locator: path,
    );
    void submit(String body) => fixture.drop(body).setLastModifiedSync(DateTime.utc(2011));
    submit('Original one');
    _InboxFixture(db.root, owner).drop('raw', [_record('raw')]);
    expect(await reports(), contains('processed=2'));
    expect(await read('processed/raw.evidence.jsonl', 'owner'), isNull);
    fixture.clock = fixture.clock!.add(const Duration(days: 2));
    submit('Original two');
    // Keep an existing original and deny the second move after durable page work.
    fixture.afterObserve = () async {
      archive.renameSync('${archive.path}.held');
      File(archive.path).writeAsStringSync('blocked');
    };
    expect(await reports(), contains('skipped=1'));
    File(archive.path).deleteSync();
    Directory('${archive.path}.held').renameSync(archive.path);
    expect(await reports(), contains('processed=1'));
    final paths = (await reader.list()).map((item) => item.locator).toList();
    expect(paths, hasLength(2));
    expect([for (final path in paths) await read(path, 'owner')], unorderedEquals(['Original one', 'Original two']));
    for (final path in paths) {
      expect(await read(path, mcpClientPrincipal('eng')), isNull);
    }
    fixture.clock = DateTime.utc(2026, 2, 1);
    await reports();
    expect(await reader.read((await reader.list()).single.locator), 'Original two');
  });

  test('repairs an unchanged append and recovers its archive', () async {
    final db = await TestPostgresInstallation.create(addTearDown);
    final owner = await db.open(initialize: true);
    final monitor = await db.observe();
    Directory(p.join(db.root.path, 'inbox')).createSync();
    final fixture = _InboxFixture(db.root, owner);
    fixture.drop('seed', [_record('a'), _record('unrelated')]);
    await fixture.inbox.runOnce(requireStable: false);
    Future<List<Map<String, Object?>>> identities() =>
        monitor.query('SELECT locator,id FROM evidence_chunks ORDER BY locator');
    final before = await identities();
    final append = fixture.drop('patch', [
      {
        ..._record('a', domains: ['eng']),
        'body': 'Corrected editorial',
      },
      _record('c'),
    ]);
    append.writeAsStringSync(append.readAsStringSync().replaceFirst('snapshot', 'append'));
    final contents = append.readAsStringSync();
    await monitor.execute(
      "ALTER TABLE evidence_chunks ADD CONSTRAINT projection_cut CHECK(text NOT LIKE '%Corrected%') NOT VALID",
    );
    expect((await fixture.inbox.runOnce(requireStable: false)).skipped, hasLength(1));
    expect(await identities(), before);
    expect((await fixture.rows()).first['body'], 'Recorded body for a.');
    expect(await fixture.rows(), hasLength(2));
    await monitor.execute('ALTER TABLE evidence_chunks DROP CONSTRAINT projection_cut');
    final archive = Directory(p.join(db.root.path, 'processed'));
    final failing = fixture.service(
      EvidenceStore(
        owner,
        afterCommit: (_) async {
          archive.renameSync('${archive.path}.held');
          File(archive.path).writeAsStringSync('offline');
        },
      ),
    );
    expect((await failing.runOnce(requireStable: false)).skipped.single.reason, contains('archive pending'));
    File(archive.path).deleteSync();
    Directory('${archive.path}.held').renameSync(archive.path);
    final applied = await identities();
    expect(applied, hasLength(3));
    expect(applied.last, before.last);
    expect((await fixture.inbox.runOnce(requireStable: false)).processed, ['patch.evidence.jsonl']);
    expect(await identities(), applied);
    expect(fixture.file('processed', 'patch').readAsStringSync(), contents);
    await monitor.execute('DELETE FROM evidence_chunks WHERE locator=?', [applied.first['locator']]);
    append.writeAsStringSync(contents);
    final observed = <String>[];
    final probe = _BeforeTransaction(owner, () async {}, observe: observed);
    final report = await fixture.service(EvidenceStore(probe)).runOnce(requireStable: false);
    expect(observed, unorderedEquals(['a', 'c']));
    expect(report.summary, contains('unchanged=2'));
    expect((await identities()).last, before.last);
    final docs = await PostgresFtsIndex(
      owner,
      table: PostgresFtsTable.evidenceChunks,
      language: 'english',
    ).fetch([applied.first['locator']! as String], userId: 'shared');
    expect(docs.single.labels.values, ['eng']);
    expect(docs.single.chunks.join(), contains('Corrected editorial'));
    expect(docs.single.metadata['author'], 'Kim Example');
  });

  test('quarantines an oversized identity before applying the drop', () async {
    await _withInbox((fixture) async {
      final largest = '界' * 224 + 'x' * 8;
      expect(EvidenceLocator('git:dartclaw', largest).toString(), hasLength(2048));
      fixture.drop('bad', [_record('partial'), _record('$largest界')]).setLastModifiedSync(DateTime.utc(2018));
      fixture.drop('good', [_record(largest)]);
      final report = await fixture.inbox.runOnce(requireStable: false);
      expect(report.quarantined.single.error, contains('line 3: evidence locator exceeds 2048 bytes'));
      expect(report.processed, ['good.evidence.jsonl']);
      final locator = EvidenceLocator('git:dartclaw', largest).toString();
      final exact = await EvidenceStore(fixture.backend).recordByLocator(locator);
      expect(exact?.locator.toString(), locator);
      expect((await fixture.rows()).single['external_id'], largest);
    });
  });

  test('a scheduled snapshot stores attributed evidence and produces no synthesized knowledge', () async {
    await _withInbox((fixture) async {
      fixture.drop('repo-log', [
        _record('signed', domains: [' Eng ', 'eng']),
        _record('reviewed', domains: ['sales']),
        _record('shipped'),
      ]);
      final result = await fixture.inbox.scheduledJob().onExecute!();

      expect(result, contains('processed=1 skipped=0 quarantined=0'));
      expect(
        result,
        contains(
          'evidence: repo-log.evidence.jsonl source=git:dartclaw mode=snapshot '
          'inserted=3 updated=0 unchanged=0 restored=0 tombstoned=0',
        ),
      );
      final rows = await fixture.rows();
      expect(rows.map((row) => row['external_id']), ['reviewed', 'shipped', 'signed']);
      expect(rows.map((row) => row['source']).toSet(), {'git:dartclaw'});
      expect(rows.map((row) => row['domains']), ['sales', '', 'eng']);
      for (final row in rows) {
        expect(row['title'], 'Change ${row['external_id']}');
        expect(row['body'], 'Recorded body for ${row['external_id']}.');
        expect(row['url'], 'https://example.test/dartclaw/commit/${row['external_id']}');
        expect(row['author'], 'Kim Example');
        expect(row['created_at'], '2026-11-01T10:00:00.000Z');
        expect(row['metadata'], '{"tool":"git"}');
        expect(row['content_hash'], matches(RegExp(r'^[0-9a-f]{64}$')));
        expect(row['tombstoned_at'], isNull);
      }
      expect(fixture.file('processed', 'repo-log').existsSync(), isTrue);
      expect(fixture.file('inbox', 'repo-log').existsSync(), isFalse);
      expect(fixture.turns.startedTurns, isEmpty);
      expect(fixture.memoryObservations, isEmpty);
      expect(await fixture.backend.query('SELECT * FROM kg_facts'), isEmpty);
      expect(Directory(p.join(fixture.workspace.path, 'wiki')).existsSync(), isFalse);
    });
  });

  test('the documented shell feed ingests incremental commit snapshots without a model turn', () async {
    await _withInbox((fixture) async {
      final dataDir = fixture.workspace.parent;
      final recipe = await ShellEvidenceRecipe.load(dataDir);
      final repository = await createEvidenceRepo(dataDir);
      final commits = <String, (String, String)>{};
      for (final (message, day) in [('Initial README', 10), ('Document setup', 11), ('Refine examples', 12)]) {
        final sha = await commitEvidence(repository, message, at: '2026-11-${day}T12:34:56+02:00');
        commits[sha] = (message, '2026-11-${day}T10:34:56.000Z');
      }
      final job = recipe.compose(repository, dataDir.path);

      await job.onExecute!();
      final first = await fixture.inbox.runOnce(requireStable: false);

      expect(first.processed, ['repo-log.evidence.jsonl']);
      expect(first.summary, contains('inserted=3 updated=0 unchanged=0 restored=0 tombstoned=0'));
      expect(fixture.file('processed', 'repo-log').existsSync(), isTrue);
      expect(fixture.file('inbox', 'repo-log').existsSync(), isFalse);
      final rows = await fixture.rows();
      expect(rows.map((row) => row['external_id']), unorderedEquals(commits.keys));
      for (final row in rows) {
        final (message, instant) = commits[row['external_id']]!;
        expect(row['source'], 'git:dartclaw');
        expect(row['title'], message);
        expect(row['body'], message);
        expect(row['url'], 'https://github.com/DartClaw/dartclaw/commit/${row['external_id']}');
        expect(row['author'], 'Kim Example');
        expect(row['created_at'], instant);
        expect(row['domains'], 'eng');
        expect(row['tombstoned_at'], isNull);
      }

      final fourth = await commitEvidence(repository, 'Extend examples', at: '2026-11-13T12:34:56+02:00');
      await job.onExecute!();
      final second = await fixture.inbox.runOnce(requireStable: false);

      expect(second.processed, ['repo-log.evidence.jsonl']);
      expect(second.summary, contains('inserted=1 updated=0 unchanged=3 restored=0 tombstoned=0'));
      final updated = await fixture.rows();
      expect(updated.map((row) => row['external_id']), unorderedEquals([...commits.keys, fourth]));
      expect(updated.map((row) => row['tombstoned_at']), everyElement(isNull));
      expect(fixture.turns.startedTurns, isEmpty);
    });
  });

  test('snapshot drops apply in modification order instead of file name order', () async {
    await _withInbox((fixture) async {
      fixture.drop('z-old', [_record('a')]).setLastModifiedSync(DateTime.utc(2026, 10, 1));
      fixture.drop('a-new', [_record('b')]).setLastModifiedSync(DateTime.utc(2026, 10, 2));

      final report = await fixture.inbox.runOnce(requireStable: false);

      expect(report.processed, ['z-old.evidence.jsonl', 'a-new.evidence.jsonl']);
      final rows = await fixture.rows();
      expect(rows.map((row) => row['external_id']), ['a', 'b']);
      expect(rows[0]['tombstoned_at'], isA<String>());
      expect(rows[1]['tombstoned_at'], isNull);
      expect(report.summary, contains('a-new.evidence.jsonl source=git:dartclaw mode=snapshot inserted=1'));
      expect(report.summary, endsWith('tombstoned=1'));
    });
  });

  test('a replacement published during a database write stays in the inbox for the next run', () async {
    await _withInbox((fixture) async {
      final file = fixture.drop('repo-log', [_record('first')]);
      final original = file.readAsStringSync();
      final replacement = [_header, jsonEncode(_record('second'))].join('\n');
      final racing = _BeforeTransaction(fixture.backend, () => secureWriteFile(file, replacement));

      final first = await fixture.service(EvidenceStore(racing)).runOnce(requireStable: false);

      expect(first.processed, ['repo-log.evidence.jsonl']);
      expect(fixture.file('processed', 'repo-log').readAsStringSync(), original);
      expect(file.readAsStringSync(), replacement);
      expect((await fixture.rows()).single['external_id'], 'first');

      final next = await fixture.inbox.runOnce(requireStable: false);

      expect(next.processed, ['repo-log.evidence.jsonl']);
      expect(file.existsSync(), isFalse);
      expect(fixture.file('processed', 'repo-log').readAsStringSync(), original);
      expect(
        Directory(p.join(fixture.workspace.path, 'processed')).listSync().map((e) => File(e.path).readAsStringSync()),
        unorderedEquals([original, replacement]),
        reason: 'every accepted original stays in the archive',
      );
      final rows = await fixture.rows();
      expect(rows.map((row) => row['external_id']), ['first', 'second']);
      expect(rows.first['tombstoned_at'], isA<String>());
      expect(rows.last['tombstoned_at'], isNull);
    });
  });

  test('a retry applies a claimed drop, its same-name replacement and later snapshots in time order', () async {
    await _withInbox((fixture) async {
      final file = fixture.drop('repo-log', [_record('first')])..setLastModifiedSync(DateTime.utc(2026, 10, 1));
      final replacement = [_header, jsonEncode(_record('second'))].join('\n');
      final racing = _BeforeTransaction(fixture.backend, () async {
        await secureWriteFile(file, replacement);
        file.setLastModifiedSync(DateTime.utc(2026, 10, 2));
        throw StateError('storage unavailable');
      });

      final failure = await fixture.service(EvidenceStore(racing)).runOnce(requireStable: false);

      expect(failure.skipped.single.reason, contains('storage unavailable'));
      expect(file.readAsStringSync(), replacement);
      expect(await fixture.rows(), isEmpty);
      fixture.drop('final', [_record('third')]).setLastModifiedSync(DateTime.utc(2026, 10, 3));

      final retry = await fixture.inbox.runOnce(requireStable: false);

      expect(retry.processed, ['repo-log.evidence.jsonl', 'repo-log.evidence.jsonl', 'final.evidence.jsonl']);
      expect(retry.skipped, isEmpty);
      final rows = await fixture.rows();
      expect(rows.where((row) => row['tombstoned_at'] == null).map((row) => row['external_id']), ['third']);
      expect(rows.map((row) => row['external_id']), ['first', 'second', 'third']);
    });
  });

  test('a malformed line preserves the previous snapshot and moves the file to quarantine', () async {
    await _withInbox((fixture) async {
      fixture.drop('prior', [_record('first'), _record('second')]);
      await fixture.inbox.runOnce(requireStable: false);
      final before = await fixture.rows();
      fixture.file('inbox', 'bad').writeAsStringSync('$_header\n${jsonEncode(_record('new'))}\n{broken}');

      final report = await fixture.inbox.runOnce(requireStable: false);

      expect(report.quarantined.single.file, 'bad.evidence.jsonl');
      expect(report.quarantined.single.error, 'line 3: invalid JSON');
      expect(report.quarantined.single.attempts, 1);
      expect(report.processed, isEmpty);
      expect(await fixture.rows(), before);
      expect(fixture.file('quarantine', 'bad').existsSync(), isTrue);
      expect(File('${fixture.file('quarantine', 'bad').path}.error.json').existsSync(), isTrue);
    });
  });

  test('the 16 MiB evidence cap applies independently of the 1 MiB inbox limit', () async {
    await _withInbox((fixture) async {
      const bodyBytes = 2 * 1024 * 1024;
      fixture.drop('large', [
        {..._record('large'), 'body': 'x' * bodyBytes},
      ]);
      final oversized = fixture.file('inbox', 'oversized').openSync(mode: FileMode.write);
      oversized
        ..truncateSync(defaultProcessOutputLimitBytes + 1)
        ..closeSync();

      final report = await fixture.inbox.runOnce(requireStable: false);

      expect(report.processed, ['large.evidence.jsonl']);
      expect(report.quarantined.single.file, 'oversized.evidence.jsonl');
      expect(
        report.quarantined.single.error,
        contains('${defaultProcessOutputLimitBytes + 1} > $defaultProcessOutputLimitBytes bytes'),
      );
      expect(await fixture.backend.query('SELECT external_id, octet_length(body) AS bytes FROM evidence_records'), [
        {'external_id': 'large', 'bytes': bodyBytes},
      ]);
      expect(fixture.turns.startedTurns, isEmpty);
    });
  });

  test('each record stores only its own labels', () async {
    await _withInbox((fixture) async {
      fixture.drop('labelled', [
        _record('a', domains: [' Eng ', 'eng']),
        _record('b', domains: ['sales']),
        _record('c', domains: []),
        _record('d'),
      ]);

      expect((await fixture.inbox.runOnce(requireStable: false)).processed, ['labelled.evidence.jsonl']);
      expect((await fixture.rows()).map((row) => row['domains']), ['eng', 'sales', '', '']);
    });
  });

  test('one thousand source records ingest in under one minute without vectors', () async {
    await _withInbox((fixture) async {
      fixture.drop('large-snapshot', [for (var index = 0; index < 1000; index++) _record('item-$index')]);
      final stopwatch = Stopwatch()..start();

      final report = await fixture.inbox.runOnce(requireStable: false);

      stopwatch.stop();
      expect(report.summary, contains('inserted=1000'));
      expect(
        (await fixture.backend.query('SELECT count(*) AS count FROM evidence_records WHERE tombstoned_at IS NULL'))
            .single,
        {'count': 1000},
      );
      expect(stopwatch.elapsed, lessThan(const Duration(minutes: 1)));
      print('1,000 evidence records ingested in ${stopwatch.elapsedMilliseconds} ms');
    });
  });
}

const _header = '{"source":"git:dartclaw","mode":"snapshot"}';

Map<String, Object?> _record(String id, {List<String>? domains}) => {
  'external_id': id,
  'title': 'Change $id',
  'body': 'Recorded body for $id.',
  'url': 'https://example.test/dartclaw/commit/$id',
  'author': 'Kim Example',
  'created_at': '2026-11-01T11:00:00+01:00',
  'metadata': {'tool': 'git'},
  'domains': ?domains,
};

Future<void> _withInbox(Future<void> Function(_InboxFixture) body) async {
  await withPostgresBackend((backend, _) async {
    final dataDir = Directory.systemTemp.createTempSync('knowledge_inbox_evidence_');
    final workspace = Directory(DartclawConfig.workspaceDirFor(dataDir.path));
    try {
      Directory(p.join(workspace.path, 'inbox')).createSync(recursive: true);
      await body(_InboxFixture(workspace, backend));
    } finally {
      dataDir.deleteSync(recursive: true);
    }
  });
}

final class _InboxFixture {
  new(this.workspace, this.backend) {
    inbox = service(EvidenceStore(backend));
  }

  KnowledgeInboxService service(EvidenceStore evidence) {
    return KnowledgeInboxService(
      workspaceDir: workspace.path,
      wiki: WikiPageStore(workspaceDir: workspace.path),
      turns: turns,
      sessions: SessionService(baseDir: p.join(workspace.path, 'sessions')),
      kg: TemporalKnowledgeGraphService(backend),
      evidence: evidence,
      imports: KnowledgeImports(
        backend,
        MemoryCorpusService(workspaceDir: workspace.path),
        WikiPageStore(workspaceDir: workspace.path),
      ),
      defaultDomains: DomainLabels.parse(['inbox-only'], field: 'knowledge.inbox.domains'),
      onMemoryObserve: (arguments, _) async {
        memoryObservations.add(arguments);
        return const {};
      },
      stabilityWindow: Duration.zero,
    );
  }

  final Directory workspace;
  final PostgresBackend backend;
  final turns = FakeTurnManager();
  final memoryObservations = <Map<String, dynamic>>[];
  late final KnowledgeInboxService inbox;

  File file(String folder, String name) => File(p.join(workspace.path, folder, '$name.evidence.jsonl'));

  File drop(String name, List<Map<String, Object?>> records) =>
      file('inbox', name)..writeAsStringSync([_header, ...records.map(jsonEncode)].join('\n'));

  Future<List<Map<String, Object?>>> rows() => backend.query("""
    SELECT source, external_id, title, body, url, author, created_at,
           array_to_string(domains, ',') AS domains, metadata, content_hash, tombstoned_at
    FROM evidence_records ORDER BY external_id
    """);
}

final class _BeforeTransaction(
  final DatabaseBackend backend,
  final Future<void> Function() before, {
  final List<String>? observe,
}) implements DatabaseBackend {
  @override
  Future<T> transaction<T>(Future<T> Function(DatabaseBackend tx) body) async {
    await before();
    return backend.transaction((tx) => body(observe == null ? tx : _BeforeTransaction(tx, before, observe: observe)));
  }

  @override
  Future<List<Map<String, Object?>>> query(String sql, [List<Object?> args = const []]) async {
    final rows = await backend.query(sql, args);
    if (sql.contains('FROM evidence_records')) observe?.addAll(rows.map((row) => row['external_id'] as String));
    return rows;
  }

  @override
  Future<int> execute(String sql, [List<Object?> args = const []]) => backend.execute(sql, args);

  @override
  Future<DatabaseStatement> prepare(String sql) => backend.prepare(sql);

  @override
  Future<void> close() => backend.close();
}
