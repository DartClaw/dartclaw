import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import '../concurrency/repo_lock.dart';
import '../events/dartclaw_event.dart';
import '../events/event_bus.dart';
import '../scoping/allowlist_row_ref.dart';
import 'atomic_write.dart';
import 'conversation_state.dart';
import 'postgres_conversations.dart';
import 'uuid_validation.dart';

/// Raised when a session metadata mutation targets an older conversation revision.
final class ConversationRevisionMismatch implements Exception {
  final int expected;
  final int actual;

  const new(this.expected, this.actual);

  @override
  String toString() => 'Conversation revision changed (expected $expected, actual $actual)';
}

/// Receives synchronous notifications around authoritative session mutations.
abstract interface class SessionServiceObserver {
  /// Called after a type change has been persisted.
  void onSessionTypeChanged(String sessionId, SessionType oldType, SessionType newType);

  /// Called after the conversation's authoritative session record has been removed.
  void onSessionDeleting(String sessionId, Session? session);
}

/// Private artifacts retired with their source conversation lifetime.
enum ConversationArtifact { conversationRecovery, conversationFindings }

/// A single route admitted to a DM conversation whose key omits its channel.
typedef ChannelDmRoute = ({AllowlistRowRef row, String recipientId});

/// Owns routing and metadata for durable and process-retained conversations.
class SessionService {
  static const maxDismissedAttentionEventIds = 200;

  /// Resolves the storage principal pinned in [session], or [fallbackUserId]
  /// when the session has no configured workspace owner.
  static String persistedPrincipal(Session session, {String fallbackUserId = 'owner'}) =>
      session.workspace?.storagePrincipal ?? fallbackUserId;

  /// Whether [principal] may access [session] through persisted conversation surfaces.
  static bool isVisibleToPrincipal(Session session, String principal) =>
      principal == 'owner' || persistedPrincipal(session) == principal;

  final String baseDir;
  final PostgresConversations? _conversations;
  final EventBus? eventBus;
  final RepoLock _repoLock;
  SessionServiceObserver? _observer;
  final int maxProcessSessions;
  final Map<String, Session> _processSessions = {};
  final Map<String, ConversationState> _processConversationStates = {};
  final Map<String, String> _processEndStates = {};
  static const _uuid = Uuid();
  static final _log = Logger('SessionService');

  new({
    required this.baseDir,
    PostgresConversations? conversations,
    this.eventBus,
    RepoLock? repoLock,
    SessionServiceObserver? observer,
    this.maxProcessSessions = 32,
  }) : _conversations = conversations,
       _repoLock = repoLock ?? RepoLock(),
       _observer = observer;

  /// Registers the sole session mutation observer.
  void registerObserver(SessionServiceObserver observer) {
    if (_observer != null) throw StateError('A session service observer is already registered');
    _observer = observer;
  }

  Future<Session> createSession({
    SessionType type = SessionType.user,
    ConversationRetention retention = ConversationRetention.durable,
    String? channelKey,
    String? provider,
    String? securityProfile,
    ExecutionMode? executionMode,
    AgentWorkspace? workspace,
  }) => createSessionWithIdentity(
    id: _uuid.v4(),
    type: type,
    retention: retention,
    channelKey: channelKey,
    provider: provider,
    securityProfile: securityProfile,
    executionMode: executionMode,
    workspace: workspace,
  );

  /// Creates a session with a caller-reserved stable identity, or returns the
  /// identical session when recovery repeats the same creation.
  Future<Session> createSessionWithIdentity({
    required String id,
    ChannelDmRoute? dmRoute,
    SessionType type = SessionType.user,
    ConversationRetention retention = ConversationRetention.durable,
    String? channelKey,
    String? provider,
    String? securityProfile,
    ExecutionMode? executionMode,
    AgentWorkspace? workspace,
  }) async {
    if (!isValidUuid(id)) throw ArgumentError.value(id, 'id', 'must be a UUID');
    Session verify(Session existing) {
      if (existing.type != type ||
          existing.retention != retention ||
          existing.channelKey != channelKey ||
          existing.provider != provider ||
          existing.securityProfile != securityProfile ||
          existing.executionMode != executionMode ||
          existing.workspace != workspace) {
        throw StateError('Session identity is already in use: $id');
      }
      return existing;
    }

    final existing = await getSession(id);
    if (existing != null) return verify(existing);
    final now = DateTime.now().toUtc();
    final session = Session(
      id: id,
      type: type,
      retention: retention,
      channelKey: channelKey,
      provider: provider,
      securityProfile: securityProfile,
      executionMode: executionMode,
      workspace: workspace,
      createdAt: now,
      updatedAt: now,
    );
    if (retention == ConversationRetention.process) {
      if (type != SessionType.user) throw ArgumentError('Process-retained sessions must be user sessions');
      if (_processSessions.length >= maxProcessSessions) throw StateError('Temporary conversation capacity reached');
      _processSessions[id] = session;
      _processConversationStates[id] = ConversationState();
      _processEndStates[id] = 'active';
    } else if (_conversations case final store?) {
      if (!await store.create(session, _routeMetadata(dmRoute))) {
        return verify((await getSession(id))!);
      }
    } else {
      final dir = Directory(p.join(baseDir, id));
      await dir.create(recursive: true);
      await atomicWriteJson(File(p.join(dir.path, 'meta.json')), session.toJson());
    }
    eventBus?.fire(
      SessionCreatedEvent(sessionId: session.id, sessionKey: channelKey, sessionType: type.name, timestamp: now),
    );
    return session;
  }

