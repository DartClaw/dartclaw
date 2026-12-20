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

/// Manages session CRUD operations backed by NDJSON file storage.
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
    this.eventBus,
    RepoLock? repoLock,
    SessionServiceObserver? observer,
    this.maxProcessSessions = 32,
  }) : _repoLock = repoLock ?? RepoLock(),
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
    SessionType type = SessionType.user,
    ConversationRetention retention = ConversationRetention.durable,
    String? channelKey,
    String? provider,
    String? securityProfile,
    ExecutionMode? executionMode,
    AgentWorkspace? workspace,
  }) async {
    if (!isValidUuid(id)) throw ArgumentError.value(id, 'id', 'must be a UUID');
    final existing = await getSession(id);
    if (existing != null) {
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
    final now = DateTime.now();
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
      eventBus?.fire(
        SessionCreatedEvent(sessionId: session.id, sessionKey: channelKey, sessionType: type.name, timestamp: now),
      );
      return session;
    }
    final dir = Directory(p.join(baseDir, id));
    await dir.create(recursive: true);
    await atomicWriteJson(File(p.join(dir.path, 'meta.json')), session.toJson());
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
    final metaFile = File(p.join(baseDir, id, 'meta.json'));
    if (!metaFile.existsSync()) return null;
    final json = jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>;
    return Session.fromJson(json);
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
    if (dir.existsSync()) {
      await for (final entity in dir.list()) {
        if (entity is! Directory) continue;
        final name = p.basename(entity.path);
        if (!isValidUuid(name)) continue;
        final metaFile = File(p.join(entity.path, 'meta.json'));
        if (!metaFile.existsSync()) continue;
        try {
          final json = jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>;
          final session = Session.fromJson(json);
          if (session.type == SessionType.task && !includeTaskSessions && !taskRequested) continue;
          if (session.type == SessionType.logicalAgent && !logicalAgentRequested) continue;
          if (type != null && session.type != type) continue;
          if (types != null && !types.contains(session.type)) continue;
          sessions.add(session);
        } catch (e) {
          _log.fine('Skipping malformed session dir: $e');
        }
      }
    }
    for (final session in _processSessions.values) {
      if (session.type == SessionType.task && !includeTaskSessions && !taskRequested) continue;
      if (session.type == SessionType.logicalAgent && !logicalAgentRequested) continue;
      if (type != null && session.type != type) continue;
      if (types != null && !types.contains(session.type)) continue;
      sessions.add(session);
    }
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

  Future<Session?> _mutateSession(String id, Session? Function(Session session) mutate) async {
    if (!isValidUuid(id)) return null;
    final process = _processSessions[id];
    if (process != null) {
      final updated = mutate(process);
      if (updated != null) _processSessions[id] = updated;
      return updated;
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

  Future<ChannelDmRoute?> _changeChannelDmRoute(
    String id, {
    required ChannelDmRoute? observed,
    bool created = false,
  }) async {
    if (!isValidUuid(id)) return null;
    final file = File(p.join(baseDir, id, 'meta.json'));
    return _repoLock.acquire(file.path, () async {
      if (!await file.exists()) return null;
      final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      if (json['type'] != SessionType.channel.name) return null;
      final recorded = switch (json[_dmRouteKey]) {
        {'row': final String ref, 'recipientId': final String recipientId} => (
          row: AllowlistRowRef.parse(ref),
          recipientId: recipientId,
        ),
        _ => null,
      };
      if (observed == null) return recorded;
      if (created) {
        json[_dmRouteKey] = {'row': observed.row.id, 'recipientId': observed.recipientId};
        await atomicWriteJson(file, json);
        return observed;
      }
      // A lifetime with mixed routes or unknown history can never regain single-route evidence.
      if (recorded != null && recorded != observed) {
        json.remove(_dmRouteKey);
        await atomicWriteJson(file, json);
      }
      return null;
    });
  }

  /// Returns the active session mapped to [key], without creating one.
  Future<Session?> getByKey(String key) {
    return _repoLock.acquire(p.join(baseDir, '.session_keys.json'), () async {
      final keyIndex = await _readKeyIndex(File(p.join(baseDir, '.session_keys.json'))) ?? await _recoverMissingKeys();
      final id = keyIndex[key];
      if (id == null) return null;
      final session = await getSession(id);
      if (session == null || session.type == SessionType.archive || !_matchesKey(session, id, key)) return null;
      return session;
    });
  }

  // The index alone cannot authorize adopting a private conversation into a channel.
  static bool _matchesKey(Session session, String id, String key) => session.id == id && session.channelKey == key;

  /// Removes the deterministic mapping for [key] without deleting its session.
  Future<void> removeKeyMapping(String key) {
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

    final storedIndex = await _readKeyIndex(indexFile);
    final keyIndex = storedIndex ?? await _recoverMissingKeys();

    final existingId = keyIndex[key];
    if (existingId != null) {
      final session = await getSession(existingId);
      if (session != null && session.type != SessionType.archive) {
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
        if (storedIndex == null) await atomicWriteJson(indexFile, keyIndex);
        if (dmRoute != null) await _changeChannelDmRoute(session.id, observed: dmRoute);
        // A null executionMode argument means "caller has no opinion" — never
        // clear a mode already pinned on disk.
        final resolvedMode = executionMode ?? session.executionMode;
        if (session.type != type ||
            session.provider != provider ||
            session.securityProfile != securityProfile ||
            session.executionMode != resolvedMode) {
          final migrated = session.copyWith(
            type: type,
            provider: provider,
            securityProfile: securityProfile,
            executionMode: resolvedMode,
          );
          await _updateSession(migrated);
          return migrated;
        }
        return session;
      }
      // Stale/archived mapping — remove and create new
      keyIndex.remove(key);
    }

    // Create new session and record mapping
    final session = await createSession(
      type: type,
      channelKey: key,
      provider: provider,
      securityProfile: securityProfile,
      executionMode: executionMode,
      workspace: workspace,
    );
    if (dmRoute != null) await _changeChannelDmRoute(session.id, observed: dmRoute, created: true);
    keyIndex[key] = session.id;
    await atomicWriteJson(indexFile, keyIndex);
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

  /// Updates session type (e.g. archive→user for resume).
  Future<Session?> updateSessionType(String id, SessionType type) async {
    if (!isValidUuid(id)) return null;
    final process = _processSessions[id];
    if (process != null) {
      if (type != SessionType.user) throw StateError('Temporary conversations cannot change type');
      return process;
    }
    final metaFile = File(p.join(baseDir, id, 'meta.json'));
    if (!metaFile.existsSync()) return null;

    final json = jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>;
    final session = Session.fromJson(json);
    final updated = session.copyWith(type: type, updatedAt: DateTime.now());
    await _writeSessionMeta(metaFile, updated);
    _notify(() => _observer?.onSessionTypeChanged(id, session.type, type));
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

  /// Reads the durable ordinary-conversation state stored with the session.
  Future<ConversationState> getConversationState(String id) async {
    if (!isValidUuid(id)) throw ArgumentError('Invalid session ID');
    final process = _processConversationStates[id];
    if (process != null) return process;
    final metaFile = File(p.join(baseDir, id, 'meta.json'));
    if (!metaFile.existsSync()) throw StateError('Session does not exist: $id');
    return _conversationState(jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>);
  }

  static ConversationState _conversationState(Map<String, dynamic> json) {
    final value = json['conversationState'];
    if (value == null) return ConversationState();
    if (value is! Map) throw const FormatException('conversationState must be an object');
    return ConversationState.fromJson(Map<String, dynamic>.from(value));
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
    return _mutateConversationMeta(id, lifetime, (file, json) async {
      final previous = json.remove(_providerContextKey);
      if (proof != null) json[_providerContextKey] = proof;
      if (proof != null || previous != null) await atomicWriteJson(file, json);
      return (previous: previous is String ? previous : null);
    });
  }

  /// Reads a private artifact in the session's active durable lifetime.
  Future<Map<String, dynamic>?> readConversationArtifact(String id, int lifetime, ConversationArtifact kind) =>
      _mutateConversationMeta<Map<String, dynamic>?>(
        id,
        lifetime,
        (_, json) async => json[kind.name] as Map<String, dynamic>?,
      );

  /// Commits a fenced artifact mutation without recreating a retired session or overwriting another attempt.
  Future<bool> writeConversationArtifact(
    String id,
    int lifetime,
    ConversationArtifact kind, {
    required String? generation,
    required Map<String, dynamic> next,
    required bool Function() stillAllowed,
  }) async =>
      await _mutateConversationMeta(id, lifetime, (file, json) async {
        final old = json[kind.name] as Map<String, dynamic>?;
        if (old?['generation'] != generation || !stillAllowed()) return false;
        json[kind.name] = next;
        secureWriteFileSync(file, jsonEncode(json));
        return true;
      }) ??
      false;

  Future<T?> _mutateConversationMeta<T>(
    String id,
    int lifetime,
    Future<T> Function(File, Map<String, dynamic>) action,
  ) async {
    if (!isValidUuid(id) || _processSessions.containsKey(id)) return null;
    final file = File(p.join(baseDir, id, 'meta.json'));
    return _repoLock.acquire(file.path, () async {
      if (!await file.exists()) return null;
      final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      final state = json['conversationState'] as Map?;
      if (json['type'] == SessionType.archive.name ||
          state?['clearing'] == true ||
          (state?['lifetime'] ?? 0) != lifetime) {
        return null;
      }
      return action(file, json);
    });
  }

  /// Atomically replaces the session's ordinary-conversation state.
  Future<void> updateConversationState(String id, ConversationState state) async {
    if (!isValidUuid(id)) throw ArgumentError('Invalid session ID');
    if (_processSessions[id] case final session?) {
      _processConversationStates[id] = state;
      _processSessions[id] = _conversationStateSession(session, state);
      return;
    }
    final metaFile = File(p.join(baseDir, id, 'meta.json'));
    if (!metaFile.existsSync()) throw StateError('Session does not exist: $id');
    await _repoLock.acquire(metaFile.path, () async {
      final json = jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>;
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
    final metaFile = File(p.join(baseDir, id, 'meta.json'));
    return _repoLock.acquire(metaFile.path, () async {
      final processSession = _processSessions[id];
      final processState = _processConversationStates[id];
      final isProcess = processSession != null;

      Map<String, dynamic>? json;
      late final Session session;
      late final ConversationState state;
      if (processSession != null) {
        if (_processEndStates[id] != 'active' || processState == null) {
          throw StateError('Session is not active: $id');
        }
        session = processSession;
        state = processState;
      } else {
        if (!metaFile.existsSync()) throw StateError('Session does not exist: $id');
        json = jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>;
        session = Session.fromJson(json);
        state = _conversationState(json);
      }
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
        updatedAt: DateTime.now(),
      );
      if (isProcess) {
        _processSessions[id] = nextSession;
        _processConversationStates[id] = nextState;
      } else {
        final next = _sessionMeta(nextSession, json)..['conversationState'] = nextState.toJson();
        await atomicWriteJson(metaFile, next);
      }
      return (session: nextSession, state: nextState);
    });
  }

  /// Types that cannot be deleted (system-managed sessions).
  static const protectedTypes = {SessionType.main, SessionType.channel, SessionType.cron, SessionType.task};

  Future<int> deleteSession(String id) {
    if (!isValidUuid(id)) return Future.value(0);
    return _repoLock.acquire(p.join(baseDir, '.session_keys.json'), () => _deleteSessionLocked(id));
  }

  Future<int> _deleteSessionLocked(String id) async {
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
  Future<ConversationRetention?> retentionFor(String id) async => (await getSession(id))?.retention;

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

  Future<void> _updateSession(Session session) async {
    final metaFile = File(p.join(baseDir, session.id, 'meta.json'));
    await _writeSessionMeta(metaFile, session);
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
