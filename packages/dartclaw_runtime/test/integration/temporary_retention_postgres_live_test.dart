@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show initEmbeddedTemplates, loadDartclawConfig, resetTemplates;
import 'package:dartclaw_testing/dartclaw_testing.dart' show TestPostgresInstallation;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'team_conversations_fixture.dart';
import 'temporary_storage_probe.dart';

void main() {
  setUpAll(initEmbeddedTemplates);
  tearDownAll(resetTemplates);

  // ADR-073 keeps both originals and the attachment directory out of the temporary path.
  test('installed modes retain temporary content only in memory', () async {
    final mode = Platform.environment['DARTCLAW_TEST_SEARCH_BACKEND'];
    expect(mode, anyOf('lexical', 'hybrid'), reason: 'Choose the PostgreSQL contract lane explicitly.');
    final hybrid = mode == 'hybrid';
    final fixture = await TestPostgresInstallation.create(addTearDown, hybrid: hybrid);
    final endpoint = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => endpoint.close(force: true));
    final embedded = <String>[];
    endpoint.listen((request) async {
      final result = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
      final texts = (result['input'] as List).cast<String>();
      embedded.addAll(texts);
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({
          'data': [
            for (var index = 0; index < texts.length; index++)
              {
                'index': index,
                'embedding': [1, 0],
              },
          ],
        }),
      );
      await request.response.close();
    });
    final file = File(p.join(fixture.root.path, 'dartclaw.yaml'));
    await secureWriteFile(file, '''
data_dir: ${fixture.root.path}
database:
  url: \${DARTCLAW_DATABASE_URL}
agent:
  provider: claude
providers:
  claude:
    executable: ${Platform.resolvedExecutable}
    pool_size: 4
container:
  enabled: false
gateway:
  auth_mode: token
  token: \${FIXTURE_GATEWAY_TOKEN}
credentials:
  anthropic:
    api_key: SyntheticProviderKeyR6
${hybrid ? '''search:
  backend: hybrid
  embedding:
    provider: http
    endpoint: http://127.0.0.1:${endpoint.port}/v1/embeddings
    model: synthetic-retention
''' : ''}
''');
    DartclawConfig discover() => loadDartclawConfig(
      configPath: file.path,
      env: {
        'FIXTURE_GATEWAY_TOKEN': 'team-qualification-gateway',
        'DARTCLAW_HOME': fixture.root.path,
        'HOME': fixture.root.path,
        'DARTCLAW_DATABASE_URL': fixture.dsn,
      },
    );
    expect(discover().search.backend, mode);
    await (await fixture.open(initialize: true, hybrid: hybrid)).close();
    final observer = await fixture.observe();
    final app = TeamServe(fixture.root);
    addTearDown(app.close);
    await app.restart(backend: observer, installation: discover());
    final durable = await app.newSoloSession();
    // Start at the retention owner; the browser's create button requires a live Codex container.
    final temporary = await app.runtime.sessionService.createSession(retention: ConversationRetention.process);

    Future<Map<String, dynamic>> send(String id, String content, String payload) async {
      final upload = await app.upload(id, utf8.encode(payload), filename: '$payload.txt');
      expect(upload.statusCode, 201);
      final manifest = jsonDecode(await upload.readAsString()) as Map<String, dynamic>;
      final frame = await app.webExchange(id, content, 'reply $content', attachments: [manifest]);
      expect(frame.text, contains(payload));
      await app.settled(id);
      return manifest;
    }

    const ordinary = 'durablemarkercontrol';
    const protected = 'durablebytescontrol';
    const private = 'temporarytextmarker';
    const bytes = 'temporarybytesmarker';
    final accepted = await send(durable, ordinary, protected);
    final ephemeral = await send(temporary.id, private, bytes);
    final history = await app.runtime.messageService.getMessages(temporary.id);
    expect(history.first.content, private);
    expect(history.first.metadata, contains(ephemeral['id']));
    expect(history.last.content, 'reply $private');
    final forbidden = {
      temporary.id,
      private,
      bytes,
      base64Encode(utf8.encode(bytes)),
      for (final key in ['digest', 'id']) ephemeral[key]! as String,
      for (final message in history) message.id,
    };
    final transcript = await app.runtime.messageService.getMessages(durable);
    final original = transcript.first;
    expect(original.content, ordinary);
    expect(original.metadata, contains(accepted['id']));
    Future<void> check() async {
      await expectTemporaryAbsent(
        fixture.root,
        observer,
        forbidden,
        durableControl: ordinary,
        durableAttachment: protected,
      );
      expect(
        await observer.query('SELECT id FROM usage_events WHERE session_id=? AND reading IS NOT NULL', [durable]),
        hasLength(1),
      );
      expect(await observer.query('SELECT session_id FROM conversation_attempts'), [
        {'session_id': durable},
      ]);
      if (hybrid) {
        final vectors = await observer.query('SELECT document_id FROM conversation_vectors');
        final documents = {for (final row in vectors) row['document_id']};
        final admitted = {
          for (final message in transcript) ConversationIndexProjection.documentId(durable, message.id),
        };
        expect(documents, contains(ConversationIndexProjection.documentId(durable, original.id)));
        expect(documents.difference(admitted), isEmpty);
      }
    }

    await check();
    await app.close();
    await app.restart(backend: observer, installation: discover());
    expect((await app.call('GET', '/api/sessions/${temporary.id}/messages')).statusCode, 404);
    expect((await app.call('GET', '/api/sessions/${temporary.id}/attachments/limits')).statusCode, 404);
    expect(await app.runtime.sessionService.getSession(temporary.id), isNull);
    final resumed = await app.call('GET', '/api/sessions/$durable/messages');
    expect(resumed.statusCode, 200);
    expect(await resumed.readAsString(), contains(original.id));
    final files = app.runtime.messageService.conversations!.attachments!;
    await expectLater(files.open(temporary.id, ephemeral['id'] as String), throwsStateError);
    expect(utf8.decode((await files.open(durable, accepted['id'] as String)).bytes), protected);
    final search = PostgresFtsIndex(
      observer,
      table: PostgresFtsTable.conversationChunks,
      language: discover().database.ftsLanguage,
    );
    final matches = await search.search(ordinary, userId: 'owner');
    expect(matches.map(ConversationIndexProjection.messageIdOf), unorderedEquals(transcript.map((row) => row.id)));
    expect(await search.search(private, userId: 'owner'), isEmpty);
    if (hybrid) {
      expect(embedded.join(' '), contains(ordinary));
      for (final token in forbidden) {
        expect(embedded.join(' '), isNot(contains(token)));
      }
    } else {
      expect(embedded, isEmpty);
    }
    await app.close();
    await check();
  }, timeout: const Timeout(Duration(minutes: 2)));
}
