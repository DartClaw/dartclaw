import '../channel/channel.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'atomic_write.dart';
import 'postgres_conversations.dart';
import 'uuid_validation.dart';
import 'write_op.dart';

/// Receives synchronous notifications after authoritative message mutations.
abstract interface class MessageServiceObserver {
  /// Called after a message line has been durably appended.
  void onMessageAppended(Message message);

  /// Called after a session's message file has been truncated.
  void onMessagesCleared(String sessionId, List<String> messageIds);
}

/// Resolves the persistence boundary owned by the session authority.
typedef SessionRetentionResolver = Future<ConversationRetention?> Function(String sessionId);

/// Manages message persistence with cursor-based crash recovery.
class MessageService {
  static final _log = Logger('MessageService');

  final String baseDir;
  final PostgresConversations? conversations;
  static const _uuid = Uuid();
  final Map<String, _TranscriptPosition> _positions = {};
  var _nextReplayRevision = 0;
  late final BoundedWriteQueue _queue;
  final List<MessageServiceObserver> _observers = [];
  final SessionRetentionResolver? retentionForSession;
  final int maxProcessMessagesPerSession;
  final Map<String, List<Message>> _processMessages = {};

  new({
    required this.baseDir,
    this.conversations,
    MessageServiceObserver? observer,
    this.retentionForSession,
    this.maxProcessMessagesPerSession = 500,
  }) {
    if (observer != null) _observers.add(observer);
    _queue = BoundedWriteQueue(logger: _log);
  }

  /// Registers a message mutation observer once.
  void registerObserver(MessageServiceObserver observer) {
    if (_observers.contains(observer)) throw StateError('Message service observer is already registered');
    _observers.add(observer);
  }

  /// Process-local evidence for changes to a transcript's replay inputs.
  ///
  /// User appends do not change eligible history until an assistant original
  /// settles. An assistant append, unverified replacement or repair advances
  /// the revision. Clearing a transcript discards its evidence.
  ({int revision, int? previous, String? answerId}) replayRevision(String sessionId) =>
      _positions.putIfAbsent(sessionId, _TranscriptPosition.new).replayRevision ??= (
        revision: ++_nextReplayRevision,
        previous: null,
        answerId: null,
      );

  Future<Message> insertMessage({
    required String sessionId,
    required String role,
    required String content,
    String? metadata,
  }) async {
    if (!isValidUuid(sessionId)) throw ArgumentError('Invalid session ID');
    if (role.trim().isEmpty) throw ArgumentError('role must not be empty');

    if (conversations != null || await _retention(sessionId) == ConversationRetention.process) {
      return insertMessageWithIdentity(
        sessionId: sessionId,
        messageId: _uuid.v4(),
        role: role,
        content: content,
        metadata: metadata,
        createdAt: DateTime.now(),
      );
    }
    late final Message message;
    final op = WriteOp(() async {
      final file = _messagesFile(sessionId);
      if (!file.parent.existsSync()) throw StateError('Session directory does not exist: $sessionId');
      final position = _positions.putIfAbsent(sessionId, _TranscriptPosition.new);
      final cached = position.appendPosition;
      final count = cached != null && file.statSync().size == cached.bytes
          ? cached.lines
          : (await _repairTornFinalLine(file, position)).length;
      message = Message(
        cursor: count + 1,
        id: _uuid.v4(),
        sessionId: sessionId,
        role: role,
        content: content,
        metadata: metadata,
        createdAt: DateTime.now(),
      );
      await _append(file, position, message);
    });
    _queue.add(op);
    return op.completer.future.then((_) {
      _notify((observer) => observer.onMessageAppended(message));
      return message;
    });
  }