  /// Ensures exactly one main session exists. Returns it.
  Future<Session> getOrCreateMainSession() async {
    return getOrCreateByKey('main', type: SessionType.main);
  }

  Future<Session?> getSession(String id) async {
    if (!isValidUuid(id)) return null;
    final process = _processSessions[id];
    if (process != null) return process;
    if (_conversations case final store?) return store.session(id);
    final metaFile = File(p.join(baseDir, id, 'meta.json'));
    if (!metaFile.existsSync()) return null;
    final json = jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>;
    return Session.fromJson(json);
  }

  /// Reads only conversation headers for durable inbox filtering and paging.
  Future<List<({Session session, ConversationInboxSummary summary, int? cursor})>> inboxSummaries() async {
    if (_conversations case final store?) {
      final rows = await store.headers();
      for (final session in _processSessions.values) {
        rows.add((session: session, summary: _processConversationStates[session.id]!.inboxSummary, cursor: null));
      }
      return rows;
    }
    return [
      for (final session in await listSessions(types: SessionType.values))
        (session: session, summary: (await getConversationState(session.id)).inboxSummary, cursor: null),
    ];
  }

  Future<List<Session>> listSessions({
    SessionType? type,
    List<SessionType>? types,
    bool includeTaskSessions = false,
  }) async {
    final dir = Directory(baseDir);
    final taskRequested = type == SessionType.task || (types?.contains(SessionType.task) ?? false);
    final logicalAgentRequested =
        type == SessionType.logicalAgent || (types?.contains(SessionType.logicalAgent) ?? false);
    final sessions = <Session>[];
    if (_conversations case final store?) {
      sessions.addAll(await store.list());
    } else if (dir.existsSync()) {
      await for (final entity in dir.list()) {
        if (entity is! Directory) continue;
        final name = p.basename(entity.path);
        if (!isValidUuid(name)) continue;
        final metaFile = File(p.join(entity.path, 'meta.json'));
        if (!metaFile.existsSync()) continue;
        try {
          final json = jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>;
          final session = Session.fromJson(json);
          sessions.add(session);
        } catch (e) {
          _log.fine('Skipping malformed session dir: $e');
        }
      }
    }
    sessions.addAll(_processSessions.values);
    sessions.retainWhere((session) {
      if (session.type == SessionType.task && !includeTaskSessions && !taskRequested) return false;
      if (session.type == SessionType.logicalAgent && !logicalAgentRequested) return false;
      if (type != null && session.type != type) return false;
      if (types != null && !types.contains(session.type)) return false;
      return true;
    });
    sessions.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return sessions;
  }

  Future<int> updateTitle(String id, String title) =>
      updateTitleWithProvenance(id, title, provenance: SessionTitleProvenance.system);

  Future<int> updateTitleWithProvenance(String id, String title, {required SessionTitleProvenance provenance}) async {
    final updated = await _mutateSession(
      id,
      (session) => session.copyWith(
        title: title,
        titleRevision: session.titleRevision + 1,
        titleProvenance: provenance,
        updatedAt: DateTime.now(),
      ),
    );
    return updated == null ? 0 : 1;
  }

  /// Installs the immediate first-message title only while the session is unnamed.
  Future<Session?> setAutomaticTitleFallback(String id, String title) => _mutateSession(id, (session) {
    if (session.title?.trim().isNotEmpty ?? false) return session;
    return session.copyWith(
      title: title,
      titleRevision: session.titleRevision + 1,
      titleProvenance: SessionTitleProvenance.automaticFallback,
      updatedAt: DateTime.now(),
    );
  });

  /// Claims the single schema-title attempt and returns its compare-and-set revision.
  Future<Session?> claimAutomaticTitle(String id) => _mutateSession(id, (session) {
    if (session.automaticTitleAttempted || session.titleProvenance != SessionTitleProvenance.automaticFallback) {
      return null;
    }
    return session.copyWith(automaticTitleAttempted: true, updatedAt: DateTime.now());
  });

  /// Applies a generated title only while the captured fallback is still current.
  Future<bool> applyAutomaticTitle(String id, String title, {required int expectedRevision}) async {
    var applied = false;
    await _mutateSession(id, (session) {
      if (session.titleRevision != expectedRevision ||
          session.titleProvenance != SessionTitleProvenance.automaticFallback ||
          !session.automaticTitleAttempted) {
        return session;
      }
      applied = true;
      return session.copyWith(
        title: title,
        titleRevision: session.titleRevision + 1,
        titleProvenance: SessionTitleProvenance.automaticGenerated,
        updatedAt: DateTime.now(),
      );
    });
    return applied;
  }

