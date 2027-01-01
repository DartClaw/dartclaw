import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_core/src/memory/memory_corpus_service.dart' show MemoryCorpusTransition;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show Message;
import 'package:dartclaw_runtime/src/api/session_summary_routes.dart';
import 'package:dartclaw_runtime/src/auth/auth_middleware.dart';
import 'package:dartclaw_runtime/src/auth/token_service.dart';
import 'package:dartclaw_runtime/src/conversation/session_findings.dart';
import 'package:dartclaw_runtime/src/conversation/turn_completion.dart';
import 'package:dartclaw_runtime/src/memory/memory_apply_service.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show seedCanonicalMemory;
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:test/test.dart';
import 'package:uuid/uuid.dart';

final class ReviewFixture {
  new _(this.root);
  final Directory root;
  late SessionService sessions;
  late MessageService messages;
  late SessionFindings service;
  late MemoryCorpusService corpus;
  late MemoryCorpusService agentCorpus;
  String get agentDir => '${root.path}/agent';
  late Handler handler;
  late String sessionId;
  late int base;
  MemoryCorpusTransition? crashAt;
  var calls = 0;
  bool invalidOutput = false;
  final inputs = <Map<String, dynamic>>[];
  bool destinationAvailable = true;
  bool notesOnly = false;
  bool useEarlierSource = false;
  Future<void> Function(MemoryCorpusTransition)? onTransition;
  Future<void> Function()? onPrefix;
  Future<void> Function()? onScan;
  Future<void> Function()? onExtract;
  Future<bool> Function()? projection;
  static const token = 'private-review-route-token';

  factory restored(Directory root, String id, PostgresConversations conversations) => ReviewFixture._(root)
    ..sessionId = id
    ..wire(conversations: conversations);

  Future<void> reopenServer(PostgresConversations conversations) async {
    await close();
    wire(conversations: conversations);
  }

  static Future<ReviewFixture> open({PostgresConversations? conversations, Directory? dataDir}) async {
    final root = dataDir ?? await Directory.systemTemp.createTemp('private-review-');
    final fixture = ReviewFixture._(root);
    addTearDown(() async {
      await fixture.close();
      if (dataDir == null) await root.delete(recursive: true);
    });
    final workspace = '${root.path}/workspace';
    await Directory(workspace).create();
    await seedCanonicalMemory(
      workspace,
      topics: const {
        'launch': ['Monday'],
      },
    );
    fixture.wire(conversations: conversations);
    fixture.sessionId = (await fixture.sessions.createSession()).id;
    await fixture.sessions.updateTitle(fixture.sessionId, 'Launch planning');
    fixture.base = (await fixture.corpus.manifest()).collectionRevision;
    await fixture.exchange('Thursday because the dependency arrives Wednesday. The venue is open.');
    return fixture;
  }

  void wire({PostgresConversations? conversations}) {
    sessions = SessionService(baseDir: '${root.path}/sessions', conversations: conversations);
    messages = conversations == null
        ? _ReviewMessages(sessions.baseDir, () async => onPrefix?.call(), () async => onScan?.call())
        : MessageService(
            baseDir: sessions.baseDir,
            conversations: conversations,
            retentionForSession: sessions.retentionFor,
          );
    corpus = MemoryCorpusService(
      workspaceDir: '${root.path}/workspace',
      transitionHook: (transition, _) async {
        await onTransition?.call(transition);
        if (transition == crashAt) {
          crashAt = null;
          throw MemoryCorpusSimulatedCrash(transition);
        }
      },
    );
    agentCorpus = MemoryCorpusService(workspaceDir: agentDir);
    service = SessionFindings(
      sessions: sessions,
      messages: messages,
      channelScope: (source, turn) => destinationAvailable && turn.senderId == 'actor-blair' ? 'granted' : null,
      corpusFor: (session) {
        if (!destinationAvailable) return null;
        return session.workspace == null ? corpus : agentCorpus;
      },
      projectionCurrent: (_) async => await projection?.call() ?? false,
      extract: (session, _, serialized, _, _) async {
        calls++;
        await onExtract?.call();
        final input = jsonDecode(serialized) as Map<String, dynamic>;
        inputs.add(input);
        if (invalidOutput) return FindingsExtraction(payload: {'changes': 'invalid'});
        final supplied = (input['new_originals'] as List).cast<Map<String, dynamic>>().where(
          (row) => row['role'] == 'user',
        );
        final source = (useEarlierSource ? supplied.first : supplied.last)['message_id'] as String;
        final entry = (await (session.workspace == null ? corpus : agentCorpus).readCorpus()).topics
            .firstWhere((topic) => topic.topic == 'launch')
            .entries
            .first;
        return FindingsExtraction(
          payload: {
            'findings': [
              {
                'kind': 'open_question',
                'text': 'Which venue?',
                'sources': [source],
              },
            ],
            'changes': [
              if (!notesOnly && input['private_base'] != null) ...[
                {
                  'entry_id': entry.id,
                  'topic': 'launch',
                  'summary': 'Confirmed launch day',
                  'after': 'Thursday',
                  'reason': 'Dependency arrives Wednesday.',
                  'sources': [source],
                },
                {
                  'entry_id': null,
                  'topic': 'actions',
                  'summary': 'Assigned action',
                  'after': 'Book the room',
                  'reason': 'The operator owns the booking.',
                  'sources': [source],
                },
              ],
            ],
          },
        );
      },
    );
    final router = Router();
    registerSessionSummaryRoutes(router, service);
    handler = const Pipeline()
        .addMiddleware(
          authMiddleware(
            tokenService: TokenService(token: token),
            gatewayToken: token,
          ),
        )
        .addHandler(router.call);
  }