  /// Appends a message under a caller-supplied stable identity, or returns the
  /// matching durable row when recovery repeats the same write.
  Future<Message> insertMessageWithIdentity({
    required String sessionId,
    required String messageId,
    required String role,
    required String content,
    String? metadata,
    required DateTime createdAt,
    bool notifyObserver = true,
    int? expectedLifetime,
    ConversationAdmissionRecord? admission,
    List<ChannelMessage> channelInputs = const [],
    ConversationSettlementRecord? settlement,
  }) async {
    if (!isValidUuid(sessionId)) throw ArgumentError('Invalid session ID');
    if (!isValidUuid(messageId)) throw ArgumentError('Invalid message ID');
    if (role.trim().isEmpty) throw ArgumentError('role must not be empty');

    if (await _retention(sessionId) == ConversationRetention.process) {
      final entries = _processMessages.putIfAbsent(sessionId, () => []);
      for (final existing in entries) {
        if (existing.id != messageId) continue;
        if (existing.role != role || existing.content != content || existing.metadata != metadata) {
          throw MessageIdentityConflict(messageId);
        }
        return existing;
      }
      return _appendProcessMessage(
        entries,
        messageId: messageId,
        sessionId: sessionId,
        role: role,
        content: content,
        metadata: metadata,
        createdAt: createdAt,
        notifyObserver: notifyObserver,
      );
    }

    if (conversations case final store?) {
      final (:message, :inserted) = await store.append(
        sessionId: sessionId,
        messageId: messageId,
        role: role,
        content: content,
        metadata: metadata,
        createdAt: createdAt,
        expectedLifetime: expectedLifetime,
        admission: admission,
        channelInputs: channelInputs,
        settlement: settlement,
      );
      if (!inserted) return message;
      if (role == 'assistant') {
        _advanceReplayRevision(_positions.putIfAbsent(sessionId, _TranscriptPosition.new), answerId: message.id);
      }
      if (notifyObserver) publishMessage(message);
      return message;
    }
    Message? inserted;
    var appended = false;
    final op = WriteOp(() async {
      final sessionDir = Directory(p.join(baseDir, sessionId));
      if (!sessionDir.existsSync()) throw StateError('Session directory does not exist: $sessionId');
      final file = File(p.join(sessionDir.path, 'messages.ndjson'));
      final position = _positions.putIfAbsent(sessionId, _TranscriptPosition.new);
      final lines = await _repairTornFinalLine(file, position);
      for (var index = 0; index < lines.length; index++) {
        final line = lines[index].trim();
        if (line.isEmpty) continue;
        final json = jsonDecode(line) as Map<String, dynamic>;
        if (json['id'] != messageId) continue;
        json['cursor'] = index + 1;
        final existing = Message.fromJson(json);
        if (existing.sessionId != sessionId ||
            existing.role != role ||
            existing.content != content ||
            existing.metadata != metadata) {
          throw MessageIdentityConflict(messageId);
        }
        inserted = existing;
        return;
      }

      final cursor = lines.length + 1;
      final message = Message(
        cursor: cursor,
        id: messageId,
        sessionId: sessionId,
        role: role,
        content: content,
        metadata: metadata,
        createdAt: createdAt,
      );
      await _append(file, position, message);
      inserted = message;
      appended = true;
    });
    _queue.add(op);
    return op.completer.future.then((_) {
      final message = inserted!;
      if (appended && notifyObserver) _notify((observer) => observer.onMessageAppended(message));
      return message;
    });
  }

  /// Publishes a previously inserted stable message to the configured observer.
  void publishMessage(Message message) => _notify((observer) => observer.onMessageAppended(message));

  /// Rewrites an original while preserving its stable identity and cursor.
  ///
  /// Set [queuedEdit] only when the caller has verified under the conversation
  /// mutation lock that the original remains queued or held before dispatch.
  Future<Message> replaceMessageWithIdentity({
    required String sessionId,
    required String messageId,
    required String content,
    String? metadata,
    bool queuedEdit = false,
    int? expectedLifetime,
  }) async {
    if (await _retention(sessionId) == ConversationRetention.process) {
      final entries = _processMessages[sessionId] ?? const [];
      final index = entries.indexWhere((message) => message.id == messageId);
      if (index < 0) throw StateError('Message does not exist: $messageId');
      final updated = _replaceMessageContent(entries[index], content: content, metadata: metadata);
      entries[index] = updated;
      if (!queuedEdit) _advanceReplayRevision(_positions.putIfAbsent(sessionId, _TranscriptPosition.new));
      return updated;
    }
    if (conversations case final store?) {
      final result = await store.replace(sessionId, messageId, content, metadata, expectedLifetime: expectedLifetime);
      publishMessage(result);
      if (!queuedEdit) _advanceReplayRevision(_positions.putIfAbsent(sessionId, _TranscriptPosition.new));
      return result;
    }
    Message? replaced;
    final op = WriteOp(() async {
      final file = _messagesFile(sessionId);
      final position = _positions.putIfAbsent(sessionId, _TranscriptPosition.new);
      final lines = await _repairTornFinalLine(file, position);
      for (var index = 0; index < lines.length; index++) {
        final line = lines[index].trim();
        if (line.isEmpty) continue;
        final json = jsonDecode(line) as Map<String, dynamic>;
        if (json['id'] != messageId) continue;
        json['cursor'] = index + 1;
        final existing = Message.fromJson(json);
        final updated = _replaceMessageContent(existing, content: content, metadata: metadata);
        lines[index] = jsonEncode(updated.toJson());
        await atomicWriteBytes(file, utf8.encode('${lines.join('\n')}\n'));
        if (!queuedEdit) _advanceReplayRevision(position);
        replaced = updated;
        return;
      }
      throw StateError('Message does not exist: $messageId');
    });
    _queue.add(op);
    return op.completer.future.then((_) => replaced!);
  }