  Future<Session?> _mutateSession(
    String id,
    Session? Function(Session session) mutate, {
    String? expectedRoute,
    ChannelDmRoute? observed,
  }) async {
    if (!isValidUuid(id)) return null;
    final process = _processSessions[id];
    if (process != null) {
      final updated = mutate(process);
      if (updated != null) _processSessions[id] = updated;
      return updated;
    }
    if (_conversations case final store?) {
      return store.mutate(
        id,
        (json) {
          final session = Session.fromJson(json);
          if (observed != null) _observeDmRoute(json, observed);
          final updated = mutate(session);
          if (updated != null && !identical(session, updated)) {
            final next = _sessionMeta(updated, json);
            json
              ..clear()
              ..addAll(next);
          }
          return updated;
        },
        metadataOnly: true,
        expectedRoute: expectedRoute,
      );
    }
    final metaFile = File(p.join(baseDir, id, 'meta.json'));
    if (!metaFile.existsSync()) return null;
    return _repoLock.acquire(metaFile.path, () async {
      final session = Session.fromJson(jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>);
      final updated = mutate(session);
      if (updated == null) return null;
      if (!identical(updated, session)) await _writeSessionMeta(metaFile, updated);
      return updated;
    });
  }

  Future<void> touchUpdatedAt(String id) async {
    await _mutateSession(id, (session) => session.copyWith(updatedAt: DateTime.now()));
  }

  /// Creates or retrieves a session by deterministic external key.
  /// Maps external keys (e.g. 'cron:daily-summary') to internal UUID sessions
  /// via a key->UUID index file.
  ///
  /// Serialised with [RepoLock] so concurrent callers (e.g. parallel workflow
  /// foreach iterations each creating their own session) don't interleave the
  /// read-modify-write on `.session_keys.json` and lose each other's mappings.
  Future<Session> getOrCreateByKey(
    String key, {
    SessionType type = SessionType.user,
    String? provider,
    String? securityProfile,
    ExecutionMode? executionMode,
    AgentWorkspace? workspace,
  }) async {
    return _repoLock.acquire(
      p.join(baseDir, '.session_keys.json'),
      () => _getOrCreateByKeyLocked(
        key,
        type: type,
        provider: provider,
        securityProfile: securityProfile,
        executionMode: executionMode,
        workspace: workspace,
      ),
    );
  }

  static const _dmRouteKey = 'channelDmRoute';

  /// Records a collapsed DM's first route during creation and retires the evidence on a collision.
  Future<Session> getOrCreateCollapsedDm(
    String key, {
    required ChannelDmRoute route,
    String? provider,
    String? securityProfile,
    ExecutionMode? executionMode,
    AgentWorkspace? workspace,
  }) => _repoLock.acquire(
    p.join(baseDir, '.session_keys.json'),
    () => _getOrCreateByKeyLocked(
      key,
      type: SessionType.channel,
      provider: provider,
      securityProfile: securityProfile,
      executionMode: executionMode,
      workspace: workspace,
      dmRoute: route,
    ),
  );

  /// Returns one proven collapsed DM route. Missing or retired evidence cannot authorize a reset.
  Future<ChannelDmRoute?> readChannelDmRoute(String id) => _changeChannelDmRoute(id, observed: null);

  static ChannelDmRoute? _recordedRoute(Map<String, dynamic> json) => switch (json[_dmRouteKey]) {
    {'row': final String ref, 'recipientId': final String recipientId} => (
      row: AllowlistRowRef.parse(ref),
      recipientId: recipientId,
    ),
    _ => null,
  };

  static Map<String, dynamic> _routeMetadata(ChannelDmRoute? route) => {
    if (route != null) _dmRouteKey: {'row': route.row.id, 'recipientId': route.recipientId},
  };

  // Mixed routes and unknown history can never regain single-route evidence.
  static void _observeDmRoute(Map<String, dynamic> json, ChannelDmRoute observed) {
    final recorded = _recordedRoute(json);
    if (recorded != null && recorded != observed) json.remove(_dmRouteKey);
  }

  Future<ChannelDmRoute?> _changeChannelDmRoute(
    String id, {
    required ChannelDmRoute? observed,
    bool created = false,
  }) async {
    if (!isValidUuid(id)) return null;
    ChannelDmRoute? change(Map<String, dynamic> json) {
      if (json['type'] != SessionType.channel.name) return null;
      if (observed == null) return _recordedRoute(json);
      if (created) {
        json.addAll(_routeMetadata(observed));
        return observed;
      }
      _observeDmRoute(json, observed);
      return null;
    }

    if (_conversations case final store?) return store.mutate(id, change, metadataOnly: true);
    final file = File(p.join(baseDir, id, 'meta.json'));
    return _repoLock.acquire(file.path, () async {
      if (!await file.exists()) return null;
      final original = await file.readAsString();
      final json = jsonDecode(original) as Map<String, dynamic>;
      final result = change(json);
      if (observed != null && jsonEncode(json) != original) await atomicWriteJson(file, json);
      return result;
    });
  }

  /// Returns the active session mapped to [key], without creating one.
  Future<Session?> getByKey(String key) async {
    if (_conversations case final store?) {
      final session = await store.byKey(key);
      return session != null && session.type != SessionType.archive && session.channelKey == key ? session : null;
    }
    return _repoLock.acquire(p.join(baseDir, '.session_keys.json'), () async {
      final keyIndex = await _readKeyIndex(File(p.join(baseDir, '.session_keys.json'))) ?? await _recoverMissingKeys();
      final id = keyIndex[key];
      if (id == null) return null;
      final session = await getSession(id);
      if (session == null || session.type == SessionType.archive || !_matchesKey(session, id, key)) return null;
      return session;
    });
  }

