import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' show MessageService;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/web/page_registry.dart';
import 'package:dartclaw_runtime/src/auth/request_auth_context.dart';
import 'package:dartclaw_runtime/src/config/scheduling_jobs_applier.dart';
import 'package:dartclaw_runtime/src/scheduling/schedule_mutation.dart';
import 'package:dartclaw_runtime/src/templates/scheduling.dart';
import 'package:dartclaw_runtime/src/templates/sidebar.dart';
import 'package:dartclaw_runtime/src/web/pages/scheduling_page.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../test_utils.dart';

void main() {
  setUpAll(() async => initTemplates(await resolveTemplatesDir()));
  tearDownAll(() => resetTemplates());

  late Directory workspace;
  late ScheduleService service;
  late ScheduledJob gitSyncJob;

  setUp(() async {
    workspace = Directory.systemTemp.createTempSync('scheduling_page_');
    final gitSync = WorkspaceGitSync(workspaceDir: workspace.path, commandRunner: RecordingGitRunner().run);
    await gitSync.isGitAvailable();
    gitSyncJob = buildWorkspaceGitSyncJob(gitSync, intervalMinutes: 30).job;
    service = ScheduleService(
      turns: FakeTurnManager(),
      sessions: _NoopSessionService(),
      jobs: [
        buildHeartbeatJob(workspaceDir: workspace.path, intervalMinutes: 30),
        gitSyncJob,
      ],
    )..start();
  });

  tearDown(() {
    service.stop();
    if (workspace.existsSync()) workspace.deleteSync(recursive: true);
  });

  Future<String> render() async {
    final page = SchedulingPage(
      // The booted value says enabled; the live pause state must win.
      runtimeConfigGetter: () => RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true),
      scheduleServiceGetter: () => service,
    );
    final response = await page.handler(
      Request('GET', Uri.parse('http://localhost/scheduling')),
      _context(
        config: const DartclawConfig(
          scheduling: SchedulingConfig(heartbeatEnabled: true, heartbeatIntervalMinutes: 30),
        ),
        schedulingJobs: [
          {'name': workspaceGitSyncJobId, 'schedule': 'every 30 minutes', 'delivery': 'none', 'status': 'active'},
        ],
        systemJobNames: [heartbeatJobId, workspaceGitSyncJobId],
      ),
    );
    expect(response.statusCode, 200);
    return response.readAsString();
  }

  test('the heartbeat card reads the live pause state, not the booted value', () async {
    expect(await render(), contains('>Active</span>'));

    service.pauseJob(heartbeatJobId);

    final paused = await render();
    expect(paused, contains('>Disabled</span>'));
    expect(paused, isNot(contains('>Active</span>')));
  });

  test('the git-sync job renders as a system job row, with no duplicate heartbeat row', () async {
    final html = await render();

    expect(RegExp(r'<h1\b').allMatches(html), hasLength(1));
    expect(html, contains('<span class="system-badge">SYSTEM</span>'));
    expect(html, contains('<span>$workspaceGitSyncJobId</span>'));
    expect(html, isNot(contains('<span>$heartbeatJobId</span>')), reason: 'the card must not gain a jobs-table row');
  });

  group('server-rendered scheduling routes', () {
    late String configPath;
    late ConfigWriter writer;
    late SchedulingJobsApplier applier;
    late PendingScheduleChangeStore store;
    late SchedulingPage page;

    setUp(() async {
      configPath = '${workspace.path}/dartclaw.yaml';
      File(configPath).writeAsStringSync('''
scheduling:
  jobs:
    - name: digest
      schedule: "0 7 * * *"
      type: prompt
      delivery: webhook
      prompt: Existing prompt
''');
      writer = ConfigWriter(configPath: configPath);
      addTearDown(writer.dispose);
      // Wired the way the composition root wires it, so what the page reports
      // about a job is what the running scheduler holds.
      applier = SchedulingJobsApplier(
        configPath: configPath,
        jobs: ScheduleMutationService(writer: writer),
        scheduleService: () => service,
        taskService: TaskService(InMemoryTaskRepository()),
      );
      store = PendingScheduleChangeStore(File('${workspace.path}/pending-schedule-changes.json'));
      await store.load();
      page = SchedulingPage(
        configWriter: writer,
        scheduleServiceGetter: () => service,
        applyJobs: applier.apply,
        pendingChanges: store,
      );
    });

    Future<({int status, String body, Map<String, String> headers})> send(
      String method,
      String path, {
      Map<String, String>? form,
      bool admin = false,
    }) async {
      var request = Request(
        method,
        Uri.parse('http://localhost$path'),
        headers: form == null ? null : {'content-type': 'application/x-www-form-urlencoded'},
        body: form?.entries
            .map((entry) => '${Uri.encodeQueryComponent(entry.key)}=${Uri.encodeQueryComponent(entry.value)}')
            .join('&'),
      );
      if (admin) request = withAdminAuthContext(request);
      final response = await page.handler(request, _context(dataDir: workspace.path));
      return (status: response.statusCode, body: await response.readAsString(), headers: response.headers);
    }

    Future<({int status, String body, Map<String, String> headers})> sendRouted(
      String method,
      String path, {
      Map<String, String>? form,
    }) async {
      final registry = PageRegistry()..register(page);
      final handler = webRoutes(
        SessionService(baseDir: workspace.path),
        MessageService(baseDir: workspace.path),
        pageRegistry: registry,
        dataDir: workspace.path,
      ).call;
      final request = Request(
        method,
        Uri.parse('http://localhost$path'),
        headers: form == null ? null : {'content-type': 'application/x-www-form-urlencoded'},
        body: form?.entries
            .map((entry) => '${Uri.encodeQueryComponent(entry.key)}=${Uri.encodeQueryComponent(entry.value)}')
            .join('&'),
      );
      final response = await handler(request);
      return (status: response.statusCode, body: await response.readAsString(), headers: response.headers);
    }

    String submitAction(String fragment) {
      final match = RegExp(r'hx-post="([^"]+)"').firstMatch(fragment);
      expect(match, isNotNull, reason: 'the returned form fragment must carry its correction route');
      return match!.group(1)!;
    }

    test('S01 create returns the fresh jobs table, closes the form, and writes YAML', () async {
      await writer.updateFields({'scheduling.jobs': <Map<String, dynamic>>[]});
      final response = await send(
        'POST',
        '/scheduling/jobs/create',
        form: {'name': 'digest', 'schedule': '0 7 * * *', 'prompt': 'Run digest', 'delivery': 'announce'},
      );

      expect(response.status, 200);
      expect(response.body, contains('id="job-form" hidden=""'));
      expect(response.body, contains('digest'));
      expect(response.body, contains('hx-swap-oob="true"'));
      // S08: the write is already live, so there is no restart banner to raise
      // and no restart wording in the toast.
      expect(response.body, isNot(contains('id="restart-banner"')));
      final trigger = jsonDecode(response.headers['hx-trigger']!) as Map<String, dynamic>;
      expect((trigger['dc:toast'] as Map)['message'], 'Job added');
      expect((await writer.readSchedulingJobs()).map((job) => job['name']), contains('digest'));
      expect(service.hasJob('digest'), isTrue);
    });

    test('S08 a one-time job renders its instant, loads, and reopens without throwing', () async {
      final at = DateTime.now().add(const Duration(hours: 2)).toIso8601String();

      final created = await send(
        'POST',
        '/scheduling/jobs/create',
        form: {'name': 'remind-dentist', 'schedule': '', 'at': at, 'prompt': 'Remind me', 'delivery': 'announce'},
      );

      expect(created.status, 200);
      // The instant, not a cron preview and not the stored map.
      expect(created.body, contains(at));
      expect(created.body, isNot(contains('type: once')));
      expect(service.hasJob('remind-dentist'), isTrue);

      final form = await send('GET', '/scheduling/jobs/remind-dentist/form');
      expect(form.status, 200);
      expect(form.body, contains('value="$at"'));
      expect(form.headers['hx-trigger'], isNull, reason: 'the form must open, not fall back to a toast');
    });

    test('S08 a job created through the page is runnable straight away', () async {
      await send(
        'POST',
        '/scheduling/jobs/create',
        form: {'name': 'standup', 'schedule': '0 9 * * *', 'at': '', 'prompt': 'Run standup', 'delivery': 'announce'},
      );

      final run = await send('POST', '/scheduling/jobs/standup/run');

      expect(run.status, 200);
      final trigger = jsonDecode(run.headers['hx-trigger']!) as Map<String, dynamic>;
      expect((trigger['dc:toast'] as Map)['type'], 'success');
      expect((trigger['dc:toast'] as Map)['message'], "Job 'standup' started");
    });

    test('S02 edit form is prefilled from config with a server cron description', () async {
      final response = await send('GET', '/scheduling/jobs/digest/form');

      expect(response.body, contains('value="digest" disabled=""'));
      expect(response.body, contains('value="0 7 * * *"'));
      expect(response.body, contains('Existing prompt'));
      expect(response.body, contains('value="webhook" checked=""'));
      expect(response.body, contains('Daily at 7:00 AM'));
    });

    test('S02 structured cron jobs render and edit through production normalization', () async {
      await writer.updateFields({
        'scheduling.jobs': [
          {
            'name': 'structured-prompt',
            'schedule': {'type': 'cron', 'expression': '0 6 * * *'},
            'type': 'prompt',
            'delivery': 'announce',
            'prompt': 'Run structured prompt',
          },
          {
            'id': 'structured-task',
            'schedule': {'type': 'cron', 'expression': '0 8 * * 1'},
            'type': 'task',
            'enabled': false,
            'task': {'title': 'Structured task', 'description': 'Run the structured task'},
          },
        ],
      });

      final listing = await sendRouted('GET', '/scheduling');
      final promptForm = await sendRouted('GET', '/scheduling/jobs/structured-prompt/form');
      final taskForm = await sendRouted('GET', '/scheduling/tasks/structured-task/form');
      final toggled = await sendRouted('POST', '/scheduling/tasks/structured-task/toggle');

      expect(listing.body, contains('structured-prompt'));
      expect(listing.body, contains('Structured task'));
      expect(listing.body, isNot(contains('{type: cron, expression:')));
      expect(promptForm.body, contains('value="0 6 * * *"'));
      expect(promptForm.body, contains('Run structured prompt'));
      expect(taskForm.body, contains('value="0 8 * * 1"'));
      expect(taskForm.body, contains('value="Structured task"'));
      expect(toggled.status, 200);
      final structuredTask = (await writer.readSchedulingJobs()).singleWhere((job) => job['id'] == 'structured-task');
      expect(structuredTask['enabled'], isTrue);
    });

    test('S02 task name alias renders, edits, and toggles through production normalization', () async {
      await writer.updateFields({
        'scheduling.jobs': [
          {
            'name': 'aliased-task',
            'schedule': {'type': 'cron', 'expression': '30 9 * * 2'},
            'type': 'task',
            'enabled': true,
            'task': {'title': 'Aliased task', 'description': 'Use the accepted name alias'},
          },
        ],
      });

      final listing = await sendRouted('GET', '/scheduling');
      final form = await sendRouted('GET', '/scheduling/tasks/aliased-task/form');
      final toggled = await sendRouted('POST', '/scheduling/tasks/aliased-task/toggle');

      expect(listing.body, contains('Aliased task'));
      expect(form.body, contains('value="aliased-task" disabled=""'));
      expect(form.body, contains('value="30 9 * * 2"'));
      expect(toggled.status, 200);
      final aliasedTask = (await writer.readSchedulingJobs()).single;
      expect(aliasedTask['name'], 'aliased-task');
      expect(aliasedTask['enabled'], isFalse);
    });

    test('S03 duplicate and invalid cron refusals preserve controls and write nothing', () async {
      final before = File(configPath).readAsBytesSync();
      final duplicate = await send(
        'POST',
        '/scheduling/jobs/create',
        form: {'name': 'digest', 'schedule': '0 8 * * *', 'prompt': 'Other', 'delivery': 'none'},
      );
      final invalid = await send(
        'POST',
        '/scheduling/jobs/create',
        form: {'name': 'fresh', 'schedule': 'not a cron', 'prompt': 'Other', 'delivery': 'announce'},
      );

      expect(duplicate.status, 200);
      expect(duplicate.body, contains('Job "digest" already exists'));
      expect(duplicate.body, contains('value="digest" aria-invalid="true"'));
      expect(invalid.status, 200);
      expect(invalid.body, contains('Invalid cron expression'));
      expect(invalid.body, contains('value="not a cron" aria-invalid="true"'));
      expect(File(configPath).readAsBytesSync(), before);
    });

    test('S03 refused job edit preserves a special-character identity for correction', () async {
      await writer.updateFields({
        'scheduling.jobs': [
          {
            'name': 'A&B job',
            'schedule': '0 7 * * *',
            'type': 'prompt',
            'delivery': 'none',
            'prompt': 'Existing prompt',
          },
        ],
      });
      final encoded = Uri.encodeComponent('A&B job');
      final opened = await sendRouted('GET', '/scheduling/jobs/$encoded/form');
      final refused = await sendRouted(
        'POST',
        submitAction(opened.body),
        form: {'schedule': 'not a cron', 'prompt': '', 'delivery': 'none'},
      );
      final corrected = await sendRouted(
        'POST',
        submitAction(refused.body),
        form: {'schedule': '0 8 * * *', 'prompt': '', 'delivery': 'none'},
      );

      expect(refused.body, contains('Invalid cron expression'));
      expect(refused.body, contains('value="A&amp;B job" disabled=""'));
      expect(submitAction(refused.body), '/scheduling/jobs/$encoded/update');
      expect(corrected.status, 200);
      final stored = (await writer.readSchedulingJobs()).single;
      expect(stored['name'], 'A&B job');
      expect(stored['schedule'], '0 8 * * *');
    });

    test('S03 refused task edit preserves a special-character identity for correction', () async {
      await writer.updateFields({
        'scheduling.jobs': [
          {
            'id': 'task A&B',
            'schedule': '0 9 * * *',
            'type': 'task',
            'enabled': true,
            'task': {'title': 'Special task', 'description': 'Keep the route identity'},
          },
        ],
      });
      final encoded = Uri.encodeComponent('task A&B');
      final opened = await sendRouted('GET', '/scheduling/tasks/$encoded/form');
      final refused = await sendRouted(
        'POST',
        submitAction(opened.body),
        form: {
          'schedule': 'not a cron',
          'title': 'Special task',
          'description': 'Keep the route identity',
          'acceptanceCriteria': '',
          'enabled': 'on',
        },
      );
      final corrected = await sendRouted(
        'POST',
        submitAction(refused.body),
        form: {
          'schedule': '0 10 * * *',
          'title': 'Special task',
          'description': 'Keep the route identity',
          'acceptanceCriteria': '',
          'enabled': 'on',
        },
      );

      expect(refused.body, contains('Invalid cron expression'));
      expect(refused.body, contains('value="task A&amp;B" disabled=""'));
      expect(submitAction(refused.body), '/scheduling/tasks/$encoded/update');
      expect(corrected.status, 200);
      final stored = (await writer.readSchedulingJobs()).single;
      expect(stored['id'], 'task A&B');
      expect(stored['schedule'], '0 10 * * *');
    });

    test('S01 a blank prompt on edit keeps the stored prompt', () async {
      final response = await send(
        'POST',
        '/scheduling/jobs/digest/update',
        form: {'schedule': '0 8 * * *', 'prompt': '', 'delivery': 'webhook'},
      );

      expect(response.status, 200);
      final digest = (await writer.readSchedulingJobs()).singleWhere((job) => job['name'] == 'digest');
      expect(digest['schedule'], '0 8 * * *');
      expect(digest['prompt'], 'Existing prompt');
    });

    test('S05 no job row claims a restart is needed', () async {
      final fragment = schedulingJobsFragment(
        jobs: [
          {'name': workspaceGitSyncJobId, 'schedule': '0 1 * * *'},
          {'name': 'nightly', 'schedule': '0 2 * * *'},
        ],
        systemJobNames: const [],
      );

      expect(fragment, contains('$workspaceGitSyncJobId</span>'));
      expect(fragment, contains('nightly'));
      expect(fragment, isNot(contains('Restart to run')));
    });

    test('S06 run-now refusal returns the unchanged table and scheduler explanation', () async {
      final response = await send('POST', '/scheduling/jobs/digest/run');

      expect(response.status, 200);
      expect(response.body, contains('digest'));
      final trigger = jsonDecode(response.headers['hx-trigger']!) as Map<String, dynamic>;
      final message = (trigger['dc:toast'] as Map)['message'] as String;
      expect(message, contains('not present in the running scheduler'));
      expect(message, isNot(contains('restart')));
    });

    test('S02 and S04 scheduled task edit and delete use stored config and table fragments', () async {
      await writer.updateFields({
        'scheduling.jobs': [
          ...await writer.readSchedulingJobs(),
          {
            'id': 'weekly-report',
            'type': 'task',
            'schedule': '0 9 * * 1',
            'enabled': false,
            'task': {
              'title': 'Weekly report',
              'description': 'Summarise the week',
              'acceptance_criteria': 'Include risks',
            },
          },
        ],
      });

      final pageResponse = await send('GET', '/scheduling');
      expect(pageResponse.body, contains('Weekly report'));
      expect(pageResponse.body, isNot(contains('Restart to run')));

      final form = await send('GET', '/scheduling/tasks/weekly-report/form');
      expect(form.body, contains('value="weekly-report" disabled=""'));
      expect(form.body, contains('value="Weekly report"'));
      expect(form.body, contains('Summarise the week'));
      expect(form.body, contains('Include risks'));
      expect(form.body, isNot(contains('id="task-enabled" name="enabled" checked=""')));

      final deleted = await send('POST', '/scheduling/tasks/weekly-report/delete');
      expect(deleted.status, 200);
      expect(deleted.body, contains('id="scheduling-tasks-table"'));
      expect(deleted.body, isNot(contains('Weekly report')));
      expect((await writer.readSchedulingJobs()).any((job) => job['id'] == 'weekly-report'), isFalse);
    });

    test('mutations are declared as non-GET routes under the owning page', () {
      final mutations = page.declaredRoutes
          .where((route) => route.method != 'GET')
          .map((route) => '${route.method} ${route.path}');
      expect(
        mutations,
        unorderedEquals([
          'POST /scheduling/dreaming/<action>',
          'POST /scheduling/jobs/create',
          'POST /scheduling/jobs/<name>/update',
          'POST /scheduling/jobs/<name>/delete',
          'POST /scheduling/jobs/<name>/run',
          'POST /scheduling/tasks/create',
          'POST /scheduling/tasks/<id>/update',
          'POST /scheduling/tasks/<id>/delete',
          'POST /scheduling/tasks/<id>/toggle',
          'POST /scheduling/pending/<changeId>/approve',
          'POST /scheduling/pending/<changeId>/reject',
        ]),
      );
    });

    test('unauthenticated requests are refused before any scheduling write', () async {
      final token = 'a' * 64;
      final guarded = const Pipeline()
          .addMiddleware(
            authMiddleware(
              tokenService: TokenService(token: token),
              gatewayToken: token,
            ),
          )
          .addHandler((request) => page.handler(request, _context(dataDir: workspace.path)));
      final before = File(configPath).readAsBytesSync();

      for (final path in const [
        '/scheduling/jobs/create',
        '/scheduling/jobs/digest/update',
        '/scheduling/jobs/digest/delete',
        '/scheduling/jobs/digest/run',
        '/scheduling/tasks/create',
        '/scheduling/tasks/task-id/update',
        '/scheduling/tasks/task-id/delete',
        '/scheduling/tasks/task-id/toggle',
        '/scheduling/pending/change-id/approve',
        '/scheduling/pending/change-id/reject',
      ]) {
        final response = await guarded(Request('POST', Uri.parse('http://localhost$path')));
        expect(response.statusCode, anyOf(401, 302, 303), reason: path);
      }
      expect(File(configPath).readAsBytesSync(), before);
    });

    group('pending changes', () {
      late DateTime clock;

      /// Parks one change the way the MCP tool site does: the seam carries the
      /// operator mode and the same store the page settles from.
      Future<String> park({
        Object? schedule = '0 9 * * 1',
        String requester = 'mcp-client:ops',
        Map<String, dynamic>? job,
      }) async {
        final parking = ScheduleMutationService(
          writer: writer,
          applyJobs: applier.apply,
          reservedJobIds: () => service.builtInJobIds,
          now: () => clock,
          approval: ScheduleMutationApproval.operator,
          pendingChanges: store,
        );
        final outcome = await parking.upsertJob(
          job ??
              {
                'id': 'weekly',
                'schedule': schedule,
                'type': 'prompt',
                'prompt': 'Summarize <the> week',
                'delivery': 'announce',
              },
          requester: requester,
        );
        return (outcome.result as ScheduleMutationParked).changeId;
      }

      Map<String, dynamic> toast(Map<String, String> headers) =>
          ((jsonDecode(headers['hx-trigger']!) as Map)['dc:toast'] as Map).cast<String, dynamic>();

      setUp(() => clock = DateTime.utc(2026, 9, 6, 12));

      test('the page lists a parked change with its requester and timestamp', () async {
        final changeId = await park(requester: 'mcp-client:<ops>');

        final html = (await send('GET', '/scheduling')).body;

        expect(html, contains('id="scheduling-pending-changes"'));
        expect(html, isNot(contains('id="scheduling-pending-changes" hidden')));
        expect(html, contains('<span>weekly</span>'));
        expect(html, contains('mcp-client:&lt;ops&gt;'), reason: 'the requester is model-adjacent text and is escaped');
        expect(html, contains('datetime="2026-09-06T12:00:00.000Z"'));
        // The payload approval commits is on the row, escaped: the operator is
        // approving this prompt and this delivery, not just a job id.
        expect(html, contains('Summarize &lt;the&gt; week'));
        expect(html, contains('prompt · announce'));
        expect(html, contains('Schedule'));
        expect(html, contains('0 9 * * 1'));
        expect(html, contains('hx-post="/scheduling/pending/$changeId/approve"'));
        // Reject goes through the confirm bar the jobs table's Delete uses.
        expect(html, contains('data-delete-url="/scheduling/pending/$changeId/reject"'));
        expect(html, contains("data-delete-message=\"Reject the pending change to 'weekly'?\""));
        expect(html, isNot(contains('Summarize <the> week')));
      });

      test('the page shows and escapes every task field approval commits', () async {
        await park(
          job: {
            'id': 'weekly',
            'schedule': '15 8 * * 2',
            'type': 'task',
            'task': {
              'title': 'Title <marker>',
              'description': 'Description & marker',
              'acceptance_criteria': 'Accept <marker> & condition',
              'auto_start': false,
              'custom_detail': {'marker': '<custom>'},
            },
            'model': 'model <marker>',
            'effort': 'effort & marker',
          },
        );

        final html = (await send('GET', '/scheduling')).body;

        expect(html, contains('15 8 * * 2'));
        expect(html, contains('Title &lt;marker&gt;'));
        expect(html, contains('Description &amp; marker'));
        expect(html, contains('Accept &lt;marker&gt; &amp; condition'));
        expect(html, contains('>false</span>'));
        expect(html, contains('custom_detail'));
        expect(html, contains('&lt;custom&gt;'));
        expect(html, contains('model &lt;marker&gt;'));
        expect(html, contains('effort &amp; marker'));
        expect(html, isNot(contains('Title <marker>')));
        expect(html, isNot(contains('Description & marker')));
      });

      test('with nothing parked the section is hidden and the page is otherwise unchanged', () async {
        final html = (await send('GET', '/scheduling')).body;

        expect(html, contains('id="scheduling-pending-changes" hidden=""'));
        expect(html, isNot(contains('Approve')));
        expect(html, isNot(contains('Pending Changes')), reason: 'an empty section renders no heading or table');
      });

      test('S02 approve writes the YAML, loads the job, and empties the list', () async {
        final changeId = await park();

        final response = await send('POST', '/scheduling/pending/$changeId/approve', admin: true);

        expect(response.status, 200);
        expect(toast(response.headers)['type'], 'success');
        expect(response.body, contains('id="scheduling-pending-changes" hidden=""'));
        // The jobs table rides along out of band, so the loaded job shows.
        expect(response.body, contains('id="scheduling-jobs-table" class="table-fade-wrap" hx-swap-oob="true"'));
        expect(response.body, contains('<span>weekly</span>'));
        final stored = (await writer.readSchedulingJobs()).singleWhere((job) => job['id'] == 'weekly');
        expect(stored['prompt'], 'Summarize <the> week');
        expect(service.hasJob('weekly'), isTrue);
        expect(store.values, isEmpty);
      });

      test('approving a task refreshes both ownership tables out of band', () async {
        final changeId = await park(
          job: {
            'id': 'weekly-task',
            'schedule': '0 9 * * 1',
            'type': 'task',
            'task': {'title': 'Weekly review', 'description': 'Review the week', 'auto_start': true},
          },
        );

        final response = await send('POST', '/scheduling/pending/$changeId/approve', admin: true);

        expect(response.status, 200);
        expect(response.body, contains('id="scheduling-tasks-table" class="table-fade-wrap" hx-swap-oob="true"'));
        expect(response.body, contains('id="scheduling-jobs-table" class="table-fade-wrap" hx-swap-oob="true"'));
        expect(response.body, contains('Weekly review'));
        expect(store.values, isEmpty);
      });

      test('approving prompt to task removes the old jobs row and adds the tasks row', () async {
        final changeId = await park(
          job: {
            'id': 'digest',
            'schedule': '0 8 * * *',
            'type': 'task',
            'task': {'title': 'Digest task replacement', 'description': 'Create the digest task'},
          },
        );

        final response = await send('POST', '/scheduling/pending/$changeId/approve', admin: true);

        expect(response.body, contains('id="scheduling-jobs-table" class="table-fade-wrap" hx-swap-oob="true"'));
        expect(response.body, contains('id="scheduling-tasks-table" class="table-fade-wrap" hx-swap-oob="true"'));
        expect(response.body, contains('Digest task replacement'));
        expect(response.body, isNot(contains('<span class="delivery-badge webhook">webhook</span>')));
      });

      test('approving task to prompt removes the old tasks row and adds the jobs row', () async {
        final direct = ScheduleMutationService(
          writer: writer,
          applyJobs: applier.apply,
          reservedJobIds: () => service.builtInJobIds,
        );
        final created = await direct.createTask({
          'id': 'weekly-task',
          'schedule': '0 9 * * 1',
          'title': 'Old task title',
          'description': 'Old task description',
        });
        expect(created, isA<ScheduleMutationApplied>());
        final changeId = await park(
          job: {
            'id': 'weekly-task',
            'schedule': '0 10 * * 1',
            'type': 'prompt',
            'prompt': 'Prompt replacement',
            'delivery': 'announce',
          },
        );

        final response = await send('POST', '/scheduling/pending/$changeId/approve', admin: true);

        expect(response.body, contains('id="scheduling-jobs-table" class="table-fade-wrap" hx-swap-oob="true"'));
        expect(response.body, contains('id="scheduling-tasks-table" class="table-fade-wrap" hx-swap-oob="true"'));
        expect(response.body, contains('<span>weekly-task</span>'));
        expect(response.body, contains('<span class="delivery-badge announce">announce</span>'));
        expect(response.body, isNot(contains('Old task title')));
      });

      test('S03 reject writes nothing and empties the list', () async {
        final changeId = await park();
        final before = File(configPath).readAsBytesSync();

        final response = await send('POST', '/scheduling/pending/$changeId/reject', admin: true);

        expect(response.status, 200);
        expect(toast(response.headers)['type'], 'success');
        expect(toast(response.headers)['message'], contains('"weekly"'));
        expect(response.body, contains('id="scheduling-pending-changes" hidden=""'));
        expect(response.body, isNot(contains('hx-swap-oob')));
        expect(File(configPath).readAsBytesSync(), before);
        expect(service.hasJob('weekly'), isFalse);
        expect(store.values, isEmpty);
      });

      test('S05 both routes without admin context answer 403 with the change still pending', () async {
        final changeId = await park();
        final before = File(configPath).readAsBytesSync();
        final loadedBefore = service.entries.map((entry) => entry.id).toList();

        for (final action in const ['approve', 'reject']) {
          final response = await send('POST', '/scheduling/pending/$changeId/$action');
          expect(response.status, 403, reason: action);
          expect(response.headers.containsKey('hx-trigger'), isFalse);
        }

        expect(File(configPath).readAsBytesSync(), before);
        expect(service.entries.map((entry) => entry.id), loadedBefore);
        expect(store.values.single.changeId, changeId);
      });

      test('S06 an approval the host can no longer honour answers an error toast and stays pending', () async {
        // Parked on a clock two hours back, so the instant was ahead when the
        // seam accepted it and is behind the page's real clock at approval.
        clock = DateTime.now().toUtc().subtract(const Duration(hours: 2));
        final at = clock.add(const Duration(minutes: 10)).toIso8601String();
        final changeId = await park(schedule: {'type': 'once', 'at': at});
        final before = File(configPath).readAsBytesSync();

        final response = await send('POST', '/scheduling/pending/$changeId/approve', admin: true);
        final unknown = await send('POST', '/scheduling/pending/no-such-change/approve', admin: true);

        expect(response.status, 200);
        expect(toast(response.headers)['type'], 'error');
        expect(toast(response.headers)['message'], '"at" must be later than now: "$at"');
        expect(response.body, contains('data-delete-url="/scheduling/pending/$changeId/reject"'));
        expect(toast(unknown.headers)['type'], 'error');
        expect(toast(unknown.headers)['message'], 'Pending change "no-such-change" not found');
        expect(File(configPath).readAsBytesSync(), before);
        expect(service.hasJob('weekly'), isFalse);
        expect(store.values.single.changeId, changeId);
      });
    });

    group('a shell job is a run-only row', () {
      setUp(() {
        File(configPath).writeAsStringSync('''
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
    - name: digest
      schedule: "0 7 * * *"
      type: prompt
      delivery: webhook
      prompt: Existing prompt
''');
      });

      test('renders a shell job as a run-only row', () async {
        final table = (await send('GET', '/scheduling')).body;

        expect(table, contains('<span class="kind-badge">SHELL</span>'));
        expect(table, contains('<span>mail-feed</span>'));
        // Run stays; edit and delete do not, because the seam would refuse them.
        expect(table, contains('hx-post="/scheduling/jobs/mail-feed/run"'));
        expect(table, isNot(contains('hx-get="/scheduling/jobs/mail-feed/form"')));
        expect(table, isNot(contains('data-delete-url="/scheduling/jobs/mail-feed/delete"')));
        // The prompt row beside it keeps all three.
        expect(table, contains('hx-post="/scheduling/jobs/digest/run"'));
        expect(table, contains('hx-get="/scheduling/jobs/digest/form"'));
        expect(table, contains('data-delete-url="/scheduling/jobs/digest/delete"'));
      });

      test('a delete posted for the shell id surfaces the seam refusal as an error toast', () async {
        final before = File(configPath).readAsStringSync();

        final response = await send('POST', '/scheduling/jobs/mail-feed/delete');

        expect(response.status, 200);
        final toast = (jsonDecode(response.headers['hx-trigger']!) as Map)['dc:toast'] as Map;
        expect(toast['type'], 'error');
        expect(toast['message'], contains('Shell jobs are file-only'));
        expect(File(configPath).readAsStringSync(), before);
      });

      test('an edit form requested for the shell id closes with a not-found toast', () async {
        final response = await send('GET', '/scheduling/jobs/mail-feed/form');

        expect(response.status, 200);
        final toast = (jsonDecode(response.headers['hx-trigger']!) as Map)['dc:toast'] as Map;
        expect(toast['message'], 'Job not found');
        expect(response.body, isNot(contains('mail-feed')));
      });
    });
  });
}

PageContext _context({
  String? dataDir,
  DartclawConfig? config,
  List<Map<String, dynamic>> schedulingJobs = const [],
  List<String> systemJobNames = const [],
}) => PageContext(
  sessions: _NoopSessionService(),
  dataDir: dataDir,
  config: config,
  schedulingJobs: schedulingJobs,
  systemJobNames: systemJobNames,
  sidebarData: () async => (
    main: null,
    dmChannels: <SidebarSession>[],
    groupChannels: <SidebarSession>[],
    activeEntries: <SidebarSession>[],
    archivedEntries: <SidebarSession>[],
    waitingCount: 0,
    showChannels: false,
    tasksEnabled: false,
    activeSessionId: null,
  ),
  restartBannerHtml: () => '',
  buildNavItems: ({required String activePage}) => const <NavItem>[],
);

class _NoopSessionService implements SessionService {
  @override
  Future<Session> getOrCreateByKey(
    String key, {
    SessionType type = SessionType.user,
    String? provider,
    String? securityProfile,
    ExecutionMode? executionMode,
    AgentWorkspace? workspace,
  }) async => Session(
    id: 'session-$key',
    type: type,
    workspace: workspace,
    createdAt: DateTime.now(),
    updatedAt: DateTime.now(),
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