  Future<List<Message>> getMessages(String sessionId) => _readMessagesForward(sessionId, startLine: 1);

  /// Reads at most [count] originals without loading the complete transcript.
  Future<List<Message>> getMessagesPrefix(String sessionId, {required int count}) =>
      conversations != null ? _prefix(sessionId, count) : _streamMessages(sessionId).take(count).toList();

  Future<List<Message>> _prefix(String sessionId, int count) async {
    if (await _retention(sessionId) == ConversationRetention.process) {
      return (_processMessages[sessionId] ?? const <Message>[]).take(count).toList();
    }
    return conversations!.readMessages(sessionId, count: count, newestFirst: false);
  }

  /// Limits automatic recovery to 1 MiB of durable transcript data.
  Future<({List<Message> head, List<Message> tail, bool complete})> getRecoveryOriginals(String sessionId) =>
      _originalWindow(sessionId, 1024 * 1024);

  /// Reads up to 8 MiB of a durable transcript for explicit lookup and revalidation.
  /// Larger files are split between their ends. Tail rows have no absolute line cursor.
  Future<({List<Message> head, List<Message> tail, bool complete})> getLookupOriginals(String sessionId) =>
      _originalWindow(sessionId, 8 * 1024 * 1024);

  Future<({List<Message> head, List<Message> tail, bool complete})> _originalWindow(
    String sessionId,
    int maxBytes,
  ) async {
    if (await _retention(sessionId) == ConversationRetention.process) {
      return (head: List<Message>.of(_processMessages[sessionId] ?? const []), tail: const <Message>[], complete: true);
    }
    if (conversations case final store?) {
      final head = <Message>[];
      final lifetime = await store.currentLifetime(sessionId);
      var middle = 0;
      var remaining = maxBytes;
      await for (final row in store.scanOriginals(sessionId, lifetime, maxBytes)) {
        if (row == null || (remaining -= _lineBytes(row)) < 0) {
          final tail = <Message>[];
          var budget = maxBytes ~/ 2;
          await for (final last in store.scanOriginals(sessionId, lifetime, budget, backwards: true)) {
            if (last == null || (budget -= _lineBytes(last)) < 0) break;
            tail.add(last);
          }
          return (head: head.take(middle).toList(), tail: tail.reversed.toList(), complete: false);
        }
        head.add(row);
        if (remaining >= maxBytes ~/ 2) middle = head.length;
      }
      return (head: head, tail: const <Message>[], complete: true);
    }
    final file = _messagesFile(sessionId);
    if (!await file.exists()) return (head: const <Message>[], tail: const <Message>[], complete: true);
    final bytes = maxBytes ~/ 2;
    final source = await file.open();
    try {
      final length = await source.length();
      final prefix = await source.read(length <= maxBytes ? length : bytes);
      if (prefix.length == length) {
        return (head: _parseSlice(sessionId, prefix, head: true), tail: const <Message>[], complete: true);
      }
      await source.setPosition(length - bytes);
      final suffix = await source.read(bytes);
      return (
        head: _parseSlice(sessionId, prefix.sublist(0, prefix.lastIndexOf(10) + 1), head: true),
        tail: suffix.contains(10)
            ? _parseSlice(sessionId, suffix.sublist(suffix.indexOf(10) + 1), head: false)
            : const <Message>[],
        complete: false,
      );
    } finally {
      await source.close();
    }
  }

  List<Message> _parseSlice(String id, List<int> bytes, {required bool head}) =>
      _decodeLines(id, const LineSplitter().convert(utf8.decode(bytes, allowMalformed: true)), start: head ? 1 : 0);

  Future<List<Message>> getMessagesAfterCursor(String sessionId, int cursor) =>
      _readMessagesForward(sessionId, startLine: cursor + 1);