  Future<void> close() async {
    await agentCorpus.close();
    await corpus.close();
    await messages.dispose();
  }

  Future<void> reopen() async {
    await close();
    wire();
  }

  Future<String> exchange(String text, {String? inSession, String? scope}) async {
    final id = inSession ?? sessionId;
    final original = await request(id, text);
    await complete(id, original, scope: scope);
    return original;
  }

  Future<String> request(String id, String text) async {
    final requestId = const Uuid().v4();
    final original = await messages.insertMessageWithIdentity(
      sessionId: id,
      messageId: requestId,
      createdAt: DateTime.now(),
      admission: (turnId: 'turn-$requestId', submissionId: requestId, revisionId: requestId, intent: 'message'),
      role: 'user',
      content: text,
      metadata: '{"senderId":"actor-blair","senderDisplayName":"Blair"}',
    );
    return original.id;
  }

  Future<void> complete(String id, String requestId, {String? scope}) async {
    await TurnCompletion.persistSuccess(
      messages,
      sessionId: id,
      requestId: requestId,
      turnId: 'turn-$requestId',
      answer: 'Confirmed this update.',
      channelReplayScope: scope,
    );
  }

  Future<({int status, Map<String, dynamic> json})> call(
    String method,
    String path, {
    Map<String, dynamic>? body,
    bool authenticated = true,
  }) async {
    final response = await handler(
      Request(
        method,
        Uri.parse('http://localhost$path'),
        headers: {
          if (authenticated) 'authorization': 'Bearer $token',
          if (body != null) 'content-type': 'application/json',
        },
        body: body == null ? null : jsonEncode(body),
      ),
    );
    final text = await response.readAsString();
    return (
      status: response.statusCode,
      json: text.startsWith('{') ? jsonDecode(text) as Map<String, dynamic> : <String, dynamic>{},
    );
  }

  String reviewPath(String id) => '/api/sessions/$sessionId/private-reviews/$id';

  Future<Map<String, dynamic>> prepare() async {
    final prepared = await call('POST', '/api/sessions/$sessionId/summary');
    final summary = prepared.json['summary'] as Map<String, dynamic>;
    final opened = await call('GET', reviewPath(summary['review_id'] as String));
    expect(opened.status, 200);
    return opened.json;
  }

  Future<({int status, Map<String, dynamic> json})> decide(
    Map<String, dynamic> review, {
    String action = 'approve',
    Map<String, dynamic> patch = const {},
    bool authenticated = true,
  }) => call(
    'POST',
    '${reviewPath(review['id'] as String)}/decision',
    authenticated: authenticated,
    body: {'action': action, 'decision': review['decision'], ...patch},
  );

  Future<List<String>> get values async => [
    for (final topic in (await corpus.readCorpus()).topics)
      for (final entry in topic.entries) entry.content,
  ]..sort();

  Future<Map<String, dynamic>> scheduledDecision(int index) async {
    final fixture = this;
    final next = await fixture.service.prepare(
      fixture.sessionId,
      scheduled: true,
      scheduledExtract: (session, state, input, provenance, check) async {
        final reply = await fixture.service.extract(session, state, input, provenance, check);
        final changes = (reply.payload!['changes'] as List).cast<Map<String, dynamic>>();
        changes.first['after'] = 'Decision $index';
        return FindingsExtraction(
          payload: {
            ...reply.payload!,
            'changes': [changes.first],
          },
        );
      },
    );
    final current = await fixture.service.reviewDetail(fixture.sessionId, next.summary!.reviewId!);

    return current!;
  }

  Future<void> otherEdit({String outcome = 'committed'}) async {
    final revision = (await corpus.manifest()).collectionRevision;
    final result = await MemoryApplyService(corpus: corpus, reconcileIndex: (_, _, _, _, _) {}).apply(
      {
        'expectedRevision': revision,
        'operations': [
          {'kind': 'add', 'correlationId': 'other-edit', 'topic': 'notes', 'content': 'Unrelated edit'},
        ],
      },
      userId: 'owner',
      provenance: MemorySourceRef(sourceLocator: 'operator edit', caller: 'owner'),
    );
    expect(result['canonicalOutcome'], outcome);
  }
}

final class _ReviewMessages(
  String baseDir,
  final Future<void> Function() onPrefix,
  final Future<void> Function() onScan,
) extends MessageService {
  this : super(baseDir: baseDir);

  @override
  Future<List<Message>> getMessagesPrefix(String sessionId, {required int count}) async {
    await onPrefix();
    return super.getMessagesPrefix(sessionId, count: count);
  }

  @override
  Stream<Message> scanMessages(String sessionId, {required int maxBytes}) async* {
    await onScan();
    yield* super.scanMessages(sessionId, maxBytes: maxBytes);
  }
}
