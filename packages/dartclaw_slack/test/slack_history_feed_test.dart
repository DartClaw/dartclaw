import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' show KvService;
import 'package:dartclaw_slack/dartclaw_slack.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:logging/logging.dart';
import 'package:test/test.dart';

const _parent = '1732190400.000100';
const _replyOne = '1732190401.000200';
const _replyTwo = '1732190402.000300';
const _historyKey = 'slack_history_cursor:C0ENG';

void main() {
  late Directory data;
  late Directory inbox;
  late KvService kv;
  late List<Duration> sleeps;
  late List<http.Request> requests;

  setUp(() async {
    data = await Directory.systemTemp.createTemp('slack_history_feed_');
    inbox = Directory.fromUri(data.uri.resolve('inbox/'));
    kv = KvService(filePath: data.uri.resolve('kv.json').toFilePath());
    sleeps = [];
    requests = [];
    addTearDown(() async {
      await kv.dispose();
      await data.delete(recursive: true);
    });
  });

  SlackHistoryFeed feed({
    Future<http.Response> Function(http.Request)? override,
    SlackConfig? config,
    KvService? cursors,
    DateTime Function()? now,
  }) {
    final api = SlackWebApiClient(
      botToken: 'fixture-token',
      httpClient: MockClient((request) async {
        requests.add(request);
        return override == null ? _threadApi(request) : override(request);
      }),
      delay: (duration) async => sleeps.add(duration),
    );
    addTearDown(api.close);
    return SlackHistoryFeed(
      api: api,
      kv: cursors ?? kv,
      inbox: inbox,
      config: config ?? _config(),
      now: now ?? () => DateTime.fromMillisecondsSinceEpoch(1732190500000, isUtc: true),
    );
  }

  Iterable<FileSystemEntity> files() => inbox.existsSync() ? inbox.listSync() : const [];

  List<Map<String, dynamic>> records(FileSystemEntity item) =>
      File(item.path).readAsLinesSync().map((line) => jsonDecode(line) as Map<String, dynamic>).toList();

  test('a paged Slack thread produces three attributed rows, then resumes idle from the cursor', () async {
    await kv.set(_historyKey, '1732190390.000000');
    final initial = feed();

    const name = 'slack-C0ENG-1732190402000300.evidence.jsonl';
    expect(await initial.runOnce(), 'slack history feed: C0ENG records=3 drop=$name');
    final file = files().single;
    expect(file.uri.pathSegments.last, name);
    expect(records(file), [
      {'source': 'slack:C0ENG', 'mode': 'append'},
      _record(_parent, 'Parent message', 'Ana', '2024-11-21T12:00:00.000100Z'),
      _record(_replyOne, 'First reply', 'Bob', '2024-11-21T12:00:01.000200Z', parent: _parent),
      _record(_replyTwo, 'Second reply', 'Bob', '2024-11-21T12:00:02.000300Z', parent: _parent),
    ]);
    expect(await kv.get(_historyKey), _replyTwo);
    expect(
      requests
          .where((request) => request.url.path.endsWith('conversations.replies'))
          .map((request) => request.bodyFields['cursor']),
      [null, 'second'],
    );
    expect(requests.where((request) => request.url.path.endsWith('users.info')), hasLength(2));

    final reopened = KvService(filePath: kv.filePath);
    addTearDown(reopened.dispose);
    final restarted = feed(cursors: reopened);
    expect(await restarted.runOnce(), 'slack history feed: C0ENG records=0');
    expect(files().single.path, file.path);
  });

  test('includes recent human activity, excludes old and bot records, and deduplicates broadcast replies', () async {
    const oldThread = '1731931200.000100';
    const tooOldThread = '1730462400.000100';
    const broadcast = '1732190403.000400';
    await kv.set(_historyKey, '1732190390.000000');
    final service = feed(
      override: (request) async {
        if (request.url.path.endsWith('conversations.history')) {
          return _ok({
            'messages': [
              _message(_parent, 'Parent message'),
              _message(
                '1732190388.000100',
                'Edited older message',
                fields: {
                  'edited': {'ts': _replyOne},
                },
              ),
              _message(oldThread, 'Old parent', fields: {'latest_reply': _replyOne}),
              _message(tooOldThread, 'Too old parent', fields: {'latest_reply': _replyTwo}),
              _message(
                broadcast,
                'Broadcast reply',
                user: 'UBOB',
                fields: {'subtype': 'thread_broadcast', 'thread_ts': oldThread},
              ),
              _message('1732190404.000100', 'Self bot', user: 'USELF'),
              _message('1732190404.000200', 'Another app', fields: {'bot_id': 'BOTHER'}),
              _message('1732190404.000300', 'Joined', fields: {'subtype': 'channel_join'}),
              _message('1732190404.000400', '  ', fields: {'subtype': 'file_share'}),
            ],
          });
        }
        if (request.url.path.endsWith('conversations.replies')) {
          expect(request.bodyFields['ts'], oldThread);
          return _ok({
            'messages': [
              _message(oldThread, 'Old parent'),
              _message(_replyOne, 'New reply to old thread', user: 'UBOB'),
              _message(broadcast, 'Broadcast reply', user: 'UBOB'),
            ],
          });
        }
        return _threadApi(request);
      },
    );

    await service.runOnce();
    final drop = records(files().single);
    expect(drop.first, {'source': 'slack:C0ENG', 'mode': 'append'});
    expect(drop.skip(1).map((row) => row['external_id']), [_parent, _replyOne, broadcast]);
    expect(drop.last['metadata'], {'channel': 'C0ENG', 'ts': broadcast, 'thread_ts': oldThread});
    expect(await kv.get(_historyKey), '1732190404.000400');
  });

  test('replies posted while paging history stay eligible for the next run', () async {
    const racedReply = '1732190403.000400';
    const laterReply = '1732190404.000500';
    var firstRun = true;
    await kv.set(_historyKey, '1732190390.000000');
    final service = feed(
      now: () => DateTime.fromMicrosecondsSinceEpoch(firstRun ? 1732190402000300 : 1732190405000000, isUtc: true),
      override: (request) async {
        if (request.url.path.endsWith('conversations.history')) {
          if (request.bodyFields['cursor'] == null) {
            return _ok({
              'messages': [
                _message(_replyOne, 'Newer parent', fields: {if (!firstRun) 'latest_reply': racedReply}),
              ],
              'response_metadata': {'next_cursor': 'older-page'},
            });
          }
          return _ok({
            'messages': [
              _message(_parent, 'Older parent', fields: {'latest_reply': laterReply}),
            ],
          });
        }
        if (request.url.path.endsWith('conversations.replies')) {
          final thread = request.bodyFields['ts']!;
          final reply = thread == _replyOne ? racedReply : laterReply;
          return _ok({
            'messages': [if (reply.compareTo(request.bodyFields['latest']!) <= 0) _message(reply, 'Reply to $thread')],
          });
        }
        return _threadApi(request);
      },
    );

    expect(await service.runOnce(), contains('records=2'));
    expect(await kv.get(_historyKey), _replyTwo);
    expect(records(files().single).skip(1).map((row) => row['external_id']), [_parent, _replyOne]);

    firstRun = false;
    expect(await service.runOnce(), contains('records=2'));
    expect(await kv.get(_historyKey), laterReply);
    final next = files().singleWhere((file) => file.path.endsWith('1732190404000500.evidence.jsonl'));
    expect(records(next).skip(1).map((row) => row['external_id']), [racedReply, laterReply]);
  });

  test('writes inherited and overridden labels, omitting explicit-empty and missing labels', () async {
    const ids = ['C0ENG', 'C0OPS', 'C0GEN', 'C0RND'];
    final service = feed(
      config: _config(
        entries: [
          'C0ENG',
          {
            'id': 'C0OPS',
            'domains': ['ops'],
          },
          {'id': 'C0GEN', 'domains': <String>[]},
          'C0RND',
        ],
        groups: ids.take(3),
      ),
      override: (request) async {
        if (request.url.path.endsWith('conversations.history')) {
          return _ok({
            'messages': [_message(_parent, 'Parent message')],
          });
        }
        return _threadApi(request);
      },
    );

    await service.runOnce();
    expect(files().map((file) => records(file).first['source']), unorderedEquals(ids.map((id) => 'slack:$id')));
    expect(
      {for (final file in files()) records(file).first['source']: records(file).last['domains']},
      {
        'slack:C0ENG': ['eng'],
        'slack:C0OPS': ['ops'],
        'slack:C0GEN': null,
        'slack:C0RND': null,
      },
    );
  });

  test('the first run reads only the last fourteen days and an idle run writes no new file', () async {
    final service = feed(
      now: () => DateTime.utc(2024, 11, 21, 12),
      override: (request) async {
        if (request.url.path.endsWith('conversations.history')) {
          return _ok({
            'messages': [
              _message('1730462400.000000', 'Twenty days old'),
              _message('1731326400.000000', 'Ten days old'),
              _message('1732104000.000000', 'One day old'),
            ],
          });
        }
        return _threadApi(request);
      },
    );

    await service.runOnce();
    final drop = files().single;
    expect(records(drop).skip(1).map((row) => row['body']), ['Ten days old', 'One day old']);
    expect(await kv.get(_historyKey), '1732104000.000000');
    expect(await service.runOnce(), 'slack history feed: C0ENG records=0');
    expect(files().single.path, drop.path);
  });

  group('failures', () {
    test('an incomplete Slack page without a cursor cannot advance the feed', () async {
      await kv.set(_historyKey, '1732190390.000000');
      final service = feed(
        override: (request) async {
          if (request.url.path.endsWith('conversations.history')) {
            return _ok({
              'messages': [_message(_parent, 'This is only the first page')],
              'has_more': true,
            });
          }
          return _threadApi(request);
        },
      );

      expect(await service.runOnce(), 'slack history feed: C0ENG skipped=incomplete_page');
      expect(await kv.get(_historyKey), '1732190390.000000');
      expect(files(), isEmpty);
    });

    test('history and replies honor Retry-After without losing any rows', () async {
      var historyCalls = 0;
      var replyCalls = 0;
      final service = feed(
        override: (request) async {
          if (request.url.path.endsWith('conversations.history') && historyCalls++ < 3) return _limited(7);
          if (request.url.path.endsWith('conversations.replies') && replyCalls++ == 0) return _limited(2);
          return _threadApi(request);
        },
      );

      expect(await service.runOnce(), contains('C0ENG records=3'));
      expect(sleeps, [
        for (final seconds in [7, 7, 7, 2]) Duration(seconds: seconds),
      ]);
      expect(records(files().single).skip(1).map((row) => row['external_id']), [_parent, _replyOne, _replyTwo]);
      expect(await kv.get(_historyKey), _replyTwo);
    });

    test('a fifth 429 leaves the cursor and inbox untouched', () async {
      await kv.set(_historyKey, _parent);
      final service = feed(
        override: (request) async =>
            request.url.path.endsWith('conversations.history') ? _limited(7) : _threadApi(request),
      );

      expect(await service.runOnce(), 'slack history feed: C0ENG skipped=ratelimited');
      expect(await kv.get(_historyKey), _parent);
      expect(files(), isEmpty);
      expect(sleeps, List.filled(4, const Duration(seconds: 7)));
    });

    test('an inaccessible channel is reported while the remaining channel is ingested', () async {
      const inaccessible = 'slack_history_cursor:C0GONE';
      await kv.set(inaccessible, _parent);
      final warnings = <LogRecord>[];
      final subscription = Logger('SlackHistoryFeed').onRecord.listen(warnings.add);
      addTearDown(subscription.cancel);
      final service = feed(
        config: _config(entries: const ['C0GONE', 'C0ENG']),
        override: (request) async => request.bodyFields['channel'] == 'C0GONE'
            ? _json({'ok': false, 'error': 'not_in_channel'})
            : _threadApi(request),
      );

      expect(
        await service.runOnce(),
        'slack history feed: C0GONE skipped=not_in_channel; C0ENG records=3 drop=slack-C0ENG-1732190402000300.evidence.jsonl',
      );
      expect(warnings.where((record) => record.level == Level.WARNING).single.message, contains('C0GONE'));
      expect(warnings.single.message, contains('not_in_channel'));
      expect(await kv.get(inaccessible), _parent);
      expect(await kv.get(_historyKey), _replyTwo);
      expect(files().single.uri.pathSegments.last, startsWith('slack-C0ENG-'));
    });

    test('a failed inbox write preserves the cursor and retries the same records', () async {
      final obstruction = await File.fromUri(data.uri.resolve('inbox')).writeAsString('not a directory');
      await kv.set(_historyKey, '1732190390.000000');
      final service = feed();

      expect(await service.runOnce(), 'slack history feed: C0ENG skipped=drop_write_failed');
      expect(await kv.get(_historyKey), '1732190390.000000');
      expect(files(), isEmpty);
      expect(data.listSync().map((entry) => entry.uri.pathSegments.last), unorderedEquals(['inbox', 'kv.json']));
      await obstruction.delete();

      expect(await service.runOnce(), contains('C0ENG records=3'));
      expect(await kv.get(_historyKey), _replyTwo);
      expect(records(files().single).skip(1).map((row) => row['external_id']), [_parent, _replyOne, _replyTwo]);
    });

    test('a refused token fails the run before reading any channel', () async {
      final service = feed(override: (_) async => _json({'ok': false, 'error': 'invalid_auth'}));

      await expectLater(
        service.runOnce(),
        throwsA(isA<SlackApiException>().having((error) => error.errorCode, 'errorCode', 'invalid_auth')),
      );
      expect(requests.single.url.path, '/api/auth.test');
      expect(files(), isEmpty);
      expect(await kv.get(_historyKey), isNull);
    });

    test('unpersistable message text refuses the channel without moving the cursor', () async {
      await kv.set(_historyKey, '1732190390.000000');
      final service = feed(
        override: (request) async {
          if (request.url.path.endsWith('conversations.history')) {
            return _ok({
              'messages': [_message(_parent, 'invalid \u0000 text')],
            });
          }
          return _threadApi(request);
        },
      );

      expect(await service.runOnce(), 'slack history feed: C0ENG skipped=invalid_evidence');
      expect(await kv.get(_historyKey), '1732190390.000000');
      expect(files(), isEmpty);
    });
  });

  test('preserves a leading byte-order mark and supplementary characters in Slack message text', () async {
    const text = '\uFEFFCopied text 📝';
    final service = feed(
      override: (request) async {
        if (request.url.path.endsWith('conversations.history')) {
          return _ok({
            'messages': [_message(_parent, text)],
          });
        }
        return _threadApi(request);
      },
    );

    expect(await service.runOnce(), contains('records=1'));
    expect(records(files().single).last['body'], text);
  });
}