  Future<List<Message>> _readMessagesForward(String sessionId, {required int startLine}) async {
    if (await _retention(sessionId) == ConversationRetention.process) {
      return List.unmodifiable((_processMessages[sessionId] ?? const []).skip(startLine - 1));
    }
    if (conversations case final store?) return store.readMessages(sessionId, from: startLine);
    final ndjsonFile = _messagesFile(sessionId);
    if (!ndjsonFile.existsSync()) return [];

    return _decodeLines(sessionId, await _transcriptLines(ndjsonFile).toList(), start: startLine);
  }

  List<Message> _decodeLines(String id, List<String> lines, {required int start}) => [
    for (var index = start == 0 ? 0 : start - 1; index < lines.length; index++)
      ?_decodeMessage(id, lines[index], start > 0 ? index + 1 : 0),
  ];

  Future<List<Message>> getMessagesTail(String sessionId, {int count = 200}) =>
      _readMessagesBackwards(sessionId, count: count);

  Future<List<Message>> getMessagesBefore(String sessionId, int cursor, {int count = 50}) =>
      _readMessagesBackwards(sessionId, cursor: cursor, count: count);

  Future<List<Message>> _readMessagesBackwards(String sessionId, {int? cursor, required int count}) async {
    if ((cursor != null && cursor <= 1) || count <= 0) return [];
    if (await _retention(sessionId) == ConversationRetention.process) {
      final originals = _processMessages[sessionId] ?? const [];
      final entries = cursor == null ? originals : originals.where((message) => message.cursor < cursor).toList();
      return List.unmodifiable(entries.skip(entries.length > count ? entries.length - count : 0));
    }
    if (conversations case final store?) return store.readMessages(sessionId, before: cursor, count: count);
    final ndjsonFile = _messagesFile(sessionId);
    if (!ndjsonFile.existsSync()) return [];
    final lines = await _transcriptLines(ndjsonFile).toList();
    final startIndex = cursor == null ? lines.length - 1 : (cursor - 2).clamp(-1, lines.length - 1);
    return _collectMessagesBackwards(sessionId, lines, startIndex: startIndex, count: count);
  }

  Future<List<Message>> getMessagesTailWhere(
    String sessionId, {
    required bool Function(Message message) include,
    int count = 200,
  }) async {
    if (count <= 0) return const [];
    if (conversations case final store? when await _retention(sessionId) != ConversationRetention.process) {
      return store.window(sessionId, count: count, include: include);
    }
    final result = <Message>[];
    await for (final message in _streamMessages(sessionId)) {
      if (!include(message)) continue;
      result.add(message);
      if (result.length > count) result.removeAt(0);
    }
    return List.unmodifiable(result);
  }

  Future<List<Message>> getMessagesBeforeWhere(
    String sessionId,
    int cursor, {
    required bool Function(Message message) include,
    int count = 100,
  }) async {
    if (cursor <= 1 || count <= 0) return const [];
    if (conversations case final store? when await _retention(sessionId) != ConversationRetention.process) {
      return store.window(sessionId, before: cursor, count: count, include: include);
    }
    final result = <Message>[];
    await for (final message in _streamMessages(sessionId)) {
      if (message.cursor >= cursor) break;
      if (!include(message)) continue;
      result.add(message);
      if (result.length > count) result.removeAt(0);
    }
    return List.unmodifiable(result);
  }

  Future<List<Message>> getMessagesAroundWhere(
    String sessionId,
    String messageId, {
    required bool Function(Message message) include,
    int before = 50,
    int after = 49,
  }) async {
    if (!isValidUuid(messageId)) throw ArgumentError('Invalid message ID');
    if (before < 0 || after < 0) throw ArgumentError('Window sizes must not be negative');
    if (conversations case final store? when await _retention(sessionId) != ConversationRetention.process) {
      final lifetime = await store.currentLifetime(sessionId);
      final centre = (await store.readMessages(sessionId, lifetime: lifetime, messageId: messageId)).firstOrNull;
      if (centre == null || !include(centre)) return const [];
      return [
        ...await store.window(sessionId, lifetime: lifetime, before: centre.cursor, count: before, include: include),
        centre,
        ...await store.window(
          sessionId,
          lifetime: lifetime,
          from: centre.cursor + 1,
          count: after,
          include: include,
          backwards: false,
        ),
      ];
    }
    final leading = <Message>[];
    final result = <Message>[];
    var found = false;
    await for (final message in _streamMessages(sessionId)) {
      if (!found) {
        if (message.id == messageId) {
          if (!include(message)) return const [];
          result
            ..addAll(leading)
            ..add(message);
          found = true;
        } else if (include(message)) {
          leading.add(message);
          if (leading.length > before) leading.removeAt(0);
        }
        continue;
      }
      if (include(message)) result.add(message);
      if (result.length >= leading.length + 1 + after) break;
    }
    return found ? List.unmodifiable(result) : const [];
  }