  /// Whether a group conversation is keyed to the native [threadId] of [groupId], whichever agent or member it
  /// belongs to.
  Future<bool> hasGroupThread({required String channelType, required String groupId, required String threadId}) async {
    final Iterable<String> keys;
    if (_conversations case final store?) {
      keys = await store.threadKeys(threadId);
    } else {
      keys = await _repoLock.acquire(
        p.join(baseDir, '.session_keys.json'),
        () async =>
            (await _readKeyIndex(File(p.join(baseDir, '.session_keys.json'))) ?? await _recoverMissingKeys()).keys,
      );
    }
    return keys.any((key) => namesGroupThread(key, channelType: channelType, groupId: groupId, threadId: threadId));
  }

  /// Whether the session key [key] names the thread [threadId] of the group [groupId].
  static bool namesGroupThread(
    String key, {
    required String channelType,
    required String groupId,
    required String threadId,
  }) {
    // Keys such as `main` are not structured.
    if (!key.startsWith('agent:')) return false;
    final parsed = SessionKey.parse(key);
    return parsed.scope == 'group' &&
        parsed.channelRoute == (channelType: channelType, recipientId: groupId, threadId: threadId);
  }

  // The index alone cannot authorize adopting a private conversation into a channel.
  static bool _matchesKey(Session session, String id, String key) => session.id == id && session.channelKey == key;

  /// Removes the deterministic mapping for [key] without deleting its session.
  Future<void> removeKeyMapping(String key) async {
    if (_conversations case final store?) {
      await store.removeKeyMapping(key);
      return;
    }
    return _repoLock.acquire(p.join(baseDir, '.session_keys.json'), () async {
      final indexFile = File(p.join(baseDir, '.session_keys.json'));
      final keyIndex = await _readKeyIndex(indexFile) ?? await _recoverMissingKeys();
      if (keyIndex.remove(key) != null) {
        await atomicWriteJson(indexFile, keyIndex);
      }
    });
  }

  Future<Session> _getOrCreateByKeyLocked(
    String key, {
    required SessionType type,
    String? provider,
    String? securityProfile,
    ExecutionMode? executionMode,
    AgentWorkspace? workspace,
    ChannelDmRoute? dmRoute,
  }) async {
    final indexFile = File(p.join(baseDir, '.session_keys.json'));

    final store = _conversations;
    final storedIndex = store == null ? await _readKeyIndex(indexFile) : null;
    final keyIndex = store == null ? storedIndex ?? await _recoverMissingKeys() : null;
    final indexedId = keyIndex?[key];
    final candidate = store == null ? (indexedId == null ? null : await getSession(indexedId)) : await store.byKey(key);
    if (candidate case final session?) {
      final existingId = indexedId ?? session.id;
      if (session.type != SessionType.archive) {
        if (!_matchesKey(session, existingId, key)) {
          throw FormatException('Session key index conflicts with metadata for $existingId');
        }
        final bindingAgentId = workspace?.agentId ?? session.workspace?.agentId ?? 'unconfigured';
        AgentWorkspace.requireCurrent(
          sessionId: session.id,
          agentId: bindingAgentId,
          pinned: session.workspace,
          configured: workspace,
        );
        if (keyIndex != null && storedIndex == null) await atomicWriteJson(indexFile, keyIndex);
        if (store == null && dmRoute != null) await _changeChannelDmRoute(session.id, observed: dmRoute);
        // A null executionMode argument means "caller has no opinion" — never
        // clear a mode already pinned on disk.
        final resolvedMode = executionMode ?? session.executionMode;
        if (store != null && dmRoute != null ||
            session.type != type ||
            session.provider != provider ||
            session.securityProfile != securityProfile ||
            session.executionMode != resolvedMode) {
          return (await _mutateSession(
                session.id,
                (current) => current.copyWith(
                  type: type,
                  provider: provider,
                  securityProfile: securityProfile,
                  executionMode: resolvedMode,
                ),
                expectedRoute: key,
                observed: dmRoute,
              )) ??
              (throw StateError('Session disappeared during key resolution'));
        }
        return session;
      }
      // Stale/archived mapping — remove and create new
      keyIndex?.remove(key);
    }

    // Create new session and record mapping
    final session = await createSessionWithIdentity(
      id: _uuid.v4(),
      type: type,
      dmRoute: dmRoute,
      channelKey: key,
      provider: provider,
      securityProfile: securityProfile,
      executionMode: executionMode,
      workspace: workspace,
    );
    if (keyIndex != null) {
      if (dmRoute != null) await _changeChannelDmRoute(session.id, observed: dmRoute, created: true);
      keyIndex[key] = session.id;
      await atomicWriteJson(indexFile, keyIndex);
    }
    return session;
  }

  Future<Map<String, String>?> _readKeyIndex(File indexFile) async {
    if (FileSystemEntity.typeSync(indexFile.path, followLinks: false) == FileSystemEntityType.notFound) {
      return null;
    }
    final raw = jsonDecode(await indexFile.readAsString());
    if (raw is! Map<String, dynamic> || raw.values.any((id) => id is! String || !isValidUuid(id))) {
      throw FormatException('Invalid session key index at ${indexFile.path}');
    }
    return raw.cast<String, String>();
  }