SlackConfig _config({List<Object> entries = const ['C0ENG'], Iterable<String> groups = const ['C0ENG']}) =>
    SlackConfig.fromYaml({
      'enabled': true,
      'group_allowlist': [
        for (final id in groups)
          {
            'id': id,
            'domains': ['eng'],
          },
      ],
      'history_feed': {'enabled': true, 'channels': entries},
    }, []);

Map<String, Object?> _message(String ts, String text, {String user = 'UANA', Map<String, Object?> fields = const {}}) =>
    {'ts': ts, 'text': text, 'user': user, ...fields};

Map<String, Object?> _record(String ts, String body, String author, String createdAt, {String? parent}) => {
  'external_id': ts,
  'body': body,
  'url':
      "https://acme.slack.com/archives/C0ENG/p${ts.replaceAll('.', '')}${parent == null ? '' : '?thread_ts=$parent&cid=C0ENG'}",
  'author': author,
  'created_at': createdAt,
  'domains': ['eng'],
  'metadata': {'channel': 'C0ENG', 'ts': ts, 'thread_ts': ?parent},
};

http.Response _threadApi(http.Request request) => switch (request.url.path.split('/').last) {
  'auth.test' => _ok({'url': 'https://acme.slack.com/', 'user_id': 'USELF'}),
  'conversations.history' => _ok({
    'messages': [
      _message(_parent, 'Parent message', fields: {'latest_reply': _replyTwo}),
    ],
  }),
  'conversations.replies' when request.bodyFields['cursor'] == 'second' => _ok({
    'messages': [
      if (request.bodyFields['latest'] != _replyTwo || request.bodyFields['inclusive'] == 'true')
        _message(_replyTwo, 'Second reply', user: 'UBOB'),
    ],
  }),
  'conversations.replies' => _ok({
    'messages': [_message(_parent, 'Parent message'), _message(_replyOne, 'First reply', user: 'UBOB')],
    'response_metadata': {'next_cursor': 'second'},
  }),
  'users.info' => _ok({
    'user': {'real_name': request.bodyFields['user'] == 'UANA' ? 'Ana' : 'Bob'},
  }),
  final method => throw StateError('unexpected Slack API method: $method'),
};

http.Response _ok(Map<String, Object?> fields) => _json({'ok': true, ...fields});

http.Response _limited(int seconds) =>
    _json({'ok': false, 'error': 'ratelimited'}, status: 429, headers: {'retry-after': '$seconds'});

http.Response _json(Map<String, Object?> value, {int status = 200, Map<String, String> headers = const {}}) =>
    http.Response(jsonEncode(value), status, headers: {'content-type': 'application/json; charset=utf-8', ...headers});
