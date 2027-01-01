import 'dart:convert';
import 'dart:io';
import 'dart:math' show max, min;

import 'package:crypto/crypto.dart';
import 'package:dartclaw_core/dartclaw_core.dart'
    show EvidenceDrop, KvService, defaultProcessOutputLimitBytes, secureWriteFile;
import 'package:logging/logging.dart';

import 'slack_config.dart';
import 'slack_web_api_client.dart';

/// Publishes attributed Slack evidence to the inbox before storing each cursor.
final class SlackHistoryFeed {
  /// The scheduler's reserved name for the enabled feed.
  static const jobId = 'slack-history-feed';

  /// Creates a feed for an admitted Slack [config].
  new({
    required SlackWebApiClient api,
    required KvService kv,
    required Directory inbox,
    required SlackConfig config,
    DateTime Function()? now,
  }) : _api = api,
       _kv = kv,
       _inbox = inbox,
       _config = config,
       _now = now ?? DateTime.now;

  static final _log = Logger('SlackHistoryFeed');
  static const _window = Duration(days: 14);
  static final _slackTimestamp = RegExp(r'^\d+\.\d{6}$');
  static final _errorCode = RegExp(r'^[a-z0-9_]{1,64}$');

  final SlackWebApiClient _api;
  final KvService _kv;
  final Directory _inbox;
  final SlackConfig _config;
  final DateTime Function() _now;

  /// Publishes each configured channel independently and returns a log-safe summary.
  ///
  /// Throws [SlackApiException] before reading any channel if authentication fails
  /// or Slack does not report a workspace URL.
  Future<String> runOnce() async {
    final identity = await _api.authTest();
    final workspace = _api.workspaceUrl;
    if (workspace == null) throw const SlackApiException('Slack API auth.test returned no workspace URL');
    // Slack's history pages are not a snapshot of thread activity.
    final windowEnd = _now().microsecondsSinceEpoch;
    final results = <String>[];
    for (final channel in _config.historyFeed.channels) {
      final id = channel.id;
      if (!slackChannelIdPattern.hasMatch(id)) {
        throw const FormatException('Slack history feed requires admitted channel IDs');
      }
      try {
        results.add(await _readChannel(id, workspace, identity.userId, windowEnd));
      } on SlackApiException catch (error) {
        final code = error.errorCode;
        results.add(_skip(id, code != null && _errorCode.hasMatch(code) ? code : 'slack_api_error'));
      } on FormatException {
        results.add(_skip(id, 'invalid_evidence'));
      } on FileSystemException {
        results.add(_skip(id, 'cursor_read_failed'));
      }
    }
    return 'slack history feed: ${results.join('; ')}';
  }

  static String _skip(String id, String reason) {
    _log.warning('Slack history feed: $id skipped=$reason');
    return '$id skipped=$reason';
  }