  Future<Message?> getMessage(String sessionId, String messageId) async {
    if (!isValidUuid(messageId)) throw ArgumentError('Invalid message ID');
    if (conversations case final store? when await _retention(sessionId) != ConversationRetention.process) {
      return (await store.readMessages(sessionId, messageId: messageId)).firstOrNull;
    }
    await for (final message in _streamMessages(sessionId)) {
      if (message.id == messageId) return message;
    }
    return null;
  }

  /// Streams the transcript for bounded completion selection.
  Stream<Message> scanMessages(String sessionId, {required int maxBytes}) =>
      _streamMessages(sessionId, maxBytes: maxBytes);

  static int _lineBytes(Message message) => utf8.encode(jsonEncode(message.toJson())).length + 1;

  Stream<Message> _streamMessages(String sessionId, {int? maxBytes}) async* {
    if (await _retention(sessionId) == ConversationRetention.process) {
      yield* Stream.fromIterable(_processMessages[sessionId] ?? const []);
      return;
    }
    if (conversations case final store?) {
      final lifetime = await store.currentLifetime(sessionId);
      await for (final message in store.scanOriginals(sessionId, lifetime, maxBytes)) {
        if (message == null || maxBytes != null && (maxBytes -= _lineBytes(message)) < 0) {
          throw StateError('Transcript scan reached its byte limit');
        }
        yield message;
      }
      return;
    }
    final file = _messagesFile(sessionId);
    if (!file.existsSync()) return;
    var cursor = 0;
    final max = maxBytes == null || await file.length() <= maxBytes ? null : maxBytes;
    await for (final line in _transcriptLines(file, max)) {
      if (_decodeMessage(sessionId, line, ++cursor) case final message?) yield message;
    }
    if (max != null) throw StateError('Transcript scan reached its byte limit');
  }

  // A read can precede the first repairing append. Only an unterminated
  // suffix may have a split code point. Keep terminated records strict.
  Stream<String> _transcriptLines(File file, [int? max]) async* {
    final pending = BytesBuilder(copy: false);
    await for (final chunk in file.openRead(0, max)) {
      final end = chunk.lastIndexOf(10) + 1;
      if (end == 0) {
        pending.add(chunk);
        continue;
      }
      pending.add(chunk.sublist(0, end));
      yield* Stream.fromIterable(const LineSplitter().convert(utf8.decode(pending.takeBytes())));
      if (end < chunk.length) pending.add(chunk.sublist(end));
    }
    if (pending.isNotEmpty) {
      if (_completeTail(pending.takeBytes(), 0) case final tail?) yield tail;
    }
  }

  String? _completeTail(List<int> bytes, int start) {
    try {
      final tail = utf8.decoder.convert(bytes, start);
      jsonDecode(tail);
      return tail;
    } on FormatException {
      return null;
    }
  }

  /// Drops volatile replay evidence after the durable clear transaction commits.
  void publishClear(String sessionId) {
    _positions.remove(sessionId);
    _notify((observer) => observer.onMessagesCleared(sessionId, const []));
  }

  /// Truncates the local transcript. Server history retires with its lifetime.
  Future<void> clearMessages(String sessionId) async {
    if (await _retention(sessionId) == ConversationRetention.process) {
      final cleared = _processMessages.remove(sessionId) ?? const [];
      _positions.remove(sessionId);
      _notify((observer) => observer.onMessagesCleared(sessionId, cleared.map((message) => message.id).toList()));
      return;
    }
    if (conversations != null) throw StateError('Clear the durable conversation with its session');
    final ndjsonFile = _messagesFile(sessionId);
    var clearedIds = const <String>[];
    final op = WriteOp(() async {
      if (ndjsonFile.existsSync()) {
        clearedIds = (await _readMessagesForward(
          sessionId,
          startLine: 1,
        )).map((message) => message.id).toList(growable: false);
        await ndjsonFile.writeAsString('');
      }
      _positions.remove(sessionId);
    });
    _queue.add(op);
    return op.completer.future.then((_) {
      _notify((observer) => observer.onMessagesCleared(sessionId, clearedIds));
    });
  }

