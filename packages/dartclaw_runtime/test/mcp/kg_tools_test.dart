import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';
import 'package:dartclaw_runtime/src/mcp/kg_tools.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:test/test.dart';

import '../guard_audit_test_support.dart';

const _steward = McpCallerContext(authorityId: mcpStewardPrincipal, sourceEvent: 'test:kg');

void main() {
  late TemporalKnowledgeGraphService kg;

  late KnowledgeReadAuthority authority;

  setUp(() {
    kg = InMemoryTemporalKnowledgeGraphService();
    authority = KnowledgeReadAuthority(
      kg: kg,
      mcpClients: [
        McpClientConfig(
          name: 'eng',
          tokenReference: 'ENG',
          token: 'eng',
          domains: DomainLabels.parse(['eng'], field: 'domains'),
        ),
      ],
    );
  });

  test('S08 kg tools add query timeline invalidate lifecycle', () async {
    final add = KgAddTool(kg: kg, authority: authority);
    final query = KgQueryTool(authority: authority);
    final timeline = KgTimelineTool(authority: authority);
    final invalidate = KgInvalidateTool(kg: kg, authority: authority);

    final addResult = await add.callWithContext({
      'entity': 'GitHub Actions',
      'predicate': 'runner',
      'value': 'ubuntu-latest',
      'valid_from': '2026-05-01T00:00:00Z',
      'source': 'wiki/ci.md',
    }, _steward);
    final addJson = jsonDecode((addResult as dynamic).content as String) as Map<String, dynamic>;
    expect(addJson['status'], 'added');

    final queryResult = await query.callWithContext({
      'entity': 'GitHub Actions',
      'predicate': 'runner',
      'as_of': '2026-05-02T00:00:00Z',
    }, _steward);
    expect(jsonDecode((queryResult as dynamic).content as String), containsPair('status', 'ok'));

    final timelineResult = await timeline.callWithContext({'entity': 'GitHub Actions'}, _steward);
    expect(jsonDecode((timelineResult as dynamic).content as String), containsPair('status', 'ok'));

    final invalidateResult = await invalidate.callWithContext({
      'id': addJson['id'],
      'invalidated_at': '2026-05-03T00:00:00Z',
      'reason': 'runner image changed',
    }, _steward);
    expect(jsonDecode((invalidateResult as dynamic).content as String), containsPair('status', 'invalidated'));
  });

  test('S10 kg query no-result and contradiction are explicit', () async {
    await kg.addFact(
      entity: 'Dart SDK',
      predicate: 'channel',
      value: 'stable',
      validFrom: '2026-05-01T00:00:00Z',
      source: 'wiki/dart.md',
    );

    final noResult = await KgQueryTool(authority: authority).callWithContext({'entity': 'Unknown System'}, _steward);
    expect(jsonDecode((noResult as dynamic).content as String), containsPair('status', 'no_result'));

    final contradiction = await KgContradictionsTool(authority: authority)
        .callWithContext({'entity': 'Dart SDK', 'predicate': 'channel', 'value': 'beta'}, _steward);
    expect(jsonDecode((contradiction as dynamic).content as String), containsPair('status', 'contradiction'));
  });

  test('direct shared reads preserve published content without disclosing private source provenance', () async {
    await kg.addFact(
      entity: 'Boundary',
      predicate: 'status',
      value: 'shared fact remains visible',
      validFrom: '2026-09-22T00:00:00Z',
      source: '/private/agent-a/MEMORY.md',
    );

    final query = await KgQueryTool(authority: authority).callWithContext({'entity': 'Boundary'}, _steward);
    final timeline = await KgTimelineTool(authority: authority).callWithContext({'entity': 'Boundary'}, _steward);
    final encoded = '${(query as ToolResultText).content}\n${(timeline as ToolResultText).content}';

    expect(encoded, contains('shared fact remains visible'));
    expect(encoded, contains('"source":"published"'));
    expect(encoded, isNot(contains('/private/agent-a/MEMORY.md')));
  });

  test('kg_add normalizes domains, defaults to no labels and refuses malformed input', () async {
    final add = KgAddTool(kg: kg, authority: authority);
    for (final (entity, input, expected) in <(String, Map<String, dynamic>, List<String>)>[
      (
        'labelled',
        {
          'domains': [' Eng ', 'eng', 'ops'],
        },
        ['eng', 'ops'],
      ),
      ('omitted', {}, []),
      ('empty', {'domains': []}, []),
    ]) {
      final result = await add.callWithContext({
        'entity': entity,
        'predicate': 'status',
        'value': 'ready',
        'valid_from': '2026-01-01',
        'source': 'test',
        ...input,
      }, _steward);
      final fact = (await kg.query(entity: entity)).single;
      expect(jsonDecode((result as ToolResultText).content), {'status': 'added', 'id': fact.id});
      expect(fact.domains.values, expected);
    }
    for (final invalid in <Object?>[
      ['eng team'],
      null,
    ]) {
      final result = await add.callWithContext({
        'entity': 'invalid',
        'predicate': 'status',
        'value': 'ready',
        'valid_from': '2026-01-01',
        'source': 'test',
        'domains': invalid,
      }, _steward);
      expect(
        result,
        isA<ToolResultError>().having(
          (error) => error.message,
          'message',
          contains(invalid == null ? 'null' : 'eng team'),
        ),
      );
      expect(await kg.query(entity: 'invalid'), isEmpty);
    }
  });

  test('filtered timeline and contradictions omit hidden facts without changing shape', () async {
    const eng = McpCallerContext(
      authorityId: 'mcp-client:eng',
      sourceEvent: 'test',
      knowledgeScope: McpKnowledgeScope.sharedOnly,
    );
    for (final (date, value, label) in [
      ('2026-01-01', 'eng first', 'eng'),
      ('2026-01-02', 'hidden sales', 'sales'),
      ('2026-01-03', 'eng second', 'eng'),
    ]) {
      await kg.addFact(
        entity: 'deploy',
        predicate: 'status',
        value: value,
        validFrom: date,
        source: 'test',
        domains: DomainLabels.parse([label], field: 'domains'),
      );
    }
    final timeline = KgTimelineTool(authority: authority);
    final ownerResult = await timeline.callWithContext({'entity': 'deploy'}, _steward) as ToolResultText;
    final engResult = await timeline.callWithContext({'entity': 'deploy'}, eng) as ToolResultText;
    final ownerFacts = (jsonDecode(ownerResult.content) as Map<String, dynamic>)['facts'] as List;
    expect(ownerFacts, hasLength(3));
    expect(jsonDecode(engResult.content), {
      'status': 'ok',
      'facts': [ownerFacts[0], ownerFacts[2]],
    });
    final contradictions = await KgContradictionsTool(
      authority: authority,
    ).callWithContext({'entity': 'deploy', 'predicate': 'status', 'value': 'new'}, eng) as ToolResultText;
    final conflicts = (jsonDecode(contradictions.content) as Map<String, dynamic>)['contradictions'] as List;
    expect(conflicts.map((row) => ((row as Map<String, dynamic>)['existing'] as Map<String, dynamic>)['value']), [
      'eng second',
      'eng first',
    ]);

    final add = await KgAddTool(kg: kg, authority: authority).callWithContext({
      'entity': 'deploy',
      'predicate': 'status',
      'value': 'new',
      'valid_from': '2026-01-04',
      'source': 'test',
    }, eng) as ToolResultText;
    expect(jsonDecode(add.content), jsonDecode(contradictions.content));
  });

  test('contextual durable writes honor a temporary-conversation refusal before mutation', () async {
    Future<ToolResult?> denyTemporary(McpCallerContext context) async => context.sessionId == 'temporary-session'
        ? const ToolResult.error('Temporary conversations cannot write durable knowledge')
        : null;
    const temporary = McpCallerContext(
      authorityId: 'agent:main',
      sourceEvent: 'test:temporary',
      sessionId: 'temporary-session',
      agentId: 'main',
    );
    final add = KgAddTool(kg: kg, authority: authority, contextualWriteGuard: denyTemporary);
    final addResult = await add.callWithContext({
      'entity': 'Temporary marker',
      'predicate': 'status',
      'value': 'must not persist',
      'valid_from': '2026-09-22T00:00:00Z',
      'source': 'temporary',
    }, temporary);

    expect(addResult, isA<ToolResultError>());
    expect(await kg.query(entity: 'Temporary marker', includeInvalidated: true), isEmpty);

    final id = await kg.addFact(
      entity: 'Existing',
      predicate: 'status',
      value: 'active',
      validFrom: '2026-09-22T00:00:00Z',
      source: 'published',
      owner: systemKgPrincipal,
    );
    final invalidate = KgInvalidateTool(kg: kg, authority: authority, contextualWriteGuard: denyTemporary);
    final invalidateResult = await invalidate.callWithContext({
      'id': id,
      'invalidated_at': '2026-09-22T01:00:00Z',
      'reason': 'temporary attempt',
    }, temporary);

    expect(invalidateResult, isA<ToolResultError>());
    expect((await kg.query(entity: 'Existing', includeInvalidated: true)).single.invalidatedAt, isNull);
  });

  group('F-04 audit logging', () {
    late Directory tempDir;
    late GuardAuditLogger auditLogger;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('kg_audit_test_');
      auditLogger = GuardAuditLogger(dataDir: tempDir.path);
    });

    tearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    test('kg_add emits audit record on successful add', () async {
      final add = KgAddTool(kg: kg, authority: authority, auditLogger: auditLogger);

      final result = await add.callWithContext({
        'entity': 'Audit Test',
        'predicate': 'status',
        'value': 'active',
        'valid_from': '2026-01-01T00:00:00Z',
        'source': 'test',
      }, _steward);
      expect(jsonDecode((result as dynamic).content as String), containsPair('status', 'added'));

      // Flush the fire-and-forget write chain.
      await auditLogger.cleanOldFiles(0);

      final auditFile = File(auditLogger.auditFilePath);
      expect(auditFile.existsSync(), isTrue, reason: 'audit NDJSON file should be created');
      final lines = auditFile.readAsLinesSync().where((l) => l.trim().isNotEmpty).toList();
      expect(lines, isNotEmpty, reason: 'at least one audit entry expected');
      final entry = jsonDecode(lines.first) as Map<String, dynamic>;
      expect(entry['guard'], 'KgWriteGuard');
      expect(entry['hook'], 'mcp_tool_call');
      expect(entry['verdict'], 'pass');
      expect(entry['rawProviderToolName'], 'kg_add');
      expect(entry['server'], 'kg');
      expect(entry['tool'], 'kg_add');
      expect(entry['decision'], 'allow');
    });

    test('S06 kg_add emits denied audit record on contradiction', () async {
      await kg.addFact(
        entity: 'Conflict Entity',
        predicate: 'status',
        value: 'active',
        validFrom: '2026-01-01T00:00:00Z',
        source: 'test',
      );

      final add = KgAddTool(kg: kg, authority: authority, auditLogger: auditLogger);
      final result = await add.callWithContext({
        'entity': 'Conflict Entity',
        'predicate': 'status',
        'value': 'inactive',
        'valid_from': '2026-01-01T00:00:00Z',
        'source': 'test',
      }, _steward);
      expect(jsonDecode((result as dynamic).content as String), containsPair('status', 'contradiction'));

      await auditLogger.cleanOldFiles(0);

      final auditFile = File(auditLogger.auditFilePath);
      expect(auditFile.existsSync(), isTrue);
      final lines = auditFile.readAsLinesSync().where((l) => l.trim().isNotEmpty).toList();
      expect(lines, hasLength(1));
      final entry = jsonDecode(lines.single) as Map<String, dynamic>;
      expect(entry['tool'], 'kg_add');
      expect(entry['decision'], 'deny');
      expect(entry['reason'], 'contradiction');
    });

    test('kg_invalidate emits audit record on successful invalidation', () async {
      final id = await kg.addFact(
        entity: 'Invalidate Test',
        predicate: 'flag',
        value: 'on',
        validFrom: '2026-01-01T00:00:00Z',
        source: 'test',
      );

      final invalidate = KgInvalidateTool(kg: kg, authority: authority, auditLogger: auditLogger);
      final result = await invalidate.callWithContext({
        'id': id,
        'invalidated_at': '2026-06-01T00:00:00Z',
        'reason': 'stale',
      }, _steward);
      expect(jsonDecode((result as dynamic).content as String), containsPair('status', 'invalidated'));

      await auditLogger.cleanOldFiles(0);

      final auditFile = File(auditLogger.auditFilePath);
      expect(auditFile.existsSync(), isTrue, reason: 'audit NDJSON file should be created');
      final lines = auditFile.readAsLinesSync().where((l) => l.trim().isNotEmpty).toList();
      expect(lines, isNotEmpty);
      final entry = jsonDecode(lines.first) as Map<String, dynamic>;
      expect(entry['guard'], 'KgWriteGuard');
      expect(entry['hook'], 'mcp_tool_call');
      expect(entry['verdict'], 'pass');
      expect(entry['rawProviderToolName'], 'kg_invalidate');
      expect(entry['server'], 'kg');
      expect(entry['tool'], 'kg_invalidate');
      expect(entry['decision'], 'allow');
    });

    test('S06 kg_invalidate emits denied audit record on not-found', () async {
      final invalidate = KgInvalidateTool(kg: kg, authority: authority, auditLogger: auditLogger);

      final result = await invalidate.callWithContext({
        'id': 404,
        'invalidated_at': '2026-06-01T00:00:00Z',
        'reason': 'missing',
      }, _steward);
      expect(jsonDecode((result as dynamic).content as String), containsPair('status', 'not_found'));

      await auditLogger.cleanOldFiles(0);

      final entry = jsonDecode(File(auditLogger.auditFilePath).readAsLinesSync().single) as Map<String, dynamic>;
      expect(entry['tool'], 'kg_invalidate');
      expect(entry['decision'], 'deny');
      expect(entry['reason'], 'not_found');
    });

    test('S05 audit failure denies KG write before mutation', () async {
      final parent = Directory.systemTemp.createTempSync('kg_audit_fail_');
      final occupied = File('${parent.path}/not_a_directory')..writeAsStringSync('occupied');
      addTearDown(() {
        if (parent.existsSync()) parent.deleteSync(recursive: true);
      });
      final add = KgAddTool(
        kg: kg,
        authority: authority,
        auditLogger: GuardAuditLogger(dataDir: occupied.path),
      );

      final result = await add.callWithContext({
        'entity': 'Audit Failure',
        'predicate': 'status',
        'value': 'active',
        'valid_from': '2026-01-01T00:00:00Z',
        'source': 'test',
      }, _steward);

      final json = jsonDecode((result as dynamic).content as String) as Map<String, dynamic>;
      expect(json['status'], 'denied');
      expect(json['decision'], 'deny');
      expect(await kg.query(entity: 'Audit Failure', includeInvalidated: true), isEmpty);
    });

    test('S06 kg_invalidate does not write caller reason text into audit reason', () async {
      final id = await kg.addFact(
        entity: 'Redaction Test',
        predicate: 'status',
        value: 'active',
        validFrom: '2026-01-01T00:00:00Z',
        source: 'test',
      );
      final invalidate = KgInvalidateTool(kg: kg, authority: authority, auditLogger: auditLogger);

      final result = await invalidate.callWithContext({
        'id': id,
        'invalidated_at': '2026-06-01T00:00:00Z',
        'reason': 'token=secret-value',
      }, _steward);
      expect(jsonDecode((result as dynamic).content as String), containsPair('status', 'invalidated'));

      final entry = jsonDecode(File(auditLogger.auditFilePath).readAsLinesSync().single) as Map<String, dynamic>;
      expect(entry['decision'], 'allow');
      expect(entry['reason'], 'fact_invalidated');
      expect(jsonEncode(entry), isNot(contains('secret-value')));
    });
  });

  test('invalidation treats a fact outside the reader domains exactly like a missing id', () async {
    final audit = RecordingGuardAuditLogger();
    final rows = GroupConfigResolver.fromChannelEntries(
      {
        ChannelType.slack: [
          GroupEntry(
            id: 'C0ENG',
            agent: 'eng-helper',
            domains: DomainLabels.parse(['eng'], field: 'domains'),
          ),
        ],
      },
      dms: {
        ChannelType.slack: const [GroupEntry(id: 'U0ANA')],
      },
    );
    final invalidate = KgInvalidateTool(
      kg: kg,
      auditLogger: audit,
      authority: KnowledgeReadAuthority(kg: kg, mcpClients: [], allowlistRows: rows, auditLogger: audit),
    );
    McpCallerContext caller(AllowlistKind kind, String id) => McpCallerContext(
      authorityId: 'admin',
      sourceEvent: 'test',
      turn: TurnProvenance.channel(
        channelType: ChannelType.slack,
        sessionKey: 'test',
        senderId: 'admin',
        admittingRow: AllowlistRowRef(ChannelType.slack, kind, id),
      ),
    );
    Future<int> fact(String value, List<String> labels) => kg.addFact(
      entity: 'release',
      predicate: 'status',
      value: value,
      validFrom: '2026-01-01',
      source: 'test',
      domains: DomainLabels.parse(labels, field: 'domains'),
    );
    Future<String> call(int id, McpCallerContext context) async {
      final result = await invalidate.callWithContext({
        'id': id,
        'invalidated_at': '2026-01-02T00:00:00Z',
        'reason': 'stale',
      }, context);
      return (result as ToolResultText).content;
    }

    final eng = await fact('eng', ['eng']);
    final sales = await fact('sales', ['sales']);
    final none = await fact('none', []);
    final publicFact = await fact('public', ['public']);
    final filtered = caller(AllowlistKind.group, 'C0ENG');
    for (final id in [sales, none, 99999]) {
      expect(await call(id, filtered), '{"status":"not_found","id":$id}');
      expect(audit.entries.last.guard, 'KgWriteGuard');
      expect(audit.entries.last.decision, 'deny');
      expect(audit.entries.last.reason, 'not_found');
    }
    expect(await call(eng, filtered), '{"status":"invalidated"}');
    expect(await call(publicFact, caller(AllowlistKind.group, 'C0GONE')), '{"status":"not_found","id":$publicFact}');
    expect(audit.entries.where((entry) => entry.guard == 'KnowledgeReadAuthority').map((entry) => entry.reader), [
      'channel:slack:group:C0GONE',
    ]);

    for (final id in [sales, none, publicFact]) {
      expect((await kg.factById(id))?.invalidatedAt, isNull);
    }
    expect(await call(sales, caller(AllowlistKind.dm, 'U0ANA')), '{"status":"invalidated"}');
    const web = McpCallerContext(authorityId: 'owner', sourceEvent: 'test', turn: TurnProvenance.web());
    expect(await call(await fact('web-sales', ['sales']), web), '{"status":"invalidated"}');
  });

  group('F-04 scope check', () {
    test('kg_invalidate rejects non-existent fact ID', () async {
      final invalidate = KgInvalidateTool(kg: kg, authority: authority);

      final result = await invalidate.callWithContext({
        'id': 999999,
        'invalidated_at': '2026-06-01T00:00:00Z',
        'reason': 'does not exist',
      }, _steward);
      final json = jsonDecode((result as dynamic).content as String) as Map<String, dynamic>;
      expect(json['status'], 'not_found', reason: 'arbitrary IDs must be rejected, not silently accepted');
      expect(json['id'], 999999);
    });

    test('kg_invalidate accepts a valid existing fact ID', () async {
      final id = await kg.addFact(
        entity: 'Scope Test',
        predicate: 'value',
        value: 'v1',
        validFrom: '2026-01-01T00:00:00Z',
        source: 'test',
      );

      final invalidate = KgInvalidateTool(kg: kg, authority: authority);
      final result = await invalidate.callWithContext({
        'id': id,
        'invalidated_at': '2026-06-01T00:00:00Z',
        'reason': 'superseded',
      }, _steward);
      expect(jsonDecode((result as dynamic).content as String), containsPair('status', 'invalidated'));
    });

    test('S06/S08 kg_add records owner and kg_invalidate enforces ownership', () async {
      final add = KgAddTool(kg: kg, authority: authority, principalProvider: () => 'alice');
      final addResult = await add.callWithContext({
        'entity': 'Owned Fact',
        'predicate': 'status',
        'value': 'active',
        'valid_from': '2026-01-01T00:00:00Z',
        'source': 'test',
      }, _steward);
      final id = (jsonDecode((addResult as dynamic).content as String) as Map<String, dynamic>)['id'] as int;
      expect(await kg.ownerForFact(id), 'alice');

      final denied = await KgInvalidateTool(
        kg: kg,
        authority: authority,
        principalProvider: () => 'bob',
      ).callWithContext({'id': id, 'invalidated_at': '2026-06-01T00:00:00Z', 'reason': 'not mine'}, _steward);
      expect(jsonDecode((denied as dynamic).content as String), containsPair('status', 'denied'));
      expect((await kg.query(entity: 'Owned Fact', includeInvalidated: true)).single.invalidatedAt, isNull);

      final allowed = await KgInvalidateTool(
        kg: kg,
        authority: authority,
        principalProvider: () => 'alice',
      ).callWithContext({'id': id, 'invalidated_at': '2026-06-01T00:00:00Z', 'reason': 'mine'}, _steward);
      expect(jsonDecode((allowed as dynamic).content as String), containsPair('status', 'invalidated'));
    });

    test('S06/S08 legacy null-owner facts require steward principal', () async {
      final id = await kg.addFact(
        entity: 'legacy',
        predicate: 'status',
        value: 'active',
        validFrom: '2026-01-01T00:00:00.000Z',
        source: 'legacy',
      );

      final denied = await KgInvalidateTool(
        kg: kg,
        authority: authority,
        principalProvider: () => 'alice',
      ).callWithContext({'id': id, 'invalidated_at': '2026-06-01T00:00:00Z', 'reason': 'not steward'}, _steward);
      expect(jsonDecode((denied as dynamic).content as String), containsPair('status', 'denied'));

      final allowed = await KgInvalidateTool(
        kg: kg,
        authority: authority,
        principalProvider: () => systemKgPrincipal,
      ).callWithContext({'id': id, 'invalidated_at': '2026-06-01T00:00:00Z', 'reason': 'steward'}, _steward);
      expect(jsonDecode((allowed as dynamic).content as String), containsPair('status', 'invalidated'));
    });

    test('S04 production default (no principalProvider) attributes KG writes to the steward principal', () async {
      // Production wiring registers KG write tools without a principalProvider —
      // the deliberate S04 steward-only fallback for the single-token inbound /mcp
      // gateway (no per-caller identity). Pin it so the trust model cannot silently
      // change: writes run as the steward principal, a non-steward caller is denied,
      // and the steward default may invalidate.
      final add = KgAddTool(kg: kg, authority: authority);
      final addResult = await add.callWithContext({
        'entity': 'Steward Default Fact',
        'predicate': 'status',
        'value': 'active',
        'valid_from': '2026-01-01T00:00:00Z',
        'source': 'test',
      }, _steward);
      final id = (jsonDecode((addResult as dynamic).content as String) as Map<String, dynamic>)['id'] as int;
      expect(await kg.ownerForFact(id), systemKgPrincipal);

      final denied = await KgInvalidateTool(
        kg: kg,
        authority: authority,
        principalProvider: () => 'mallory',
      ).callWithContext({'id': id, 'invalidated_at': '2026-06-01T00:00:00Z', 'reason': 'not steward'}, _steward);
      expect(jsonDecode((denied as dynamic).content as String), containsPair('status', 'denied'));

      final allowed = await KgInvalidateTool(
        kg: kg,
        authority: authority,
      ).callWithContext({'id': id, 'invalidated_at': '2026-06-01T00:00:00Z', 'reason': 'steward default'}, _steward);
      expect(jsonDecode((allowed as dynamic).content as String), containsPair('status', 'invalidated'));
    });
  });
}