  Future<String> _readChannel(String id, Uri workspace, String botUser, int windowEnd) async {
    final key = 'slack_history_cursor:$id';
    final saved = await _kv.get(key);
    final hosted = _kv.backend != null;
    if ((hosted ? await _kv.get('pending:$key') : null) case final pending?) {
      final name = (jsonDecode(pending) as List)[3] as String;
      final staging = Directory.fromUri(_inbox.uri.resolve('.evidence-processing/'));
      if (File.fromUri(_inbox.uri.resolve(name)).existsSync() ||
          staging.existsSync() &&
              staging
                  .listSync(followLinks: false)
                  .whereType<Directory>()
                  .any((dir) => File.fromUri(dir.uri.resolve(name)).existsSync())) {
        return _skip(id, 'awaiting_ingestion');
      }
    }
    final previous = saved == null ? windowEnd - _window.inMicroseconds : _timestamp(saved);
    final oldest = previous - _window.inMicroseconds;
    final domains = _config.feedLabelsFor(id).values;
    final header = jsonEncode({'source': 'slack:$id', 'mode': 'append'});
    final records = <int, String>{};
    final threads = <int>{};
    var bytes = header.length + 1;
    var newest = previous;

    Future<void> record(Map<String, dynamic> message, int timestamp, {int? parent}) async {
      if (timestamp <= previous || timestamp > newest || timestamp == parent || records.containsKey(timestamp)) return;
      final subtype = message['subtype'];
      final user = message['user'];
      final text = message['text'];
      if (message['bot_id'] != null ||
          user is! String ||
          user.isEmpty ||
          user == botUser ||
          text is! String ||
          text.trim().isEmpty ||
          (subtype != null && subtype != 'thread_broadcast' && subtype != 'file_share')) {
        return;
      }

      final ts = _wireTimestamp(timestamp);
      final parentTs = parent == null ? null : _wireTimestamp(parent);
      final url = workspace
          .resolve('/archives/$id/p${ts.replaceFirst('.', '')}')
          .replace(queryParameters: parentTs == null ? null : {'thread_ts': parentTs, 'cid': id});
      final author = await _api.displayName(user);
      final instant = DateTime.fromMicrosecondsSinceEpoch(timestamp, isUtc: true);
      final line = jsonEncode({
        'external_id': ts,
        'body': text,
        'url': url.toString(),
        'author': author,
        'created_at': instant.toIso8601String(),
        if (domains.isNotEmpty) 'domains': domains,
        'metadata': {'channel': id, 'ts': ts, 'thread_ts': ?parentTs},
      });
      bytes += utf8.encode(line).length + 1;
      if (bytes > defaultProcessOutputLimitBytes) {
        throw const SlackApiException('Slack history drop exceeds the inbox size limit', errorCode: 'drop_too_large');
      }
      records[timestamp] = line;
    }

    await for (final message in _pages(
      (cursor) => _api.conversationsHistory(
        channel: id,
        oldest: _wireTimestamp(oldest),
        latest: _wireTimestamp(windowEnd),
        cursor: cursor,
      ),
    )) {
      final timestamp = _timestamp(message['ts']);
      if (timestamp < oldest || timestamp > windowEnd) continue;
      final latest = message['latest_reply'];
      final latestReply = latest == null ? timestamp : min(_timestamp(latest), windowEnd);
      newest = max(newest, max(timestamp, latestReply));
      if (latestReply > previous && latestReply > timestamp) threads.add(timestamp);

      final thread = message['thread_ts'];
      final parent = thread == null ? null : _timestamp(thread);
      await record(message, timestamp, parent: parent == timestamp ? null : parent);
    }
    if (newest == previous) return '$id records=0';

    final cursor = _wireTimestamp(newest);
    for (final thread in threads) {
      await for (final message in _pages(
        (pageCursor) => _api.conversationsRepliesPage(
          channel: id,
          threadTs: _wireTimestamp(thread),
          oldest: _wireTimestamp(previous),
          latest: cursor,
          cursor: pageCursor,
        ),
      )) {
        await record(message, _timestamp(message['ts']), parent: thread);
      }
    }

    final name = 'slack-$id-${cursor.replaceFirst('.', '')}${EvidenceDrop.suffix}';
    if (records.isNotEmpty) {
      final order = records.keys.toList()..sort();
      final contents = [header, for (final timestamp in order) records[timestamp]!, ''].join('\n');
      EvidenceDrop.parse(contents);
      try {
        final folder = await _inbox.create(recursive: true);
        if (hosted) {
          await _kv.set(
            'pending:$key',
            jsonEncode([saved, cursor, sha256.convert(utf8.encode(contents)).toString(), name]),
          );
        }
        await secureWriteFile(File.fromUri(folder.uri.resolve(name)), contents);
      } on FileSystemException {
        if (hosted) await _kv.delete('pending:$key');
        return _skip(id, 'drop_write_failed');
      }
    }

    if (hosted && records.isNotEmpty) return '$id records=${records.length} drop=$name';
    try {
      await _kv.set(key, cursor);
    } on FileSystemException {
      return _skip(id, 'cursor_write_failed');
    } on StateError {
      return _skip(id, 'cursor_write_failed');
    }
    return records.isEmpty ? '$id records=0' : '$id records=${records.length} drop=$name';
  }

  static Stream<Map<String, dynamic>> _pages(Future<SlackMessagePage> Function(String?) fetch) async* {
    final seen = <String>{};
    String? cursor;
    do {
      final page = await fetch(cursor);
      for (final message in page.messages) {
        yield message;
      }
      cursor = page.nextCursor;
      if (cursor != null && !seen.add(cursor)) {
        throw const SlackApiException('Slack repeated a paging cursor', errorCode: 'invalid_cursor');
      }
    } while (cursor != null);
  }

  static int _timestamp(Object? value) {
    final micros = value is String && _slackTimestamp.hasMatch(value)
        ? int.tryParse(value.replaceFirst('.', ''))
        : null;
    if (micros == null || micros > 8640000000000000000) throw const FormatException('Invalid Slack timestamp');
    return micros;
  }

  static String _wireTimestamp(int microseconds) =>
      '${microseconds ~/ 1000000}.${(microseconds % 1000000).toString().padLeft(6, '0')}';
}
