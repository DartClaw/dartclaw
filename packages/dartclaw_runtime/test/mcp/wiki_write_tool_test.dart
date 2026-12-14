import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart'
    show McpCaller, McpCallerContext, McpCallerIdentity, McpCallerPolicy;
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeGuard, InMemoryTemporalKnowledgeGraphService;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../guard_audit_test_support.dart';

Future<Map<String, dynamic>> _call(
  McpProtocolHandler handler,
  String name, [
  Map<String, dynamic> arguments = const {},
]) async {
  final raw = await handler.handleRequest(
    jsonEncode({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'tools/call',
      'params': {'name': name, 'arguments': arguments},
    }),
  );
  return jsonDecode(raw!) as Map<String, dynamic>;
}

Map<String, dynamic> _result(Map<String, dynamic> response) {
  expect(response['error'], isNull, reason: 'a tool refusal must be a JSON-RPC success carrying isError');
  return response['result'] as Map<String, dynamic>;
}

String _text(Map<String, dynamic> result) =>
    ((result['content'] as List).single as Map<String, dynamic>)['text'] as String;

Map<String, dynamic> _payload(Map<String, dynamic> result) => jsonDecode(_text(result)) as Map<String, dynamic>;

/// A body long enough that a short replacement breaches the store's shrink
/// floor rather than merely differing from it.
String _longBody(String marker) =>
    List.generate(40, (index) => '$marker line $index with enough text to count.').join('\n');

