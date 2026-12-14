@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DartclawConfig;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show KnowledgeInboxService, WikiPageStore;
import 'package:dartclaw_slack/dartclaw_slack.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeTurnManager;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../../dartclaw_core/test/storage/postgres_live_support.dart';

const _parent = '1732190400.000100';
const _replyOne = '1732190401.000200';
const _replyTwo = '1732190402.000300';
const _replyThree = '1732190403.000400';
const _key = 'slack_history_cursor:C0ENG';

void main() {
  test('Slack history and replies survive inbox ingestion, restart and cursor replay', () async {
    await withPostgresBackend((backend, _) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      final data = await Directory.systemTemp.createTemp('slack_history_postgres_');
      final kvFile = File(p.join(data.path, 'kv.json'));
      final workspace = DartclawConfig.workspaceDirFor(data.path);
      final inboxDir = Directory(p.join(workspace, 'inbox'));
      final turns = FakeTurnManager();
      var latest = _replyTwo;
      addTearDown(() => data.delete(recursive: true));

      final inbox = KnowledgeInboxService(
        workspaceDir: workspace,
        wiki: WikiPageStore(workspaceDir: workspace),
        turns: turns,
        sessions: SessionService(baseDir: p.join(workspace, 'sessions')),
        kg: TemporalKnowledgeGraphService(backend),
        evidence: EvidenceStore(backend),
        onMemoryObserve: (_, _) async => throw StateError('Evidence must not start memory observation'),
        stabilityWindow: Duration.zero,
      );
      final config = SlackConfig.fromYaml({
        'enabled': true,
        'group_allowlist': [
          {
            'id': 'C0ENG',
            'domains': ['eng'],
          },
        ],
        'history_feed': {
          'enabled': true,
          'channels': ['C0ENG'],
        },
      }, []);

      Future<String> fire({String? seed}) async {
        final kv = KvService(filePath: kvFile.path);
        final api = SlackWebApiClient(
          botToken: 'fixture-token',
          httpClient: MockClient((request) async {
            final method = request.url.path.split('/').last;
            final data = switch (method) {
              'auth.test' => {'user_id': 'UBOT', 'url': 'https://acme.slack.com/'},
              'conversations.history' => {
                'messages': [
                  _message(_parent, 'Launch thread', 'UANA', {'latest_reply': latest}),
                  _message(_replyTwo, 'Second reply', 'UBOB', {'subtype': 'thread_broadcast', 'thread_ts': _parent}),
                ],
              },
              'conversations.replies' => {
                'messages': [
                  _message(_parent, 'Launch thread', 'UANA'),
                  _message(_replyOne, 'First reply', 'UBOB'),
                  _message(_replyTwo, 'Second reply', 'UBOB'),
                  if (latest == _replyThree) _message(_replyThree, 'Third reply', 'UBOB'),
                ],
              },
              'users.info' => {
                'user': {'real_name': request.bodyFields['user'] == 'UANA' ? 'Ana' : 'Bob'},
              },
              _ => throw StateError('Unexpected Slack method $method'),
            };
            return http.Response(
              jsonEncode({'ok': true, ...data}),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }),
        );
        try {
          if (seed != null) await kv.set(_key, seed);
          return await SlackHistoryFeed(
            api: api,
            kv: kv,
            inbox: inboxDir,
            config: config,
            now: () => DateTime.utc(2024, 11, 21, 13),
          ).runOnce();
        } finally {
          api.close();
          await kv.dispose();
        }
      }

      const firstDrop = 'slack-C0ENG-1732190402000300.evidence.jsonl';
      expect(await fire(seed: '1732190390.000000'), 'slack history feed: C0ENG records=3 drop=$firstDrop');
      final drop = EvidenceDrop.parse(await File(p.join(inboxDir.path, firstDrop)).readAsString());
      expect(drop.source, 'slack:C0ENG');
      expect(drop.mode, EvidenceDropMode.append);
      expect(drop.records.map((record) => record.externalId), [_parent, _replyOne, _replyTwo]);

      final first = await inbox.runOnce(requireStable: false);
      expect(first.processed, [firstDrop]);
      expect(first.summary, contains('inserted=3 updated=0 unchanged=0 restored=0 tombstoned=0'));
      expect(await File(p.join(workspace, 'processed', firstDrop)).exists(), isTrue);

      Future<List<Map<String, Object?>>> rows() => backend.query("""
        SELECT external_id, source, body, url, author, created_at,
               array_to_string(domains, ',') AS domains, tombstoned_at
        FROM evidence_records ORDER BY external_id
        """);
      expect(await rows(), [
        _row(_parent, 'Launch thread', 'Ana', '2024-11-21T12:00:00.000100Z'),
        _row(_replyOne, 'First reply', 'Bob', '2024-11-21T12:00:01.000200Z', isReply: true),
        _row(_replyTwo, 'Second reply', 'Bob', '2024-11-21T12:00:02.000300Z', isReply: true),
      ]);

      expect(await fire(), 'slack history feed: C0ENG records=0');
      expect((await inboxDir.list().toList()).whereType<File>(), isEmpty);

      final savedCursor = await kvFile.readAsString();
      latest = _replyThree;
      const nextDrop = 'slack-C0ENG-1732190403000400.evidence.jsonl';
      expect(await fire(), 'slack history feed: C0ENG records=1 drop=$nextDrop');
      final second = await inbox.runOnce(requireStable: false);
      expect(second.processed, [nextDrop]);
      expect(second.summary, contains('inserted=1 updated=0 unchanged=0 restored=0 tombstoned=0'));

      // Recover the pre-publication cursor while retaining the evidence that made it to PostgreSQL.
      await secureWriteFile(kvFile, savedCursor);
      expect(await fire(), 'slack history feed: C0ENG records=1 drop=$nextDrop');
      final replay = await inbox.runOnce(requireStable: false);
      expect(replay.processed, [nextDrop]);
      expect(replay.summary, contains('inserted=0 updated=0 unchanged=1 restored=0 tombstoned=0'));
      final finalRows = await rows();
      expect(finalRows.map((row) => row['external_id']), [_parent, _replyOne, _replyTwo, _replyThree]);
      expect(finalRows.last, _row(_replyThree, 'Third reply', 'Bob', '2024-11-21T12:00:03.000400Z', isReply: true));
      expect(finalRows.map((row) => row['tombstoned_at']), everyElement(isNull));
      expect(turns.startedTurns, isEmpty);
      expect(await backend.query('SELECT * FROM kg_facts'), isEmpty);
    });
  });
}

Map<String, Object?> _message(String ts, String text, String user, [Map<String, Object?> extra = const {}]) => {
  'ts': ts,
  'text': text,
  'user': user,
  ...extra,
};

Map<String, Object?> _row(String ts, String body, String author, String instant, {bool isReply = false}) => {
  'external_id': ts,
  'source': 'slack:C0ENG',
  'body': body,
  'url':
      'https://acme.slack.com/archives/C0ENG/p${ts.replaceFirst('.', '')}'
      '${isReply ? '?thread_ts=$_parent&cid=C0ENG' : ''}',
  'author': author,
  'created_at': instant,
  'domains': 'eng',
  'tombstoned_at': null,
};
