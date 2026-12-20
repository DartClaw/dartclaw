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

final class ReviewFixture {
  new _(this.root);
  final Directory root;
  late SessionService sessions;
  late MessageService messages;
  late SessionFindings service;
  late MemoryCorpusService corpus;
  late Handler handler;
  late String sessionId;
  late int base;
  MemoryCorpusTransition? crashAt;
  var calls = 0;
  bool destinationAvailable = true;
  bool notesOnly = false;
  bool useEarlierSource = false;
  Future<void> Function(MemoryCorpusTransition)? onTransition;
  Future<void> Function()? onPrefix;
  Future<void> Function()? onScan;
  Future<void> Function()? onExtract;
  Future<bool> Function()? projection;
  static const token = 'private-review-route-token';

  static Future<ReviewFixture> open() async {
    final root = await Directory.systemTemp.createTemp('private-review-');
    final fixture = ReviewFixture._(root);
    addTearDown(() async {
      await fixture.close();
      await root.delete(recursive: true);
    });
    final workspace = '${root.path}/workspace';
    await Directory(workspace).create();
    await seedCanonicalMemory(
      workspace,
      topics: const {
        'launch': ['Monday'],
      },
    );
    fixture.wire();
    fixture.sessionId = (await fixture.sessions.createSession()).id;
    await fixture.sessions.updateTitle(fixture.sessionId, 'Launch planning');
    fixture.base = (await fixture.corpus.manifest()).collectionRevision;
    await fixture.exchange('Thursday because the dependency arrives Wednesday. The venue is open.');
    return fixture;
  }

  void wire() {
    sessions = SessionService(baseDir: '${root.path}/sessions');
    messages = _ReviewMessages(sessions.baseDir, () async => onPrefix?.call(), () async => onScan?.call());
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
    service = SessionFindings(
      sessions: sessions,
      messages: messages,
      corpusFor: (_) => destinationAvailable ? corpus : null,
      projectionCurrent: (_) async => await projection?.call() ?? false,
      extract: (_, _, serialized, _, _) async {
        calls++;
        await onExtract?.call();
        final input = jsonDecode(serialized) as Map<String, dynamic>;
        final supplied = (input['new_originals'] as List).cast<Map<String, dynamic>>().where(
          (row) => row['role'] == 'user',
        );
        final source = (useEarlierSource ? supplied.first : supplied.last)['message_id'] as String;
        final entry = (await corpus.readCorpus()).topics.firstWhere((topic) => topic.topic == 'launch').entries.first;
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
              if (!notesOnly) ...[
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
    await corpus.close();
    await messages.dispose();
  }

  Future<void> reopen() async {
    await close();
    wire();
  }

  Future<String> exchange(String text, {String? inSession}) async {
    final id = inSession ?? sessionId;
    final original = await messages.insertMessage(
      sessionId: id,
      role: 'user',
      content: text,
      metadata: '{"senderId":"actor-blair","senderDisplayName":"Blair"}',
    );
    await TurnCompletion.persistSuccess(
      messages,
      sessionId: id,
      requestId: original.id,
      turnId: 'turn-${original.id}',
      answer: 'Confirmed this update.',
    );
    return original.id;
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

  Future<void> otherEdit() async {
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
    expect(result['canonicalOutcome'], 'committed');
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
