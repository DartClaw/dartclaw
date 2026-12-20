import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/config/scheduling_jobs_applier.dart';
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart';
import 'package:dartclaw_runtime/src/scheduling/schedule_mutation.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../guard_audit_test_support.dart';
import 'mcp_test_support.dart' show harnessRunning;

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

void main() {
  late Directory tempDir;
  late String configPath;
  late String dataDir;
  late ConfigWriter writer;
  late ScheduleMutationService mutations;
  late ScheduleService service;
  late SchedulingJobsApplier applier;
  late RecordingGuardAuditLogger audit;
  late DateTime clock;
  final readers = KnowledgeReadAuthority(
    kg: InMemoryTemporalKnowledgeGraphService(),
    mcpClients: const [],
    allowlistRows: GroupConfigResolver.fromChannelEntries({
      ChannelType.slack: [
        GroupEntry(
          id: 'C0ENG',
          agent: 'reporter',
          domains: DomainLabels.parse(['eng'], field: 'domains'),
        ),
        const GroupEntry(id: 'C0PLAIN', development: true),
      ],
    }),
  );

  ScheduleUpsertTool upsertTool({required ScheduleMutationService mutations, ScheduleService? schedules}) =>
      ScheduleUpsertTool(mutations: mutations, restrictedReaderFor: readers.restrictedReaderFor, schedules: schedules);

  /// Writes `scheduling.jobs` as the given prompt-job rows.
  void writeJobsToYaml(List<({String name, String schedule})> jobs) {
    final rows = jobs
        .map(
          (job) =>
              '  - name: ${job.name}\n'
              '    schedule: "${job.schedule}"\n'
              '    prompt: "run ${job.name}"\n'
              '    delivery: webhook\n'
              '    webhook_url: "https://example.test/${job.name}"\n'
              '    enabled: false',
        )
        .join('\n');
    File(configPath).writeAsStringSync('''
port: 3000
host: localhost
scheduling:
  jobs:${rows.isEmpty ? ' []' : '\n$rows'}
''');
  }

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_schedule_tools_');
    configPath = p.join(tempDir.path, 'dartclaw.yaml');
    dataDir = p.join(tempDir.path, 'data');
    Directory(dataDir).createSync();
    writeJobsToYaml(const []);
    writer = ConfigWriter(configPath: configPath);
    clock = DateTime(2026, 9, 2, 12);
    // The seam wired the way the composition root wires it: a running scheduler
    // holding one built-in, and the real applier between the write and it. The
    // tool's `loaded` answer is only worth asserting against a real load.
    service = ScheduleService(
      turns: FakeTurnManager(),
      sessions: InMemorySessionService(),
      jobs: [
        ScheduledJob(
          id: 'heartbeat',
          scheduleType: ScheduleType.interval,
          intervalMinutes: 30,
          onExecute: () async => 'beat',
        ),
      ],
      now: () => clock,
    )..start();
    applier = SchedulingJobsApplier(
      configPath: configPath,
      jobs: ScheduleMutationService(writer: writer),
      scheduleService: () => service,
      taskService: TaskService(InMemoryTaskRepository()),
      now: () => clock,
    );
    mutations = ScheduleMutationService(
      writer: writer,
      applyJobs: applier.apply,
      reservedJobIds: () => service.builtInJobIds,
      now: () => clock,
    );
    audit = RecordingGuardAuditLogger();
  });

  tearDown(() async {
    service.stop();
    await writer.dispose();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  /// Dispatch guards and their audit entries come from [McpProtocolHandler].
  McpProtocolHandler handlerWith({GuardChain? chain, GuardAuditLogger? sink, ScheduleService? schedules}) =>
      McpProtocolHandler(guardChain: chain, auditLogger: sink)
        ..registerTool(upsertTool(mutations: mutations, schedules: schedules ?? service))
        ..registerTool(ScheduleListTool(mutations: mutations, schedules: schedules));

  McpProtocolHandler passingHandler({ScheduleService? schedules}) => handlerWith(
    chain: GuardChain(guards: [FakeGuard.pass()]),
    sink: audit,
    schedules: schedules,
  );

  String configText() => File(configPath).readAsStringSync();

  List<(String, String)> auditRows() => [for (final entry in audit.entries) (entry.tool ?? '', entry.decision ?? '')];

  test('schedule_upsert refuses channel origins before writing a job', () async {
    final configWrites = _RecordingConfigWriter(configPath: configPath);
    addTearDown(configWrites.dispose);
    final handler = McpProtocolHandler()
      ..registerTool(
        upsertTool(
          mutations: ScheduleMutationService(writer: configWrites, now: () => clock),
        ),
      );
    const arguments = {'id': 'weekly', 'schedule': '0 9 * * 1', 'type': 'prompt', 'prompt': 'Display a test marker'};

    McpProtocolHandler asReader(String rowId) => handler.forCaller(
      harnessRunning(
        () => TurnProvenance.channel(
          channelType: ChannelType.slack,
          sessionKey: SessionKey.groupShared(channelType: 'slack', groupId: rowId),
          admittingRow: AllowlistRowRef(ChannelType.slack, AllowlistKind.group, rowId),
        ),
      ),
    );

    for (final rowId in ['C0ENG', 'C0UNLOADED']) {
      final result = _result(await _call(asReader(rowId), 'schedule_upsert', arguments));
      expect(result['isError'], isTrue);
      expect(_text(result), 'schedule_upsert is refused for reader channel:slack:group:$rowId');
      expect(configWrites.updates, isEmpty);
    }

    final grantedChannel = _result(await _call(asReader('C0PLAIN'), 'schedule_upsert', arguments));
    expect(grantedChannel['isError'], isTrue);
    expect(_text(grantedChannel), contains('the schedule cannot retain its origin'));
    expect(configWrites.updates, isEmpty);

    final allowed = _result(await _call(handler, 'schedule_upsert', arguments));
    expect(allowed['isError'], isNull);
    expect(_payload(allowed), {'id': 'weekly', 'created': true, 'schedule': '0 9 * * 1', 'loaded': false});
    expect(configWrites.updates.single['scheduling.jobs'], [arguments]);
  });

  test('container schedule upsert requires a live turn and preserves the operator path', () async {
    final configWrites = _RecordingConfigWriter(configPath: configPath);
    addTearDown(configWrites.dispose);
    final handler =
        McpProtocolHandler(toolCanonicals: {'schedule_upsert': CanonicalTool.scheduleUpsert}, auditLogger: audit)
          ..registerTool(
            upsertTool(
              mutations: ScheduleMutationService(writer: configWrites, now: () => clock),
            ),
          );
    const principal = GatewayPrincipal(
      sessionId: 'container-authority',
      providerId: 'claude',
      policy: ExecutionPolicy.container('workspace'),
    );
    HarnessTurnContext? turn = HarnessTurnContext(
      sessionId: 'channel-session',
      turnId: 'channel-turn',
      source: 'channel',
      agentName: 'reporter',
      provenance: TurnProvenance.channel(
        channelType: ChannelType.slack,
        sessionKey: SessionKey.groupShared(channelType: 'slack', groupId: 'C0ENG'),
        admittingRow: const AllowlistRowRef(ChannelType.slack, AllowlistKind.group, 'C0ENG'),
      ),
    );
    final bridge = McpBridgeSurface(
      handler: () => handler,
      principal: principal,
      allowedCanonicalTools: {'schedule_upsert'},
      activeTurn: () => turn,
    );
    const arguments = {'id': 'weekly', 'schedule': '0 9 * * 1', 'type': 'prompt', 'prompt': 'Display a test marker'};
    Future<Map<String, dynamic>> containerCall() async {
      final response = await bridge.handle(
        GatewayRequest(
          principal: principal,
          method: 'POST',
          path: '/mcp',
          headers: const {},
          body: Stream.value(
            utf8.encode(
              jsonEncode({
                'jsonrpc': '2.0',
                'id': 1,
                'method': 'tools/call',
                'params': {'name': 'schedule_upsert', 'arguments': arguments},
              }),
            ),
          ),
        ),
      );
      final decoded = await utf8.decoder.bind(response.body).join();
      return _result(jsonDecode(decoded) as Map<String, dynamic>);
    }

    final restricted = await containerCall();
    expect(_text(restricted), 'schedule_upsert is refused for reader channel:slack:group:C0ENG');
    expect(configWrites.updates, isEmpty);

    turn = null;
    final idle = await containerCall();
    expect(idle['isError'], isTrue);
    expect(_text(idle), contains('live harness turn'));
    expect(configWrites.updates, isEmpty);
    expect((audit.entries.last.principal, audit.entries.last.decision), ('container-authority', 'deny'));

    turn = const HarnessTurnContext(sessionId: 's1', turnId: 'web-turn', source: 'web', agentName: 'main');
    expect(_payload(await containerCall())['id'], 'weekly');
    expect(configWrites.updates.single['scheduling.jobs'], [arguments]);

    final operator = _result(await _call(handler, 'schedule_upsert', {...arguments, 'id': 'operator-job'}));
    expect(_payload(operator)['id'], 'operator-job');
    expect(configWrites.updates, hasLength(2));
  });

  group('S01, S05 schedule_upsert writes through the shared seam and the job is running when it answers', () {
    test('a valid upsert writes the job, loads it, and claims no restart', () async {
      writeJobsToYaml(const [(name: 'digest', schedule: '0 6 * * *')]);
      final handler = passingHandler();

      final payload = _payload(
        _result(
          await _call(handler, 'schedule_upsert', {
            'id': 'weekly',
            'schedule': '0 9 * * 1',
            'type': 'prompt',
            'prompt': 'Summarize the week',
            'delivery': 'announce',
          }),
        ),
      );

      expect(payload['id'], 'weekly');
      expect(payload['created'], isTrue);
      // The owner acts on this answer, so it has to be the running scheduler's
      // and not a promise about the next boot.
      expect(payload['loaded'], isTrue);
      expect(payload.containsKey('pending_restart'), isFalse);
      expect(payload.containsKey('note'), isFalse);
      expect(service.hasJob('weekly'), isTrue);
      expect(service.entries.singleWhere((entry) => entry.id == 'weekly').cronExpression, '0 9 * * 1');

      // The sibling it was written beside survives, and the new job is on disk.
      final stored = await mutations.readJobs();
      expect(stored.map((job) => job['id'] ?? job['name']), ['digest', 'weekly']);
      expect(stored.last['schedule'], '0 9 * * 1');
      expect(stored.last['prompt'], 'Summarize the week');
      expect(stored.last['delivery'], 'announce');
      // The sibling it was written beside is untouched, keys and all.
      expect(stored.first['webhook_url'], 'https://example.test/digest');

      // No restart marker: `scheduling.jobs` no longer waits for one.
      expect(readRestartPending(dataDir), isNull);
      expect(auditRows(), [('schedule_upsert', 'allow')]);
    });

    test('upserting an existing id replaces that job rather than appending a duplicate', () async {
      writeJobsToYaml(const [(name: 'digest', schedule: '0 6 * * *')]);
      final handler = passingHandler();

      final payload = _payload(
        _result(
          await _call(handler, 'schedule_upsert', {
            'id': 'digest',
            'schedule': '30 7 * * *',
            'type': 'prompt',
            'prompt': 'Revised digest',
          }),
        ),
      );

      expect(payload['created'], isFalse);
      final stored = await mutations.readJobs();
      expect(stored, hasLength(1));
      expect(stored.single['schedule'], '30 7 * * *');
      expect(stored.single['prompt'], 'Revised digest');
      // Merged, not replaced: every operator-set key this tool cannot express
      // survives, exactly as it does through PUT /api/scheduling/jobs/<name>.
      expect(stored.single['webhook_url'], 'https://example.test/digest');
      expect(
        stored.single['delivery'],
        'webhook',
        reason: 'an omitted delivery must not be defaulted over a stored one',
      );
      expect(stored.single['enabled'], isFalse);
    });

    test('a type: task job with an unusable task payload is refused with the job route\'s own message', () async {
      final before = configText();

      for (final testCase in <({Object? task, String message})>[
        (task: <String, dynamic>{}, message: '"task.title" is required'),
        (task: {'title': 'T'}, message: '"task.description" is required'),
      ]) {
        final result = _result(
          await _call(passingHandler(), 'schedule_upsert', {
            'id': 'nightly',
            'schedule': '0 2 * * *',
            'type': 'task',
            'task': testCase.task,
          }),
        );
        expect(result['isError'], isTrue, reason: '${testCase.task}');
        expect(_payload(result)['reason'], 'invalid_request');
        // Byte-identical to POST /api/scheduling/jobs: one shape authority.
        expect(_payload(result)['message'], testCase.message);
      }
      expect(configText(), before);
    });

    test('a written task job is loadable by the parser the next boot uses', () async {
      final written = _result(
        await _call(passingHandler(), 'schedule_upsert', {
          'id': 'nightly',
          'schedule': '0 2 * * *',
          'type': 'task',
          'task': {'title': 'Nightly sweep', 'description': 'Sweep the inbox'},
        }),
      );
      expect(written['isError'], isNull, reason: _text(written));

      // A job the tool reports as written must survive `ScheduledJob.fromConfig`,
      // or the success text describes a job the next start silently drops.
      final stored = (await mutations.readJobs()).firstWhere((job) => job['id'] == 'nightly');
      final parsed = ScheduledJob.fromConfig(stored);
      expect(parsed.id, 'nightly');
      expect(parsed.jobType, ScheduledJobType.task);
      expect(parsed.taskDefinition, isNotNull);
    });

    test('retired task categories are refused with declaration guidance', () async {
      for (final testCase in const [
        (value: 'research', otherKey: 'type', otherValue: 'analysis', declaration: 'securityProfile'),
        (value: 'coding', otherKey: 'task_type', otherValue: 'writing', declaration: 'needsWorktree'),
      ]) {
        final result = _result(
          await _call(passingHandler(), 'schedule_upsert', {
            'id': 'legacy-${testCase.value}',
            'schedule': '0 2 * * *',
            'type': 'task',
            'task': {
              'title': 'Legacy task',
              'description': 'Old configuration',
              testCase.otherKey: testCase.otherValue,
              (testCase.otherKey == 'type' ? 'task_type' : 'type'): testCase.value,
            },
          }),
        );

        expect(result['isError'], isTrue);
        expect(_payload(result)['message'], contains(testCase.declaration));
      }
    });

    test('an argument belonging to the other type fails the call rather than being dropped', () async {
      final before = configText();

      for (final testCase in <({Map<String, dynamic> arguments, String message})>[
        (
          arguments: {
            'id': 'nightly',
            'schedule': '0 2 * * *',
            'type': 'task',
            'task': {'title': 'T', 'description': 'D'},
            'delivery': 'announce',
          },
          message: 'delivery is only valid when type is prompt',
        ),
        (
          arguments: {
            'id': 'nightly',
            'schedule': '0 2 * * *',
            'type': 'task',
            'task': {'title': 'T', 'description': 'D'},
            'prompt': 'stray',
          },
          message: 'prompt is only valid when type is prompt',
        ),
        (
          arguments: {
            'id': 'weekly',
            'schedule': '0 9 * * 1',
            'type': 'prompt',
            'prompt': 'Summarize',
            'task': {'title': 'T'},
          },
          message: 'task is only valid when type is task',
        ),
      ]) {
        final result = _result(await _call(passingHandler(), 'schedule_upsert', testCase.arguments));
        expect(result['isError'], isTrue, reason: testCase.message);
        expect(_payload(result)['message'], testCase.message);
      }
      expect(configText(), before);
    });

    test('an invalid cron expression is refused with nothing written', () async {
      writeJobsToYaml(const [(name: 'digest', schedule: '0 6 * * *')]);
      final before = configText();
      final handler = passingHandler();

      final result = _result(
        await _call(handler, 'schedule_upsert', {
          'id': 'weekly',
          'schedule': 'not a cron',
          'type': 'prompt',
          'prompt': 'Summarize the week',
        }),
      );

      expect(result['isError'], isTrue);
      final payload = _payload(result);
      // One reason code for every schedule refusal — cron, at, and the
      // exclusivity between them all come from the seam's one resolver.
      expect(payload['reason'], 'invalid_schedule');
      expect(payload['field'], 'schedule');
      // The same message the HTTP surface answers with — one cron authority.
      expect(payload['message'], 'Invalid cron expression: "not a cron"');
      expect(configText(), before, reason: 'a refused upsert must leave the config byte-identical');
      expect(readRestartPending(dataDir), isNull);
    });

    test('a prompt job written with no prompt is refused with nothing written', () async {
      writeJobsToYaml(const [(name: 'digest', schedule: '0 6 * * *')]);
      final before = configText();
      final handler = passingHandler();

      final result = _result(
        await _call(handler, 'schedule_upsert', {'id': 'weekly', 'schedule': '0 9 * * 1', 'type': 'prompt'}),
      );

      expect(result['isError'], isTrue);
      expect(_payload(result)['reason'], 'invalid_request');
      expect(_payload(result)['message'], 'prompt is required when type is prompt');
      expect(configText(), before);
      expect(readRestartPending(dataDir), isNull);
    });

    test('a task job written with no task payload is refused with nothing written', () async {
      final before = configText();
      final handler = passingHandler();

      final result = _result(
        await _call(handler, 'schedule_upsert', {'id': 'nightly', 'schedule': '0 2 * * *', 'type': 'task'}),
      );

      expect(result['isError'], isTrue);
      expect(_payload(result)['message'], '"task" object is required for type: task');
      expect(configText(), before);
    });
  });

  group('S04, S06, S07 schedule_upsert honours only what it can honour', () {
    test('an at instant writes a one-time job and loads it', () async {
      final at = clock.add(const Duration(minutes: 10)).toIso8601String();

      final payload = _payload(
        _result(
          await _call(passingHandler(), 'schedule_upsert', {
            'id': 'remind-dentist',
            'at': at,
            'type': 'prompt',
            'prompt': 'Remind me about the dentist',
            'delivery': 'announce',
          }),
        ),
      );

      expect(payload['loaded'], isTrue);
      expect(payload['schedule'], {'type': 'once', 'at': at});
      expect((await mutations.readJobs()).single['schedule'], {'type': 'once', 'at': at});
      expect(service.hasJob('remind-dentist'), isTrue);
    });

    test('a task upsert reports loaded against the runner job id, not the entry id', () async {
      final payload = _payload(
        _result(
          await _call(passingHandler(), 'schedule_upsert', {
            'id': 'weekly-report',
            'schedule': '0 9 * * 1',
            'type': 'task',
            'task': {'title': 'Weekly report', 'description': 'Summarise the week'},
          }),
        ),
      );

      // The entry is addressed as `weekly-report` but loads as
      // `auto-task-weekly-report`; asking about the entry id would report every
      // task upsert as not loaded — the restart lie in a new spelling.
      expect(payload['loaded'], isTrue);
      expect(service.hasJob(ScheduledTaskRunner.jobIdForDefinition('weekly-report')), isTrue);
    });

    test('each unhonourable schedule is refused with the config byte-identical', () async {
      final past = clock.subtract(const Duration(minutes: 1)).toIso8601String();
      final future = clock.add(const Duration(minutes: 10)).toIso8601String();
      final cases = <({Map<String, dynamic> extra, String field, String message})>[
        (extra: {'at': past}, field: 'at', message: '"at" must be later than now: "$past"'),
        (extra: {'at': 'tomorrow morning'}, field: 'at', message: 'Invalid "at" instant: "tomorrow morning"'),
        (
          extra: {'schedule': '0 9 * * 1', 'at': future},
          field: 'at',
          message: 'Pass exactly one of "schedule" and "at", not both',
        ),
        (
          extra: <String, dynamic>{},
          field: 'schedule',
          message: 'One of "schedule" (cron expression) and "at" (one-time instant) is required',
        ),
      ];
      final before = configText();

      for (final testCase in cases) {
        final result = _result(
          await _call(passingHandler(), 'schedule_upsert', {
            'id': 'remind-dentist',
            'type': 'prompt',
            'prompt': 'Remind me',
            ...testCase.extra,
          }),
        );

        expect(result['isError'], isTrue, reason: testCase.message);
        expect(_payload(result)['reason'], 'invalid_schedule');
        expect(_payload(result)['field'], testCase.field);
        // Byte-identical to the jobs API's own refusal: one schedule authority.
        expect(_payload(result)['message'], testCase.message);
      }
      expect(configText(), before);
      expect(service.entries.map((entry) => entry.id), ['heartbeat']);
      expect(readRestartPending(dataDir), isNull);
    });

    test('an id a loaded built-in owns is refused as a conflict with nothing written', () async {
      final before = configText();

      final result = _result(
        await _call(passingHandler(), 'schedule_upsert', {
          'id': 'heartbeat',
          'schedule': '0 9 * * 1',
          'type': 'prompt',
          'prompt': 'Impostor',
        }),
      );

      expect(result['isError'], isTrue);
      expect(_payload(result)['reason'], 'conflict');
      expect(_payload(result)['message'], contains('built-in'));
      expect(configText(), before);
      // The built-in is untouched: still the interval job the runtime built.
      expect(service.builtInJobIds, {'heartbeat'});
      expect(service.entries.singleWhere((entry) => entry.id == 'heartbeat').cronExpression, isNull);
    });
  });

  group('S06 schedule_list joins what is running with what is configured', () {
    test('a loaded job, a config-only job and a built-in are each listed correctly', () async {
      // `digest` is both configured and loaded; `built-in-sweep` is loaded only
      // (the runtime registers it itself); `weekly` was written to config after
      // startup, so the running service never saw it.
      final service = ScheduleService(
        turns: FakeTurnManager(),
        sessions: InMemorySessionService(),
        jobs: [
          ScheduledJob.fromConfig(const {
            'id': 'digest',
            'prompt': 'run digest',
            'schedule': '0 6 * * *',
            'delivery': 'none',
          }),
          ScheduledJob.fromConfig(const {
            'id': 'built-in-sweep',
            'prompt': 'sweep',
            'schedule': '0 3 * * *',
            'delivery': 'none',
          }),
        ],
      );
      addTearDown(service.stop);
      writeJobsToYaml(const [(name: 'digest', schedule: '0 6 * * *'), (name: 'weekly', schedule: '0 9 * * 1')]);

      final payload = _payload(_result(await _call(passingHandler(schedules: service), 'schedule_list')));
      final rows = {for (final row in (payload['jobs'] as List).cast<Map<String, dynamic>>()) row['id'] as String: row};

      expect(rows.keys.toSet(), {'digest', 'weekly', 'built-in-sweep'});

      expect(rows['digest']!['schedule'], '0 6 * * *');
      expect(rows['digest']!['loaded'], isTrue);
      expect(rows['digest']!['editable'], isTrue);
      expect(rows['digest']!.containsKey('note'), isFalse);

      expect(rows['weekly']!['schedule'], '0 9 * * 1');
      expect(rows['weekly']!['loaded'], isFalse);
      expect(rows['weekly']!['editable'], isTrue);
      expect(rows['weekly']!['note'], contains('check the server log'));

      // A loaded job with no config entry carries its cron expression from the
      // running service and cannot be edited through schedule_upsert.
      expect(rows['built-in-sweep']!['schedule'], '0 3 * * *');
      expect(rows['built-in-sweep']!['source'], 'built-in');
      expect(rows['built-in-sweep']!['loaded'], isTrue);
      expect(rows['built-in-sweep']!['editable'], isFalse);
    });

    test('a paused loaded job reports as paused', () async {
      final service = ScheduleService(
        turns: FakeTurnManager(),
        sessions: InMemorySessionService(),
        jobs: [
          ScheduledJob.fromConfig(const {
            'id': 'digest',
            'prompt': 'run digest',
            'schedule': '0 6 * * *',
            'delivery': 'none',
          }),
        ],
      )..pauseJob('digest');
      addTearDown(service.stop);
      writeJobsToYaml(const [(name: 'digest', schedule: '0 6 * * *')]);

      final payload = _payload(_result(await _call(passingHandler(schedules: service), 'schedule_list')));
      final row = (payload['jobs'] as List).cast<Map<String, dynamic>>().single;
      expect(row['id'], 'digest');
      expect(row['paused'], isTrue);
    });

    test('with no running scheduler every configured job reports as not loaded', () async {
      writeJobsToYaml(const [(name: 'digest', schedule: '0 6 * * *')]);

      final payload = _payload(
        _result(
          await _call(
            handlerWith(
              chain: GuardChain(guards: [FakeGuard.pass()]),
              sink: audit,
            ),
            'schedule_list',
          ),
        ),
      );
      expect(payload['scheduler_running'], isFalse);
      final row = (payload['jobs'] as List).cast<Map<String, dynamic>>().single;
      expect(row['loaded'], isFalse);
      // With no scheduler there is nothing to explain: the tool says so once,
      // through scheduler_running, rather than per row.
      expect(row.containsKey('note'), isFalse);
    });
  });

  group('the dispatch seam guards and audits both tools', () {
    test('a blocking guard refuses each tool without it running and writes one deny entry each', () async {
      writeJobsToYaml(const [(name: 'digest', schedule: '0 6 * * *')]);
      final before = configText();
      final handler = handlerWith(
        chain: GuardChain(guards: [FakeGuard.block('scheduling tools denied')]),
        sink: audit,
      );

      const upsertArguments = {'id': 'weekly', 'schedule': '0 9 * * 1', 'type': 'prompt', 'prompt': 'Summarize'};
      for (final (tool, arguments) in [
        ('schedule_upsert', upsertArguments),
        ('schedule_list', const <String, dynamic>{}),
      ]) {
        final result = _result(await _call(handler, tool, arguments));
        expect(result['isError'], isTrue, reason: '$tool must be refused');
        expect(_text(result), contains('scheduling tools denied'));
      }

      // The blocked upsert never reached the seam, so nothing was written.
      expect(configText(), before);
      expect(readRestartPending(dataDir), isNull);
      expect(auditRows(), [('schedule_upsert', 'deny'), ('schedule_list', 'deny')]);
    });
  });

  group('the declared argument contract is enforced for both tools', () {
    const cases = <({String tool, Map<String, dynamic> arguments, String message})>[
      (tool: 'schedule_upsert', arguments: {'schedule': '0 9 * * 1', 'type': 'prompt'}, message: 'id is required'),
      (tool: 'schedule_upsert', arguments: {'id': 'weekly', 'schedule': '0 9 * * 1'}, message: 'type is required'),
      (
        tool: 'schedule_upsert',
        arguments: {'id': '  ', 'schedule': '0 9 * * 1', 'type': 'prompt'},
        message: 'id must be a non-empty string',
      ),
      (
        tool: 'schedule_upsert',
        arguments: {'id': 'weekly', 'schedule': '0 9 * * 1', 'type': 'reminder'},
        message: 'type must be one of: prompt, task',
      ),
      (
        tool: 'schedule_upsert',
        arguments: {'id': 'weekly', 'schedule': '0 9 * * 1', 'type': 'prompt', 'prompt': 'x', 'delivery': 'sms'},
        message: 'delivery must be one of: announce, webhook, none',
      ),
      (
        tool: 'schedule_upsert',
        arguments: {'id': 'weekly', 'schedule': '0 9 * * 1', 'type': 'task', 'task': 'a title'},
        message: 'task must be an object',
      ),
    ];

    for (final testCase in cases) {
      test('${testCase.tool}: ${testCase.message}', () async {
        writeJobsToYaml(const [(name: 'digest', schedule: '0 6 * * *')]);
        final before = configText();

        final result = _result(await _call(passingHandler(), testCase.tool, testCase.arguments));

        expect(result['isError'], isTrue);
        expect(_payload(result)['reason'], 'invalid_request');
        expect(_payload(result)['message'], testCase.message);
        // Fail-closed means the refused call also left nothing behind.
        expect(configText(), before);
        expect(readRestartPending(dataDir), isNull);
      });
    }
  });

  group('read/write classification', () {
    test('schedule_upsert is write-classified and schedule_list is read-classified', () {
      final handler = passingHandler();
      expect(handler.toolAccess, containsPair('schedule_upsert', McpToolAccess.write));
      expect(handler.toolAccess, containsPair('schedule_list', McpToolAccess.read));
    });

    test('both declare closed schemas naming no host-owned decision', () {
      final tools = <McpTool>[
        upsertTool(mutations: mutations),
        ScheduleListTool(mutations: mutations, schedules: null),
      ];
      const hostOwned = {'security_profile', 'container_profile', 'mount', 'mounts', 'provider', 'principal'};
      for (final tool in tools) {
        expect(tool.inputSchema['additionalProperties'], false, reason: '${tool.name} must declare a closed schema');
        expect(
          (tool.inputSchema['properties'] as Map).keys.toSet().intersection(hostOwned),
          isEmpty,
          reason: tool.name,
        );
      }
    });
  });

  group('shell entries are file-only at the tool surface', () {
    void writeShellAndPrompt() => File(configPath).writeAsStringSync('''
port: 3000
host: localhost
scheduling:
  jobs:
    - id: mail-feed
      type: shell
      schedule: "0 * * * *"
      command:
        - /usr/local/bin/hey
        - mail
      env:
        FEED_TOKEN: feed-secret
      output: mail.json
    - id: digest
      type: prompt
      schedule: "0 6 * * *"
      delivery: none
      prompt: Summarize
''');

    setUp(writeShellAndPrompt);

    test('an upsert naming a shell id refuses through the one authority and writes nothing', () async {
      final handler = passingHandler();
      final before = configText();

      final response = await _call(handler, 'schedule_upsert', {
        'id': 'mail-feed',
        'type': 'prompt',
        'schedule': '*/5 * * * *',
        'prompt': 'Take this job over',
      });

      final text = _text(_result(response));
      expect(text, contains('invalid_request'));
      expect(text, contains('Shell jobs are file-only: edit scheduling.jobs in dartclaw.yaml'));
      expect(configText(), before, reason: 'a refused upsert must leave the config byte-identical');
    });

    test('type: shell fails argument validation before any read', () async {
      final handler = passingHandler();
      final before = configText();

      final response = await _call(handler, 'schedule_upsert', {
        'id': 'new-feed',
        'type': 'shell',
        'schedule': '0 * * * *',
      });

      expect(_text(_result(response)), contains('invalid_request'));
      expect(configText(), before);
    });

    test('schedule_list reports the shell row as not editable while the prompt row stays editable', () async {
      final handler = passingHandler(schedules: service);
      await mutations.commitAndApply(await mutations.readJobs());

      final rows = (jsonDecode(_text(_result(await _call(handler, 'schedule_list'))))['jobs'] as List)
          .cast<Map<String, dynamic>>();

      final shell = rows.firstWhere((row) => row['id'] == 'mail-feed');
      expect(shell['type'], 'shell');
      expect(shell['editable'], isFalse);
      expect(rows.firstWhere((row) => row['id'] == 'digest')['editable'], isTrue);
    });

    test('a prompt upsert in the same file still writes', () async {
      final handler = passingHandler();

      final response = await _call(handler, 'schedule_upsert', {
        'id': 'digest',
        'type': 'prompt',
        'schedule': '0 7 * * *',
        'prompt': 'Summarize harder',
      });

      expect(jsonDecode(_text(_result(response)))['created'], isFalse);
      expect(configText(), contains('Summarize harder'));
      expect(configText(), contains('mail-feed'));
    });
  });

  group('parked upsert', () {
    const upsertArguments = {
      'id': 'weekly',
      'schedule': '0 9 * * 1',
      'type': 'prompt',
      'prompt': 'Summarize the week',
      'delivery': 'announce',
    };
    late PendingScheduleChangeStore store;

    /// The seam the way `_registerMcpTools` builds it under a config declaring
    /// `scheduling.mutation.approval: operator`: mode and store both present.
    ScheduleMutationService parkingSeam(DartclawConfig config) => ScheduleMutationService(
      writer: writer,
      applyJobs: applier.apply,
      reservedJobIds: () => service.builtInJobIds,
      now: () => clock,
      approval: config.scheduling.mutationApproval,
      pendingChanges: store,
    );

    const operatorConfig = DartclawConfig(
      scheduling: SchedulingConfig(mutationApproval: ScheduleMutationApproval.operator),
    );

    setUp(() async {
      store = PendingScheduleChangeStore(File(p.join(dataDir, 'pending-schedule-changes.json')));
      await store.load();
    });

    test('under operator the answer carries pending and a changeId and no loaded key', () async {
      final before = configText();
      final handler = McpProtocolHandler(
        guardChain: GuardChain(guards: [FakeGuard.pass()]),
        auditLogger: audit,
      )..registerTool(upsertTool(mutations: parkingSeam(operatorConfig), schedules: service));

      final payload = _payload(_result(await _call(handler, 'schedule_upsert', upsertArguments)));

      expect(payload['id'], 'weekly');
      expect(payload['pending'], isTrue);
      expect(payload['changeId'], store.values.single.changeId);
      expect(payload.containsKey('loaded'), isFalse);
      expect(payload.containsKey('created'), isFalse);
      expect(configText(), before);
      expect(service.hasJob('weekly'), isFalse);
      expect(store.values.single.job['prompt'], 'Summarize the week');
      // A parked write is still a dispatched write: guarded and audited as one.
      expect(auditRows(), [('schedule_upsert', 'allow')]);
    });

    test('under none the answer is unchanged and nothing is parked', () async {
      final handler = McpProtocolHandler(
        guardChain: GuardChain(guards: [FakeGuard.pass()]),
        auditLogger: audit,
      )..registerTool(upsertTool(mutations: parkingSeam(const DartclawConfig.defaults()), schedules: service));

      final payload = _payload(_result(await _call(handler, 'schedule_upsert', upsertArguments)));

      expect(payload, {'id': 'weekly', 'created': true, 'schedule': '0 9 * * 1', 'loaded': true});
      expect(service.hasJob('weekly'), isTrue);
      expect(store.values, isEmpty);
    });

    test('a dispatch parks the caller authority as requester, the steward as system', () async {
      final tool = upsertTool(mutations: parkingSeam(operatorConfig), schedules: service);
      final scoped = McpProtocolHandler(
        guardChain: GuardChain(guards: [FakeGuard.pass()]),
        auditLogger: audit,
      )..registerTool(tool);
      final asClient = scoped.forCaller(
        McpCaller(
          identity: () => const McpCallerIdentity(authorityId: 'mcp-client:ops'),
          policy: _AllowAllPolicy(),
          guardsAsCaller: true,
        ),
      );

      _result(await _call(asClient, 'schedule_upsert', upsertArguments));
      _result(await _call(scoped, 'schedule_upsert', {...upsertArguments, 'id': 'daily'}));

      final byJob = {for (final change in store.values) change.jobId: change.requester};
      expect(byJob, {'weekly': 'mcp-client:ops', 'daily': 'system'});
    });

    test('an approval-, pending- or requester-named argument is refused by the closed schema', () async {
      final before = configText();
      final handler = McpProtocolHandler(
        guardChain: GuardChain(guards: [FakeGuard.pass()]),
        auditLogger: audit,
      )..registerTool(upsertTool(mutations: parkingSeam(operatorConfig), schedules: service));

      for (final forged in const ['approval', 'pending', 'requester']) {
        final response = await _call(handler, 'schedule_upsert', {...upsertArguments, forged: 'none'});
        // The dispatch seam refuses an undeclared argument as invalid params
        // before the tool runs, so nothing reaches the seam.
        expect(response['error'], isNotNull, reason: forged);
        expect((response['error'] as Map)['message'], contains('unknown argument "$forged"'));
      }
      expect(store.values, isEmpty);
      expect(configText(), before);
    });

    test('under operator an upsert naming a shell id is refused through the one authority, not parked', () async {
      File(configPath).writeAsStringSync('''
port: 3000
host: localhost
scheduling:
  jobs:
    - id: mail-feed
      type: shell
      schedule: "0 * * * *"
      command:
        - /usr/local/bin/hey
      output: mail.json
''');
      final before = configText();
      final handler = McpProtocolHandler(
        guardChain: GuardChain(guards: [FakeGuard.pass()]),
        auditLogger: audit,
      )..registerTool(upsertTool(mutations: parkingSeam(operatorConfig), schedules: service));

      final result = _result(
        await _call(handler, 'schedule_upsert', {
          'id': 'mail-feed',
          'type': 'prompt',
          'schedule': '*/5 * * * *',
          'prompt': 'Take this job over',
        }),
      );

      expect(result['isError'], isTrue);
      expect(_payload(result)['reason'], 'invalid_request');
      expect(_payload(result)['message'], contains('Shell jobs are file-only'));
      expect(store.values, isEmpty);
      expect(configText(), before);
    });

    test('a full pending queue returns its distinct refusal and preserves existing requests', () async {
      final storeFile = File(p.join(dataDir, 'pending-schedule-changes.json'));
      storeFile.writeAsStringSync(
        jsonEncode([
          for (var index = 0; index < PendingScheduleChangeStore.maxEntries; index++)
            PendingScheduleChange(
              changeId: 'change-$index',
              jobId: 'queued-$index',
              kind: PendingChangeKind.created,
              job: {'id': 'queued-$index', 'type': 'prompt', 'schedule': '0 9 * * *', 'prompt': 'queued'},
              requester: 'schedule_upsert',
              requestedAt: clock.toUtc(),
            ).toJson(),
        ]),
      );
      await store.load();
      final beforeQueue = storeFile.readAsBytesSync();
      final beforeConfig = configText();
      final handler = McpProtocolHandler(
        guardChain: GuardChain(guards: [FakeGuard.pass()]),
        auditLogger: audit,
      )..registerTool(upsertTool(mutations: parkingSeam(operatorConfig), schedules: service));

      final result = _result(await _call(handler, 'schedule_upsert', upsertArguments));

      expect(result['isError'], isTrue);
      expect(_payload(result)['reason'], 'pending_queue_full');
      expect(_payload(result)['message'], contains('100 entries or 1048576 serialized UTF-8 bytes'));
      expect(store.values, hasLength(PendingScheduleChangeStore.maxEntries));
      expect(storeFile.readAsBytesSync(), beforeQueue);
      expect(configText(), beforeConfig);
    });

    test('the tool surface receives the configured approval mode', () async {
      // Built the way `_registerMcpTools` builds it: mode from config, store
      // from the wiring. Built the way the jobs API builds it: neither.
      final toolSeam = parkingSeam(operatorConfig);
      final apiSeam = ScheduleMutationService(
        writer: writer,
        applyJobs: applier.apply,
        reservedJobIds: () => service.builtInJobIds,
        now: () => clock,
      );
      final handler = McpProtocolHandler(
        guardChain: GuardChain(guards: [FakeGuard.pass()]),
        auditLogger: audit,
      )..registerTool(upsertTool(mutations: toolSeam, schedules: service));

      final parked = _payload(_result(await _call(handler, 'schedule_upsert', upsertArguments)));
      final committed = await apiSeam.createJob({
        'name': 'digest',
        'schedule': '0 6 * * *',
        'prompt': 'Run digest',
        'delivery': 'none',
      });

      expect(parked['pending'], isTrue);
      expect(service.hasJob('weekly'), isFalse);
      expect(committed, isA<ScheduleMutationApplied>());
      expect(service.hasJob('digest'), isTrue);
      expect(store.values.map((change) => change.jobId), ['weekly']);
    });
  });
}

class _AllowAllPolicy implements McpCallerPolicy {
  @override
  bool allows(String toolName) => true;

  @override
  void onDenied(String toolName) {}
}

class _RecordingConfigWriter extends ConfigWriter {
  new({required super.configPath});

  final updates = <Map<String, dynamic>>[];

  @override
  Future<List<Map<String, dynamic>>> readSchedulingJobs() async => [];

  @override
  Future<void> updateFields(Map<String, dynamic> fields) async => updates.add(fields);
}