  Future<Map<String, String>> _recoverMissingKeys() async {
    final keys = <String, String>{};
    final dir = Directory(baseDir);
    if (!dir.existsSync()) return keys;
    await for (final entry in dir.list(followLinks: false)) {
      if (entry is! Directory) continue;
      final id = p.basename(entry.path);
      if (!isValidUuid(id)) continue;
      final session = await getSession(id);
      final key = session?.channelKey;
      // Archives can share a key with their replacement. Logical handles can
      // be revoked without deleting the metadata retained for diagnostics.
      if (session == null || key == null || !protectedTypes.contains(session.type)) continue;
      if (session.id != id || keys.containsKey(key)) {
        throw FormatException('Cannot recover an unambiguous session key index from $baseDir');
      }
      keys[key] = id;
    }
    return keys;
  }

  /// Archives the expected active mapping and creates its bound successor on the server.
  /// Returns false for a file-backed composition, which has its own rotation protocol.
  Future<bool> rotateCurrent(
    Session expected, {
    required int expectedRevision,
    ChannelDmRoute? dmRoute,
    String? archiveTitle,
    bool requireDmEvidence = false,
  }) async {
    final store = _conversations;
    if (store == null) return false;
    final now = DateTime.now().toUtc();
    final successor = Session(
      id: _uuid.v4(),
      type: expected.type,
      channelKey: expected.channelKey,
      provider: expected.provider,
      securityProfile: expected.securityProfile,
      executionMode: expected.executionMode,
      workspace: expected.workspace,
      createdAt: now,
      updatedAt: now,
    );
    await store.rotate(expected, successor, (json) {
      final current = Session.fromJson(json);
      final state = _conversationState(json);
      if (state.revision != expectedRevision) throw ConversationRevisionMismatch(expectedRevision, state.revision);
      if (current.type != expected.type ||
          current.type == SessionType.archive ||
          current.channelKey != expected.channelKey ||
          current.workspace != expected.workspace ||
          current.provider != expected.provider ||
          current.securityProfile != expected.securityProfile ||
          current.executionMode != expected.executionMode ||
          state.clearing) {
        throw StateError('Session binding changed during reset');
      }
      if (requireDmEvidence && (dmRoute == null || _recordedRoute(json) != dmRoute)) {
        throw StateError('Session authority changed');
      }
      final archive = current.copyWith(type: SessionType.archive, updatedAt: now);
      final titled = archiveTitle != null && archive.title == null
          ? archive.copyWith(
              title: archiveTitle,
              titleRevision: archive.titleRevision + 1,
              titleProvenance: SessionTitleProvenance.system,
            )
          : archive;
      return _sessionMeta(titled, json);
    }, route: _routeMetadata(dmRoute));
    _notify(() => _observer?.onSessionTypeChanged(expected.id, expected.type, SessionType.archive));
    eventBus?.fire(
      SessionCreatedEvent(
        sessionId: successor.id,
        sessionKey: successor.channelKey,
        sessionType: successor.type.name,
        timestamp: now,
      ),
    );
    return true;
  }

  /// Updates session type (e.g. archive→user for resume).
  Future<Session?> updateSessionType(String id, SessionType type) async {
    if (!isValidUuid(id)) return null;
    final process = _processSessions[id];
    if (process != null) {
      if (type != SessionType.user) throw StateError('Temporary conversations cannot change type');
      return process;
    }
    late SessionType previous;
    final updated = await _mutateSession(id, (session) {
      previous = session.type;
      return session.copyWith(type: type, updatedAt: DateTime.now());
    });
    if (updated != null) _notify(() => _observer?.onSessionTypeChanged(id, previous, type));
    return updated;
  }

  /// Persists the execution mode derived for a session that predates pinned
  /// execution modes, so later turns reuse the derived value rather than
  /// re-deriving it against a possibly changed deployment.
  Future<Session?> updateExecutionMode(String id, ExecutionMode mode) => _mutateSession(id, (session) {
    if (session.retention.isDurable && session.executionMode == mode) return session;
    return session.copyWith(executionMode: mode, updatedAt: DateTime.now());
  });

  /// Updates the persisted provider override for an existing session.
  Future<Session?> updateProvider(String id, String? provider) =>
      _mutateSession(id, (session) => session.copyWith(provider: provider, updatedAt: DateTime.now()));

  /// Reads only dispatchable work and the current inbox head for provider callbacks.
  /// A callback names its [turnId], or the indexer its [messageId], to also select that one claim after it settled.
  /// The view holds only the display records named in [recordIds], plus every approval awaiting a decision when
  /// [pendingApprovals] is set. Writing it back leaves the others as they are.
  /// Use [getConversationState] for replay, retry and all historical operations.
  Future<ConversationState> getDispatchState(
    String id, {
    String? turnId,
    String? messageId,
    Iterable<String> recordIds = const [],
    bool pendingApprovals = false,
  }) {
    if (_conversations == null || _processSessions.containsKey(id)) return getConversationState(id);
    return _readConversationState(
      id,
      dispatchOnly: true,
      turnId: turnId,
      messageId: messageId,
      recordIds: recordIds,
      pendingApprovals: pendingApprovals,
    );
  }

  /// Reads the display records and every request outcome, without loading the original request text.
  Future<ConversationAttentionView> getAttentionView(String id) async {
    if (_conversations case final store? when isValidUuid(id) && !_processSessions.containsKey(id)) {
      final view = await store.attention(id);
      if (view == null) throw StateError('Session does not exist: $id');
      return view;
    }
    return (await getConversationState(id)).attentionView;
  }

