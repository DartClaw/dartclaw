import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/web/web_utils.dart' show handledNotFoundContextKey;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../test_utils.dart';

void main() {
  setUpAll(() async => initTemplates(await resolveTemplatesDir()));
  tearDownAll(() => resetTemplates());

  test('wiki view renders labels independently of its metadata and markdown', () async {
    final data = Directory.systemTemp.createTempSync('wiki_document_labels_');
    addTearDown(() => data.deleteSync(recursive: true));
    final kv = KvService(filePath: '${data.path}/kv.json');
    addTearDown(kv.dispose);
    final router = webRoutes(
      SessionService(baseDir: data.path),
      MessageService(baseDir: data.path),
      kvService: kv,
      config: DartclawConfig(server: ServerConfig(dataDir: data.path)),
      dataDir: data.path,
    );
    final wiki = Directory('${data.path}/workspace/wiki')..createSync(recursive: true);
    Future<Response> open(String slug) =>
        router.call(Request('GET', Uri.parse('http://localhost/knowledge/wiki/wiki/$slug.md')));

    for (final (slug, labels, expected) in [
      ('release', 'domains: [ops, eng]', ['eng', 'ops']),
      ('draft', 'domains: Eng', <String>[]),
    ]) {
      final file = File('${wiki.path}/$slug.md');
      void write(String labels) =>
          file.writeAsStringSync('---\nconfidence: high\n$labels\n---\n# Release\n\nThe owner-visible release notes.');
      write(labels);
      final result = await open(slug);
      expect(result.statusCode, 200);
      final html = await result.readAsString();
      expect(RegExp(r'class="chip-name">([^<]+)<').allMatches(html).map((m) => m[1]), expected);
      expect(html.contains('>Unlabelled<'), expected.isEmpty);
      write('');
      final unlabelled = await (await open(slug)).readAsString();
      for (final pattern in [
        r'<dl class="source-meta[^"]*"[^>]*>[\s\S]*?</dl>',
        r'<div class="msg-content" data-markdown="">[\s\S]*?</div>',
      ]) {
        final element = RegExp(pattern);
        final expected = element.firstMatch(unlabelled)?[0];
        expect(expected, isNotNull);
        expect(element.firstMatch(html)?[0], expected);
      }
    }
    final missing = await open('absent');
    expect(missing.statusCode, 404);
    expect(missing.context[handledNotFoundContextKey], isTrue);
    expect(await missing.readAsString(), contains('Wiki source not found'));
  });
}