void main() {
  late Directory tempDir;
  late WikiPageStore wiki;
  late KnowledgeReadAuthority authority;
  late RecordingGuardAuditLogger audit;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_wiki_write_tool_');
    wiki = WikiPageStore(workspaceDir: tempDir.path);
    audit = RecordingGuardAuditLogger();
    authority = KnowledgeReadAuthority(kg: InMemoryTemporalKnowledgeGraphService(), mcpClients: const []);
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  McpProtocolHandler handlerWith({
    GuardChain? chain,
    GuardAuditLogger? sink,
    Future<ToolResult?> Function(McpCallerContext context)? contextualWriteGuard,
  }) =>
      McpProtocolHandler(guardChain: chain, auditLogger: sink)
        ..registerTool(WikiWriteTool(wiki: wiki, authority: authority, contextualWriteGuard: contextualWriteGuard));

  McpProtocolHandler passingHandler() => handlerWith(
    chain: GuardChain(guards: [FakeGuard.pass()]),
    sink: audit,
  );

  File pageFile(String slug) => File(p.join(tempDir.path, 'wiki', '$slug.md'));

  List<(String, String)> auditRows() => [for (final entry in audit.entries) (entry.tool ?? '', entry.decision ?? '')];

  test('restricted rows get the same wiki refusal for existing and missing slugs', () async {
    final rawPage = pageFile('sales-plan');
    rawPage.parent.createSync(recursive: true);
    rawPage.writeAsStringSync('---\ndomains: [sales]\n---\n# Sales plan\n');
    final stored = rawPage.readAsBytesSync();
    final rows = GroupConfigResolver.fromChannelEntries(
      {
        ChannelType.slack: GroupEntry.parseList([
          {
            'id': 'C0ENG',
            'agent': 'eng-helper',
            'domains': ['eng'],
          },
        ], field: 'slack.group_allowlist'),
      },
      dms: {
        ChannelType.slack: const [GroupEntry(id: 'U0ANA')],
      },
    );
    final scoped = WikiWriteTool(
      wiki: wiki,
      authority: KnowledgeReadAuthority(
        kg: InMemoryTemporalKnowledgeGraphService(),
        mcpClients: [],
        allowlistRows: rows,
      ),
      contextualWriteGuard: (caller) async {
        expect(caller.turn?.senderId, 'admin');
        return null;
      },
    );
    McpCallerContext caller(AllowlistKind kind, String id) => McpCallerContext(
      authorityId: 'fixture',
      sourceEvent: 'test',
      turn: TurnProvenance.channel(
        channelType: ChannelType.slack,
        sessionKey: 'test',
        senderId: 'admin',
        admittingRow: AllowlistRowRef(ChannelType.slack, kind, id),
      ),
    );
    Future<ToolResult> write(String slug, McpCallerContext callerContext) => scoped.callWithContext({
      'slug': slug,
      'title': 'Fresh notes',
      'body': 'New content.',
      'sources': ['inbox/note.md'],
    }, callerContext);

    final filtered = caller(AllowlistKind.group, 'C0ENG');
    final hidden = await write('sales-plan', filtered) as ToolResultError;
    final absent = await write('fresh-notes', filtered) as ToolResultError;
    expect(hidden.message, absent.message);
    expect(hidden.message, contains('channel:slack:group:C0ENG'));
    final unresolved = await write('fresh-notes', caller(AllowlistKind.group, 'C0GONE')) as ToolResultError;
    expect(unresolved.message, contains('channel:slack:group:C0GONE'));
    expect(rawPage.readAsBytesSync(), stored);
    expect(pageFile('fresh-notes').existsSync(), isFalse);

    final allowed = await write('fresh-notes', caller(AllowlistKind.dm, 'U0ANA')) as ToolResultText;
    expect(jsonDecode(allowed.content), {
      'slug': 'fresh-notes',
      'outcome': 'created',
      'path': 'wiki/fresh-notes.md',
      'sources': ['inbox/note.md'],
    });
    expect(pageFile('fresh-notes').existsSync(), isTrue);
  });

  group('wiki_write domains', () {
    const args = {
      'slug': 'release-notes',
      'title': 'Release notes',
      'body': 'A synthesis of the release.',
      'sources': ['inbox/release.md'],
    };

    Map<String, Object?> frontmatter(String slug) => WikiPageStore.parseFrontmatter(
      WikiPageStore.splitFrontmatter(pageFile(slug).readAsStringSync())!.frontmatter!,
    )!;

    test('create and rewrite without domains keep the unlabelled page bytes', () async {
      final handler = McpProtocolHandler()
        ..registerTool(WikiWriteTool(wiki: wiki, authority: authority, now: () => DateTime.utc(2026, 5, 2)));
      const start = '''
---
provenance: llm-authored
sources:
  - "inbox/release.md"
''';
      const end = '''
confidence: medium
last_updated: "2026-05-02T00:00:00.000Z"
last_updated_by: "agent-tool"
contradicts: []
related: []
---
# Release notes

''';
      final page = pageFile('release-notes');

      final created = _payload(_result(await _call(handler, 'wiki_write', args)));
      expect(created['outcome'], 'created');
      expect(page.readAsBytesSync(), utf8.encode('$start${end}A synthesis of the release.\n'));

      final updated = _payload(
        _result(
          await _call(handler, 'wiki_write', {
            ...args,
            'body': 'A revised synthesis of the release.',
            'sources': ['inbox/update.md'],
          }),
        ),
      );
      expect(updated['outcome'], 'integrated');
      expect(
        page.readAsBytesSync(),
        utf8.encode('$start  - "inbox/update.md"\n${end}A revised synthesis of the release.\n'),
      );
    });

    test('adds normalized labels without changing the result keys', () async {
      final handler = passingHandler();
      final labelled = _payload(
        _result(
          await _call(handler, 'wiki_write', {
            ...args,
            'domains': [' Eng ', 'eng', 'ops'],
          }),
        ),
      );
      final unlabelled = _payload(_result(await _call(handler, 'wiki_write', {...args, 'slug': 'unlabelled'})));

      expect(labelled.keys, unorderedEquals(['slug', 'outcome', 'path', 'sources']));
      expect(unlabelled.keys, unorderedEquals(labelled.keys));
      expect(WikiSearchSource.pageDomains(pageFile('release-notes').readAsStringSync()).values, ['eng', 'ops']);
      expect(frontmatter('unlabelled'), isNot(contains('domains')));
    });

    test('an update keeps omitted labels, replaces given labels, and clears an empty set', () async {
      final handler = passingHandler();
      final created = _result(
        await _call(handler, 'wiki_write', {
          ...args,
          'domains': ['eng'],
        }),
      );
      expect(_payload(created)['outcome'], 'created');

      for (final (update, labels) in [
        ({'body': 'First revision of the release.'}, ['eng']),
        (
          {
            'body': 'Second revision of the release.',
            'domains': ['sales'],
          },
          ['sales'],
        ),
        ({'body': 'Final revision of the release.', 'domains': <String>[]}, <String>[]),
      ]) {
        final updated = _result(await _call(handler, 'wiki_write', {...args, ...update}));
        expect(_payload(updated)['outcome'], 'integrated');
        expect(WikiSearchSource.pageDomains(pageFile('release-notes').readAsStringSync()).values, labels);
      }
      expect(frontmatter('release-notes'), isNot(contains('domains')));
    });

    test('malformed labels name the value and leave new and existing pages untouched', () async {
      final handler = passingHandler();
      final created = _result(
        await _call(handler, 'wiki_write', {
          ...args,
          'domains': ['eng'],
        }),
      );
      expect(_payload(created)['outcome'], 'created');
      final before = pageFile('release-notes').readAsBytesSync();

      for (final (slug, domains, detail) in [
        ('draft', ['eng team'], 'eng team'),
        ('release-notes', ['Sales!'], 'Sales!'),
        ('draft', 'ops', 'ops'),
      ]) {
        final refused = _result(await _call(handler, 'wiki_write', {...args, 'slug': slug, 'domains': domains}));
        expect(refused['isError'], isTrue);
        expect(_text(refused), contains(detail));
      }
      expect(pageFile('draft').existsSync(), isFalse);
      expect(pageFile('release-notes').readAsBytesSync(), before);
    });

    for (final (input, value) in <(String, Object?)>[
      ('eng', 'eng'),
      ('[Sales!]', ['Sales!']),
      ('', null),
    ]) {
      test('an update preserves the invalid hand-edited value "$input"', () async {
        pageFile('release-notes')
          ..parent.createSync(recursive: true)
          ..writeAsStringSync('---\ndomains: $input\n---\n# Release notes\n\nOld summary.\n');

        final updated = _result(await _call(passingHandler(), 'wiki_write', args));

        expect(_payload(updated)['outcome'], 'integrated');
        final saved = frontmatter('release-notes');
        expect(saved, containsPair('domains', value));
        expect(WikiSearchSource.pageDomains(pageFile('release-notes').readAsStringSync()), DomainLabels.empty);
      });
    }
  });

  group('S08 wiki_write authors through the one page-store entry point', () {
    test('a first write creates the page with its provenance frontmatter', () async {
      final handler = passingHandler();

      final payload = _payload(
        _result(
          await _call(handler, 'wiki_write', {
            'slug': 'dart-roadmap',
            'title': 'Dart Roadmap',
            'body': _longBody('roadmap'),
            'sources': ['inbox/roadmap.md', 'https://dart.dev/roadmap'],
            'confidence': 'high',
          }),
        ),
      );

      expect(payload['slug'], 'dart-roadmap');
      expect(payload['outcome'], WikiPageOutcome.created.name);
      expect(payload['path'], 'wiki/dart-roadmap.md');

      // Frontmatter is the store's to emit; the page must carry the provenance,
      // sources and confidence any ingested page would carry.
      final stored = pageFile('dart-roadmap').readAsStringSync();
      final frontmatter = WikiPageStore.parseFrontmatter(WikiPageStore.splitFrontmatter(stored)!.frontmatter!)!;
      expect(frontmatter['provenance'], 'llm-authored');
      expect(frontmatter['confidence'], 'high');
      expect(WikiPageStore.frontmatterSources(frontmatter['sources']), [
        'inbox/roadmap.md',
        'https://dart.dev/roadmap',
      ]);
      expect(frontmatter['last_updated_by'], wikiWritePrincipal);
      expect(stored, contains('# Dart Roadmap'));
      expect(auditRows(), [('wiki_write', 'allow')]);
    });

    test('a slug escaping the wiki root is refused and writes no page anywhere', () async {
      final handler = passingHandler();

      final result = _result(
        await _call(handler, 'wiki_write', {
          'slug': '../../etc/passwd',
          'title': 'Passwd',
          'body': _longBody('escape'),
          'sources': ['inbox/escape.md'],
        }),
      );

      expect(result['isError'], isTrue);
      final payload = _payload(result);
      expect(payload['reason'], 'slug_refused');
      expect(payload['message'], contains('contained in the wiki directory'));

      // The store sanitizes rather than throws, so the refusal is what stops a
      // page being written under the reduced slug instead of the asked-for one.
      expect(pageFile('etc-passwd').existsSync(), isFalse);
      expect(File(p.join(tempDir.path, 'etc', 'passwd')).existsSync(), isFalse);
      final wikiDir = Directory(p.join(tempDir.path, 'wiki'));
      final written = wikiDir.existsSync()
          ? wikiDir.listSync().map((entry) => p.basename(entry.path)).toSet()
          : <String>{};
      expect(written.difference({'README.md'}), isEmpty);
    });

    test('a body under the store shrink floor is refused and the stored page is left byte-identical', () async {
      final handler = passingHandler();
      _result(
        await _call(handler, 'wiki_write', {
          'slug': 'dart-roadmap',
          'title': 'Dart Roadmap',
          'body': _longBody('roadmap'),
          'sources': ['inbox/roadmap.md'],
        }),
      );
      final before = pageFile('dart-roadmap').readAsBytesSync();

      final result = _result(
        await _call(handler, 'wiki_write', {
          'slug': 'dart-roadmap',
          'title': 'Dart Roadmap',
          'body': 'Roadmap is now short.',
          'sources': ['inbox/summary.md'],
        }),
      );

      expect(result['isError'], isTrue);
      final payload = _payload(result);
      expect(payload['reason'], 'shrink_floor');
      expect(payload['message'], contains('refused a merge shrinking it'));
      expect(payload['required_bytes'], greaterThan(payload['merged_bytes'] as int));
      expect(pageFile('dart-roadmap').readAsBytesSync(), before);
    });

    test('rewriting a stored page with a full-length body replaces it as an integration', () async {
      final handler = passingHandler();
      _result(
        await _call(handler, 'wiki_write', {
          'slug': 'dart-roadmap',
          'title': 'Dart Roadmap',
          'body': _longBody('roadmap'),
          'sources': ['inbox/roadmap.md'],
        }),
      );

      final payload = _payload(
        _result(
          await _call(handler, 'wiki_write', {
            'slug': 'dart-roadmap',
            'title': 'Dart Roadmap',
            'body': _longBody('revised'),
            'sources': ['inbox/revision.md'],
          }),
        ),
      );

      expect(payload['outcome'], WikiPageOutcome.integrated.name);
      final stored = pageFile('dart-roadmap').readAsStringSync();
      expect(stored, contains('revised line 0'));
      expect(stored, isNot(contains('roadmap line 0')));
      // The store's sources union is inherited unchanged.
      final frontmatter = WikiPageStore.parseFrontmatter(WikiPageStore.splitFrontmatter(stored)!.frontmatter!)!;
      expect(WikiPageStore.frontmatterSources(frontmatter['sources']), ['inbox/roadmap.md', 'inbox/revision.md']);
    });
  });

  group('the dispatch seam guards and audits the tool', () {
    test('a blocking guard refuses the call without the tool running', () async {
      final handler = handlerWith(
        chain: GuardChain(guards: [FakeGuard.block('wiki writes denied')]),
        sink: audit,
      );

      final result = _result(
        await _call(handler, 'wiki_write', {
          'slug': 'dart-roadmap',
          'title': 'Dart Roadmap',
          'body': _longBody('roadmap'),
          'sources': ['inbox/roadmap.md'],
        }),
      );

      expect(result['isError'], isTrue);
      expect(_text(result), contains('wiki writes denied'));
      // The tool never ran, so the store was never even bootstrapped.
      expect(pageFile('dart-roadmap').existsSync(), isFalse);
      expect(auditRows(), [('wiki_write', 'deny')]);
    });

    test('a temporary caller is refused before the page store writes', () async {
      final base = handlerWith(
        contextualWriteGuard: (context) async => context.sessionId == 'temporary-session'
            ? const ToolResult.error('Temporary conversations cannot write durable knowledge')
            : null,
      );
      final handler = base.forCaller(
        McpCaller(
          identity: () =>
              const McpCallerIdentity(authorityId: 'agent:main', sessionId: 'temporary-session', agentId: 'main'),
          policy: const _AllowWikiWrite(),
          guardsAsCaller: true,
        ),
      );

      final result = _result(
        await _call(handler, 'wiki_write', {
          'slug': 'temporary-marker',
          'title': 'Temporary Marker',
          'body': _longBody('temporary'),
          'sources': ['temporary-session'],
        }),
      );

      expect(result['isError'], isTrue);
      expect(_text(result), contains('Temporary conversations cannot write durable knowledge'));
      expect(pageFile('temporary-marker').existsSync(), isFalse);
    });
  });

  group('the declared argument contract is enforced', () {
    const cases = <({Map<String, dynamic> arguments, String message})>[
      (arguments: {'title': 'T', 'body': 'B', 'sources': <String>[]}, message: 'slug is required'),
      (arguments: {'slug': 's', 'body': 'B', 'sources': <String>[]}, message: 'title is required'),
      (arguments: {'slug': 's', 'title': 'T', 'sources': <String>[]}, message: 'body is required'),
      (arguments: {'slug': 's', 'title': 'T', 'body': 'B'}, message: 'sources is required'),
      (
        arguments: {'slug': 's', 'title': 'T', 'body': 'B', 'sources': 'inbox/one.md'},
        message: 'sources must be an array',
      ),
      (
        arguments: {
          'slug': 's',
          'title': 'T',
          'body': 'B',
          'sources': [7],
        },
        message: 'sources entries must be non-empty strings',
      ),
      (
        arguments: {'slug': 's', 'title': 'T', 'body': '   ', 'sources': <String>[]},
        message: 'body must be a non-empty string',
      ),
      (
        arguments: {'slug': 's', 'title': 'T', 'body': 'B', 'sources': <String>[], 'confidence': 'certain'},
        message: 'confidence must be one of: low, medium, high',
      ),
    ];

    for (final testCase in cases) {
      test(testCase.message, () async {
        final result = _result(await _call(passingHandler(), 'wiki_write', testCase.arguments));

        expect(result['isError'], isTrue);
        expect(_payload(result)['reason'], 'invalid_request');
        expect(_payload(result)['message'], testCase.message);
        // Fail-closed means the refused call also left nothing behind.
        expect(pageFile('s').existsSync(), isFalse);
      });
    }
  });

  group('read/write classification', () {
    test('wiki_write is write-classified and declares a closed schema', () {
      final handler = passingHandler();
      expect(handler.toolAccess, containsPair('wiki_write', McpToolAccess.write));

      final schema = WikiWriteTool(wiki: wiki, authority: authority).inputSchema;
      expect(schema['additionalProperties'], false);
      // Provenance is the store's to decide; a model-supplied one would let a
      // tool-authored page claim the search-trusted tier.
      expect((schema['properties'] as Map).keys, isNot(contains('provenance')));
    });
  });
}

final class _AllowWikiWrite implements McpCallerPolicy {
  const new();

  @override
  bool allows(String toolName) => toolName == 'wiki_write';

  @override
  void onDenied(String toolName) {}
}