  /// Reads the durable ordinary-conversation state stored with the session.
  /// Pass [withRecords] false only when no display record is read or returned: the server then omits them.
  Future<ConversationState> getConversationState(String id, {bool withRecords = true}) =>
      _readConversationState(id, recordIds: withRecords ? null : const []);

  Future<ConversationState> _readConversationState(
    String id, {
    bool dispatchOnly = false,
    String? turnId,
    String? messageId,
    Iterable<String>? recordIds,
    bool pendingApprovals = false,
  }) async {
    if (!isValidUuid(id)) throw ArgumentError('Invalid session ID');
    final process = _processConversationStates[id];
    if (process != null) return process;
    if (_conversations case final store?) {
      final json = await store.read(
        id,
        dispatchOnly: dispatchOnly,
        turnId: turnId,
        messageId: messageId,
        recordIds: recordIds,
        pendingApprovals: pendingApprovals,
      );
      if (json == null) throw StateError('Session does not exist: $id');
      return _conversationState(json, dispatchOnly: dispatchOnly);
    }
    final metaFile = File(p.join(baseDir, id, 'meta.json'));
    if (!metaFile.existsSync()) throw StateError('Session does not exist: $id');
    return _conversationState(jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>);
  }

  static ConversationState _conversationState(Map<String, dynamic> json, {bool dispatchOnly = false}) {
    final value = json['conversationState'];
    if (value == null) return ConversationState();
    if (value is! Map) throw const FormatException('conversationState must be an object');
    return ConversationState.fromJson(Map<String, dynamic>.from(value), dispatchOnly: dispatchOnly);
  }

  static const _providerContextKey = 'providerContext';
  static final _privateFields = [
    _providerContextKey,
    _dmRouteKey,
    ...ConversationArtifact.values.map((kind) => kind.name),
  ];

  /// Consumes the durable native context proof for the current conversation lifetime.
  ///
  /// The caller holds turn admission and takes the proof before entering the provider.
  /// A crash or failed outcome then leaves no proof for that potentially altered context.
  Future<String?> takeProviderContext(String id, int lifetime) async =>
      (await _changeProviderContext(id, lifetime, null))?.previous;

  /// Records a provider context if successful settlement still belongs to the current lifetime.
  Future<bool> recordProviderContext(String id, int lifetime, String proof) async =>
      await _changeProviderContext(id, lifetime, proof) != null;

  Future<({String? previous})?> _changeProviderContext(String id, int lifetime, String? proof) async {
    return _mutateConversationMeta(id, lifetime, _providerContextKey, (file, json) async {
      final previous = json.remove(_providerContextKey);
      if (proof != null) json[_providerContextKey] = proof;
      if (file != null && (proof != null || previous != null)) await atomicWriteJson(file, json);
      return (previous: previous is String ? previous : null);
    });
  }

  /// Reads a private artifact in the session's active durable lifetime.
  Future<Map<String, dynamic>?> readConversationArtifact(String id, int lifetime, ConversationArtifact kind) =>
      _mutateConversationMeta<Map<String, dynamic>?>(
        id,
        lifetime,
        kind.name,
        (_, json) async => json[kind.name] as Map<String, dynamic>?,
      );

  /// Commits a fenced artifact mutation without recreating a retired session or overwriting another attempt.
  ///
  /// [archived] says which state the caller read the session in. A write whose session changed state is refused.
  Future<bool> writeConversationArtifact(
    String id,
    int lifetime,
    ConversationArtifact kind, {
    required String? generation,
    required Map<String, dynamic> next,
    required bool Function() stillAllowed,
    bool archived = false,
  }) async =>
      await _mutateConversationMeta(id, lifetime, kind.name, archived: archived, (file, json) async {
        final old = json[kind.name] as Map<String, dynamic>?;
        if (old?['generation'] != generation || !stillAllowed()) return false;
        json[kind.name] = next;
        if (file != null) secureWriteFileSync(file, jsonEncode(json));
        return true;
      }) ??
      false;

  Future<T?> _mutateConversationMeta<T>(
    String id,
    int lifetime,
    String kind,
    Future<T> Function(File?, Map<String, dynamic>) action, {
    bool archived = false,
  }) async {
    if (!isValidUuid(id) || _processSessions.containsKey(id)) return null;
    Future<T?> apply(File? file, Map<String, dynamic> json) async {
      final state = _conversationState(json);
      if ((json['type'] == SessionType.archive.name) != archived || state.clearing || state.lifetime != lifetime) {
        return null;
      }
      return action(file, json);
    }

    if (_conversations case final store?) {
      return store.artifact<T>(id, lifetime, kind, archived: archived, (json) => action(null, json));
    }
    final file = File(p.join(baseDir, id, 'meta.json'));
    return _repoLock.acquire(file.path, () async {
      if (!await file.exists()) return null;
      final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      return apply(file, json);
    });
  }

  /// Retires only the admitted durable lifetime on the serving writer.
  Future<ConversationState> clearCurrentLifetime(String id, ConversationState expected, DateTime now) async {
    final store = _conversations;
    if (store == null || _processSessions.containsKey(id)) throw StateError('Expected a durable server session');
    return await store.mutate(id, (json) {
          final session = Session.fromJson(json);
          final current = _conversationState(json);
          if (current.revision != expected.revision) {
            throw ConversationRevisionMismatch(expected.revision, current.revision);
          }
          if (expected.lifetime != current.lifetime ||
              session.type == SessionType.archive ||
              session.channelKey != null) {
            throw StateError('The selected session lifetime cannot be cleared');
          }
          final pending = current.beginClear(now);
          final state = pending.finishClear();
          final next = _sessionMeta(_conversationStateSession(session, pending), null)
            ..['conversationState'] = state.toJson();
          json
            ..clear()
            ..addAll(next);
          return state;
        }, retire: true) ??
        (throw StateError('Session does not exist: $id'));
  }