  Future<ConversationRetention> _retention(String sessionId) async {
    final resolver = retentionForSession;
    if (resolver == null) return ConversationRetention.durable;
    final retention = await resolver(sessionId);
    if (retention == null) throw StateError('Session does not exist: $sessionId');
    return retention;
  }

  Message _appendProcessMessage(
    List<Message> entries, {
    required String messageId,
    required String sessionId,
    required String role,
    required String content,
    required String? metadata,
    required DateTime createdAt,
    bool notifyObserver = true,
  }) {
    if (entries.length >= maxProcessMessagesPerSession) throw StateError('Temporary message capacity reached');
    final message = Message(
      cursor: entries.length + 1,
      id: messageId,
      sessionId: sessionId,
      role: role,
      content: content,
      metadata: metadata,
      createdAt: createdAt,
    );
    entries.add(message);
    if (role == 'assistant') {
      _advanceReplayRevision(_positions.putIfAbsent(sessionId, _TranscriptPosition.new), answerId: messageId);
    }
    if (notifyObserver) _notify((observer) => observer.onMessageAppended(message));
    return message;
  }

  Message _replaceMessageContent(Message existing, {required String content, required String? metadata}) => Message(
    cursor: existing.cursor,
    id: existing.id,
    sessionId: existing.sessionId,
    role: existing.role,
    content: content,
    metadata: metadata,
    createdAt: existing.createdAt,
  );

  Future<void> dispose() async {
    await _queue.close();
    _positions.clear();
  }

  void _advanceReplayRevision(_TranscriptPosition position, {String? answerId}) {
    position.replayRevision = (
      revision: ++_nextReplayRevision,
      previous: position.replayRevision?.revision,
      answerId: answerId,
    );
  }

  void _notify(void Function(MessageServiceObserver observer) notification) {
    for (final observer in _observers) {
      try {
        notification(observer);
      } catch (error, stackTrace) {
        _log.warning('Message observer failed: $error', error, stackTrace);
      }
    }
  }

  Future<void> _append(File file, _TranscriptPosition position, Message message) async {
    // A failed append can leave bytes on disk. Force the next writer through repair.
    position.appendPosition = null;
    await file.writeAsString('${jsonEncode(message.toJson())}\n', mode: FileMode.append);
    position.appendPosition = (lines: message.cursor, bytes: file.lengthSync());
    if (message.role == 'assistant') _advanceReplayRevision(position, answerId: message.id);
  }

  Future<List<String>> _repairTornFinalLine(File file, _TranscriptPosition position) async {
    if (!file.existsSync()) return [];
    final bytes = await file.readAsBytes();
    final end = bytes.lastIndexOf(10) + 1;
    final lines = const LineSplitter().convert(utf8.decoder.convert(bytes, 0, end));
    if (end == bytes.length) return lines;

    if (_completeTail(bytes, end) case final tail?) {
      await file.writeAsString('\n', mode: FileMode.append);
      lines.add(tail);
    } else {
      await atomicWriteBytes(file, bytes.sublist(0, end));
      _advanceReplayRevision(position);
      _log.warning('Removed a torn final NDJSON line in ${file.path}');
    }
    return lines;
  }

  File _messagesFile(String sessionId) {
    if (!isValidUuid(sessionId)) throw ArgumentError('Invalid session ID');
    return File(p.join(baseDir, sessionId, 'messages.ndjson'));
  }

  List<Message> _collectMessagesBackwards(
    String sessionId,
    List<String> lines, {
    required int startIndex,
    required int count,
  }) {
    final messages = <Message>[];
    for (var i = startIndex; i >= 0 && messages.length < count; i--) {
      if (_decodeMessage(sessionId, lines[i], i + 1) case final message?) messages.add(message);
    }
    return messages.reversed.toList();
  }

  Message? _decodeMessage(String sessionId, String line, int cursor) {
    if (line.trim().isEmpty) return null;
    try {
      final json = jsonDecode(line) as Map<String, dynamic>;
      return Message.fromJson(json..['cursor'] = cursor);
    } catch (_) {
      _log.warning('Malformed NDJSON original in session $sessionId at cursor $cursor');
      return null;
    }
  }
}

final class _TranscriptPosition {
  ({int lines, int bytes})? appendPosition;
  ({int revision, int? previous, String? answerId})? replayRevision;
}

/// A stable message identity already names different durable content.
final class MessageIdentityConflict implements Exception {
  final String messageId;

  const new(this.messageId);

  @override
  String toString() => 'MessageIdentityConflict: $messageId';
}