  /// Atomically replaces the session's ordinary-conversation state.
  Future<void> updateConversationState(
    String id,
    ConversationState state, {
    ({ConversationSubmissionClaim claim, String metadata})? original,
  }) async {
    if (!isValidUuid(id)) throw ArgumentError('Invalid session ID');
    if (_processSessions[id] case final session?) {
      _processConversationStates[id] = state;
      _processSessions[id] = _conversationStateSession(session, state);
      return;
    }
    bool update(Map<String, dynamic> json) {
      final session = _conversationStateSession(Session.fromJson(json), state);
      if (state.clearing) {
        for (final field in [
          ..._privateFields,
          'settledAt',
          'readMessageCursor',
          'attentionReadEventId',
          'dismissedAttentionEventIds',
          'titleProvenance',
          'automaticTitleAttempted',
        ]) {
          json.remove(field);
        }
      }
      json.addAll(session.toJson());
      json['conversationState'] = state.toJson();
      return true;
    }

    if (_conversations case final store?) {
      final result = await store.mutate(
        id,
        update,
        original: original,
        dispatchOnly: state.dispatchOnly,
        records: state.changedRecords,
      );
      if (result == null) throw StateError('Session does not exist: $id');
      return;
    }
    final metaFile = File(p.join(baseDir, id, 'meta.json'));
    if (!metaFile.existsSync()) throw StateError('Session does not exist: $id');
    await _repoLock.acquire(metaFile.path, () async {
      final json = jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>;
      update(json);
      await atomicWriteJson(metaFile, json);
    });
  }

  Session _conversationStateSession(Session session, ConversationState state) {
    final updatedAt = DateTime.now();
    if (!state.clearing) return session.copyWith(updatedAt: updatedAt);
    final automaticTitle =
        session.titleProvenance == SessionTitleProvenance.automaticFallback ||
        session.titleProvenance == SessionTitleProvenance.automaticGenerated;
    return session.copyWith(
      updatedAt: updatedAt,
      settledAt: null,
      readMessageCursor: 0,
      attentionReadEventId: null,
      dismissedAttentionEventIds: const [],
      title: automaticTitle ? null : session.title,
      titleProvenance: automaticTitle ? null : session.titleProvenance,
      titleRevision: session.titleRevision + 1,
      automaticTitleAttempted: false,
    );
  }

  /// Atomically updates inbox metadata and advances the conversation revision.
  /// On the installed server the returned state is a dispatch view without display records.
  Future<({Session session, ConversationState state})> updateInboxMetadata({
    required String id,
    required int expectedConversationRevision,
    DateTime? settledAt,
    bool clearSettledAt = false,
    int? readMessageCursor,
    String? attentionReadEventId,
    List<String>? dismissedAttentionEventIds,
  }) async {
    if (!isValidUuid(id)) throw ArgumentError('Invalid session ID');
    ({Session session, ConversationState state}) change(Session session, ConversationState state) {
      if (state.revision != expectedConversationRevision) {
        throw ConversationRevisionMismatch(expectedConversationRevision, state.revision);
      }
      final nextState = state.bumpRevision();
      final boundedDismissed = dismissedAttentionEventIds == null
          ? null
          : dismissedAttentionEventIds.length <= maxDismissedAttentionEventIds
          ? List<String>.of(dismissedAttentionEventIds, growable: false)
          : dismissedAttentionEventIds.sublist(dismissedAttentionEventIds.length - maxDismissedAttentionEventIds);
      final nextSession = session.copyWith(
        settledAt: clearSettledAt ? null : settledAt ?? session.settledAt,
        readMessageCursor: readMessageCursor == null
            ? null
            : readMessageCursor < session.readMessageCursor
            ? session.readMessageCursor
            : readMessageCursor,
        attentionReadEventId: attentionReadEventId ?? session.attentionReadEventId,
        dismissedAttentionEventIds: boundedDismissed,
        updatedAt: DateTime.now().toUtc(),
      );
      return (session: nextSession, state: nextState);
    }

    if (_processSessions[id] case final session?) {
      if (_processEndStates[id] != 'active') throw StateError('Session is not active: $id');
      final next = change(session, _processConversationStates[id]!);
      _processSessions[id] = next.session;
      _processConversationStates[id] = next.state;
      return next;
    }
    ({Session session, ConversationState state}) update(Map<String, dynamic> json) {
      final next = change(Session.fromJson(json), _conversationState(json, dispatchOnly: _conversations != null));
      final data = _sessionMeta(next.session, json)..['conversationState'] = next.state.toJson();
      json
        ..clear()
        ..addAll(data);
      return next;
    }

    if (_conversations case final store?) {
      return await store.mutate(id, update, dispatchOnly: true) ?? (throw StateError('Session does not exist: $id'));
    }
    final metaFile = File(p.join(baseDir, id, 'meta.json'));
    return _repoLock.acquire(metaFile.path, () async {
      if (!metaFile.existsSync()) throw StateError('Session does not exist: $id');
      final json = jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>;
      final next = update(json);
      await atomicWriteJson(metaFile, json);
      return next;
    });
  }

  /// Types that cannot be deleted (system-managed sessions).
  static const protectedTypes = {SessionType.main, SessionType.channel, SessionType.cron, SessionType.task};

  Future<int> deleteSession(String id) {
    if (!isValidUuid(id)) return Future.value(0);
    return _repoLock.acquire(p.join(baseDir, '.session_keys.json'), () => _deleteSessionLocked(id));
  }

  Future<int> _deleteSessionLocked(String id, {Session? expiredCron, bool Function(Session)? protected}) async {
    final process = _processSessions.remove(id);
    if (process != null) {
      _processConversationStates.remove(id);
      _processEndStates.remove(id);
      _notify(() => _observer?.onSessionDeleting(id, process));
      eventBus?.fire(
        SessionEndedEvent(
          sessionId: id,
          sessionKey: process.channelKey,
          sessionType: process.type.name,
          timestamp: DateTime.now(),
        ),
      );
      return 1;
    }
    if (_conversations case final store?) {
      final deleted = await store.delete(id, expiredCron: expiredCron, protected: protected);
      if (deleted == null) return 0;
      _notify(() => _observer?.onSessionDeleting(id, deleted));
      eventBus?.fire(
        SessionEndedEvent(
          sessionId: id,
          sessionKey: deleted.channelKey,
          sessionType: deleted.type.name,
          timestamp: DateTime.now(),
        ),
      );
      return 1;
    }
    final indexFile = File(p.join(baseDir, '.session_keys.json'));
    final keyIndex = await _readKeyIndex(indexFile) ?? {};
    final metaFile = File(p.join(baseDir, id, 'meta.json'));
    final exists = metaFile.existsSync();
    final sessionForEvent = exists
        ? await _repoLock.acquire(metaFile.path, () => _deleteSessionFiles(id, metaFile))
        : null;
    final originalLength = keyIndex.length;
    keyIndex.removeWhere((_, sessionId) => sessionId == id);
    if (keyIndex.length != originalLength) await atomicWriteJson(indexFile, keyIndex);
    if (!exists) return 0;
    _notify(() => _observer?.onSessionDeleting(id, sessionForEvent));
    eventBus?.fire(
      SessionEndedEvent(
        sessionId: id,
        sessionKey: sessionForEvent?.channelKey,
        sessionType: sessionForEvent?.type.name ?? 'unknown',
        timestamp: DateTime.now(),
      ),
    );
    return 1;
  }

  Future<Session?> _deleteSessionFiles(String id, File metaFile) async {
    Session? sessionForEvent;
    try {
      final json = jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>;
      final session = Session.fromJson(json);
      if (protectedTypes.contains(session.type)) {
        throw StateError('Cannot delete ${session.type.name} session');
      }
      sessionForEvent = session;
    } catch (e) {
      if (e is StateError) rethrow;
      // Malformed meta — allow delete
    }
    final dir = Directory(p.join(baseDir, id));
    await dir.delete(recursive: true);
    return sessionForEvent;
  }

  /// Resolves the authoritative persistence boundary for storage consumers.
  Future<ConversationRetention?> retentionFor(String id) async {
    if (_processSessions.containsKey(id)) return ConversationRetention.process;
    if (_conversations case final store?) return await store.exists(id) ? ConversationRetention.durable : null;
    return (await getSession(id))?.retention;
  }

  /// Current explicit-end state for a process-retained conversation.
  String? temporaryEndState(String id) => _processEndStates[id];

  void markTemporaryEnding(String id) {
    if (_processSessions.containsKey(id)) _processEndStates[id] = 'ending';
  }

  void markTemporaryEndFailed(String id) {
    if (_processSessions.containsKey(id)) _processEndStates[id] = 'end_failed';
  }

  void _notify(void Function() notification) {
    try {
      notification();
    } catch (error, stackTrace) {
      _log.warning('Session observer failed: $error', error, stackTrace);
    }
  }

  Future<void> _writeSessionMeta(File metaFile, Session session) async {
    await _repoLock.acquire(metaFile.path, () async {
      final existing = metaFile.existsSync()
          ? jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>
          : <String, dynamic>{};
      await atomicWriteJson(metaFile, _sessionMeta(session, existing));
    });
  }

  static Map<String, dynamic> _sessionMeta(Session session, Map<String, dynamic>? existing) => {
    ...session.toJson(),
    'conversationState': ?existing?['conversationState'],
    if (session.type != SessionType.archive)
      for (final key in _privateFields) key: ?existing?[key],
  };
}

extension CronRetention on SessionService {
  /// Retention may remove an unchanged cron route only after checking loaded
  /// jobs and outstanding effects again under the writer's session lock.
  Future<int> expireCron(Session candidate, {required bool Function(Session) protect}) async {
    if (candidate.type != SessionType.cron || protect(candidate)) return 0;
    if (_conversations == null) {
      await updateSessionType(candidate.id, SessionType.user);
      return deleteSession(candidate.id);
    }
    return _repoLock.acquire(
      p.join(baseDir, '.session_keys.json'),
      () => _deleteSessionLocked(candidate.id, expiredCron: candidate, protected: protect),
    );
  }
}
