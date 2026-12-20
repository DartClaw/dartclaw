import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_acp/dartclaw_acp.dart';
import 'package:dartclaw_cli/src/commands/config_loader.dart';
import 'package:dartclaw_cli/src/commands/doctor_command.dart';
import 'package:dartclaw_cli/src/commands/init/setup_checks.dart';
import 'package:dartclaw_cli/src/runner.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show channelExposureWarnings, dartclawVersion, evidenceWithheldNotice;
import 'package:dartclaw_slack/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../helpers/fake_exit.dart';

const _evidenceSlackConfig = r'''
credentials:
  slack_bot: {api_key: '${SLACK_BOT_TOKEN}'}
  slack_app: {api_key: '${SLACK_APP_TOKEN}'}
channels:
  slack:
    enabled: true
    bot_token_credential: slack_bot
    app_token_credential: slack_app
    group_access: allowlist
    group_allowlist:
      - {id: C0ENG, agent: eng-helper, domains: [eng]}
''';

Future<List<DiagnosticRow>> _databaseReady(
  DartclawConfig _, {
  required bool bootstrap,
  required Map<String, String> environment,
}) async => const [];

void main() {
  late Directory root;
  late String dataDir;
  late File config;
  late Map<String, String> environment;
  late List<String> lines;

  setUp(() {
    root = Directory.systemTemp.createTempSync('doctor_command_');
    dataDir = p.join(root.path, 'data');
    environment = {'HOME': p.join(root.path, 'home'), 'PATH': ''};
    config = File(p.join(root.path, 'dartclaw.yaml'));
    lines = [];
  });
  tearDown(() {
    DartclawConfig.clearStoredCredentialProvider();
    root.deleteSync(recursive: true);
  });

  void writeConfig([String extra = '']) {
    config.writeAsStringSync('data_dir: $dataDir\nproviders:\n  claude:\n    executable: unavailable-claude\n$extra');
    if (!Platform.isWindows) Process.runSync('chmod', ['600', config.path]);
  }

  void layout() {
    for (final name in ['workspace', 'sessions', 'logs']) {
      Directory(p.join(dataDir, name)).createSync(recursive: true);
    }
  }

  Future<int> run(
    List<String> args, {
    bool realCredentials = false,
    DatabaseReadinessCheck? databaseReadiness,
    bool containerAvailable = false,
  }) async {
    final runner = DartclawRunner()
      ..addCommand(
        DoctorCommand(
          setupChecks: SetupChecks(
            databaseReadiness: databaseReadiness ?? _databaseReady,
            probeBinary: (_) async => (outcome: BinaryProbeOutcome.responded, version: '2.1.80'),
            portFree: (_, _) async => true,
            providerVerified: realCredentials ? null : (_, _, _, {required hostExecution}) async => null,
            runCommand: (_, args) async => containerAvailable
                ? ProcessResult(0, 0, args.first == 'ps' ? '' : 'amd64', '')
                : ProcessResult(0, 1, '', ''),
            slackClientFactory: (_) => FakeSlackWebApi(),
          ),
          writeLine: lines.add,
          exitFn: fakeExit,
          environment: environment,
          platformCapabilities: PlatformCapabilities(operatingSystem: 'linux', environment: environment),
        ),
      );
    try {
      await runner.run(['--config', config.path, 'doctor', ...args]);
      return 0;
    } on FakeExit catch (error) {
      return error.code;
    }
  }

  Map<String, dynamic> json() => jsonDecode(lines.single) as Map<String, dynamic>;

  test('S01 healthy stopped instance passes using its stored subscription without exposing it', () async {
    writeConfig();
    layout();
    SubscriptionCredentialStore.open(
      credentialsDir: p.join(dataDir, 'credentials'),
      environment: environment,
    ).storeClaudeSetupToken('sk-ant-oat01-DOCTOR-SECRET');
    expect(await run([], realCredentials: true), 0);
    expect(lines.any((line) => line.startsWith('[warn]') || line.startsWith('[fail]')), isFalse);
    expect(
      lines.where((line) => line.startsWith('[skip]')),
      everyElement(allOf(contains('container.'), contains('Container isolation is disabled.'))),
    );
    expect(
      lines.join('\n'),
      allOf(contains(config.path), isNot(contains('sk-ant-oat01')), isNot(contains('DOCTOR-SECRET'))),
    );
    expect(lines.last, matches(r'\d+ pass, 0 warn, 0 fail, 4 skip'));
  });

  test('S08 repairs only missing layout directories while config failure and YAML bytes remain', () async {
    writeConfig('    auth: nonsense\n');
    Directory(p.join(dataDir, 'workspace')).createSync(recursive: true);
    final bytes = config.readAsBytesSync();
    expect(await run([]), 1);
    expect(lines.join('\n'), contains('dartclaw doctor --fix'));
    expect(Directory(p.join(dataDir, 'sessions')).existsSync(), isFalse);
    lines.clear();
    expect(await run(['--fix', '--json']), 1);
    final report = json();
    final rows = (report['checks'] as List).cast<Map<String, dynamic>>();
    expect(rows.singleWhere((r) => r['id'] == 'data_dir.layout')['fixed'], isTrue);
    expect(rows.where((r) => r['id'] == 'config.valid').any((r) => r['status'] == 'fail'), isTrue);
    expect(
      Directory(dataDir).listSync().map((entry) => p.basename(entry.path)),
      unorderedEquals(['workspace', 'sessions', 'logs']),
    );
    expect(config.readAsBytesSync(), bytes);
  });

  test('S09 human and JSON forms carry identical row ids and statuses with the same exit code', () async {
    writeConfig('credentials:\n  brave:\n    type: api-key\n    api_key: DOCTOR-LITERAL-SECRET\n');
    layout();
    expect(await run([]), 1);
    final human = [
      for (final line in lines)
        if (line.startsWith('[')) line.split(' ').take(2).join(' '),
    ];
    lines.clear();
    expect(await run(['--json']), 1);
    final report = json();
    expect(report.keys, unorderedEquals(['version', 'config_path', 'server', 'checks', 'summary']));
    expect(report['version'], dartclawVersion);
    expect(report['config_path'], config.path);
    expect(report['server'], isNull);
    final rows = (report['checks'] as List).cast<Map<String, dynamic>>();
    expect(rows.map((r) => '[${r['status']}] ${r['id']}'), human);
    expect(lines.single, isNot(contains('DOCTOR-LITERAL-SECRET')));
    expect((report['summary'] as Map).keys, unorderedEquals(['pass', 'warn', 'fail', 'skip']));
  });

  for (final (provider, inboxEnabled, withSlack) in [
    ('codex', true, false),
    ('codex', true, true),
    ('claude', true, true),
    ('codex', false, true),
  ]) {
    test('doctor evidence notice for $provider, inbox=$inboxEnabled, slack=$withSlack', () async {
      layout();
      if (withSlack) environment.addAll({'SLACK_BOT_TOKEN': 'fixture-bot', 'SLACK_APP_TOKEN': 'fixture-app'});
      writeConfig('''
  codex:
    executable: unavailable-codex
    approval: on-request
agent:
  provider: $provider
  agents:
    eng-helper: {execution: host, tools: [context_research]}
knowledge:
  inbox:
    enabled: $inboxEnabled
${withSlack ? _evidenceSlackConfig : ''}
''');
      final loaded = loadCliConfig(configPath: config.path, env: environment, resolveStoredCredentials: false);
      final notice = evidenceWithheldNotice(loaded, HarnessFactory());
      final shouldWarn = provider == 'codex' && inboxEnabled;

      expect(await run([]), 0, reason: lines.join('\n'));
      final position = lines.indexWhere((line) => line.startsWith('[warn] context_research.evidence'));
      if (shouldWarn) {
        expect(position, isNonNegative, reason: lines.join('\n'));
        expect(lines[position + 1], '    $notice');
      } else {
        expect(lines, isNot(contains(contains('context_research.evidence'))));
      }

      lines.clear();
      expect(await run(['--json']), 0, reason: lines.join('\n'));
      final rows = (json()['checks'] as List).cast<Map<String, dynamic>>();
      final evidence = rows.where((row) => row['id'] == 'context_research.evidence');
      if (shouldWarn) {
        expect(evidence.single['status'], 'warn');
        expect(evidence.single['detail'], [notice]);
      } else {
        expect(evidence, isEmpty);
      }
      if (withSlack) {
        final exposure = rows.where((row) => row['id'] == 'channels.exposure').single;
        expect(exposure['status'], 'warn');
        expect(exposure['detail'], isNot(contains(notice)));
      }
    });
  }

  group('channel exposure', () {
    Iterable<Map<String, dynamic>> exposureRows() => (json()['checks'] as List<dynamic>)
        .cast<Map<String, dynamic>>()
        .where((row) => row['id'] == 'channels.exposure');

    test('doctor warns about unlabelled Slack evidence in both output formats', () async {
      environment.addAll({'SLACK_BOT_TOKEN': 'fixture-bot', 'SLACK_APP_TOKEN': 'fixture-app'});
      layout();
      writeConfig(r'''
container:
  enabled: true
agent:
  execution: host
  agents:
    eng-helper: {execution: container, tools: [file_read]}
credentials:
  slack_bot: {api_key: '${SLACK_BOT_TOKEN}'}
  slack_app: {api_key: '${SLACK_APP_TOKEN}'}
channels:
  slack:
    enabled: true
    bot_token_credential: slack_bot
    app_token_credential: slack_app
    group_access: allowlist
    group_allowlist:
      - {id: C0ENG, agent: eng-helper, domains: [eng]}
      - {id: C0OPS, agent: eng-helper, domains: [eng]}
      - {id: C0GEN, agent: eng-helper, domains: [eng]}
    history_feed:
      enabled: true
      channels: [C0ENG, {id: C0OPS, domains: [ops]}, {id: C0GEN, domains: []}, C0RND]
knowledge:
  inbox:
    enabled: true
''');
      const expected = [
        'Channel exposure: channels.slack.history_feed.channels "C0GEN" has no domains. '
            'Its evidence records will be invisible to filtered readers.',
        'Channel exposure: channels.slack.history_feed.channels "C0RND" has no domains. '
            'Its evidence records will be invisible to filtered readers.',
      ];

      expect(await run([], containerAvailable: true), 0, reason: lines.join('\n'));
      final warning = lines.indexWhere((line) => line.startsWith('[warn] channels.exposure'));
      expect(warning, isNonNegative, reason: lines.join('\n'));
      expect(lines.skip(warning + 1).take(expected.length), expected.map((line) => '    $line'));
      expect(lines[warning + 1 + expected.length], contains('docs/guide/security.md'));

      lines.clear();
      expect(await run(['--json'], containerAvailable: true), 0, reason: lines.join('\n'));
      expect(exposureRows().single['status'], 'warn');
      expect(exposureRows().single['detail'], expected);
    });

    test('human and JSON doctor report every exposure in the shared evaluation order', () async {
      environment.addAll({
        'SLACK_BOT_TOKEN': 'xoxb-doctor-exposure-fixture',
        'SLACK_APP_TOKEN': 'xapp-doctor-exposure-fixture',
      });
      writeConfig(r'''
  codex-never:
    executable: unavailable-codex
    family: codex
    approval: never
  codex-unset:
    executable: unavailable-codex
    family: codex
credentials:
  slack_bot:
    type: api-key
    api_key: ${SLACK_BOT_TOKEN}
  slack_app:
    type: api-key
    api_key: ${SLACK_APP_TOKEN}
gateway:
  auth_mode: token
container:
  enabled: true
agent:
  provider: claude
  execution: host
  agents:
    a-host: {execution: host, tools: [file_read]}
    a-never: {provider: codex-never, execution: container, tools: [file_read]}
    a-unset: {provider: codex-unset, execution: container, tools: [file_read]}
    a-acp: {provider: acp-worker, execution: host, tools: [file_read]}
    a-safe: {execution: container, tools: [file_read]}
    b-host: {execution: host, tools: [file_read]}
harness:
  acp:
    agents:
      acp-worker:
        binary: unavailable-acp
        topology: direct
        model_provider: anthropic
        verification: a0_1_goose_direct
channels:
  slack:
    enabled: true
    bot_token_credential: slack_bot
    app_token_credential: slack_app
    group_access: open
    dm_allowlist:
      - {id: U0MIX, agent: a-host}
    group_allowlist:
      - C0TEAM
      - {id: C0HOST, agent: a-host, domains: [eng]}
      - {id: C0NEVER, agent: a-never, domains: [eng]}
      - {id: C0UNSET, agent: a-unset, domains: [eng]}
      - {id: C0ACP, agent: a-acp, domains: [eng]}
      - {id: C0SAFE, agent: a-safe, domains: [eng]}
      - {id: C0PLAIN, agent: b-host}
''');
      layout();
      final loaded = loadCliConfig(configPath: config.path, env: environment, resolveStoredCredentials: false);
      final expected = channelExposureWarnings(loaded, registrations: [const AcpHarnessRegistrar().declare(loaded)]);
      expect(expected, hasLength(7));

      expect(await run([], containerAvailable: true), 0, reason: lines.join('\n'));
      final warning = lines.indexWhere((line) => line.startsWith('[warn] channels.exposure'));
      expect(warning, greaterThanOrEqualTo(0));
      expect(lines.skip(warning + 1).take(expected.length), expected.map((line) => '    $line'));
      expect(lines[warning + 1 + expected.length], contains('docs/guide/security.md'));

      lines.clear();
      expect(await run(['--json'], containerAvailable: true), 0, reason: lines.join('\n'));
      expect(exposureRows().single['status'], 'warn');
      expect(exposureRows().single['detail'], expected);
    });

    test('human and JSON exposure details preserve distinct row ids on one line each', () async {
      layout();
      writeConfig(r'''
channels:
  signal:
    enabled: true
    group_access: allowlist
    group_allowlist:
      - "grp\none"
      - "grp one"
      - "grp\u0085two"
''');
      const expected = [
        r'Channel exposure: channels.signal.group_allowlist row "grp\none" has no bound agent. '
            'Chat is refused without a restricted container agent.',
        'Channel exposure: channels.signal.group_allowlist row "grp one" has no bound agent. '
            'Chat is refused without a restricted container agent.',
        r'Channel exposure: channels.signal.group_allowlist row "grp\u0085two" has no bound agent. '
            'Chat is refused without a restricted container agent.',
      ];

      expect(await run([]), 0);
      final warning = lines.indexWhere((line) => line.startsWith('[warn] channels.exposure'));
      expect(warning, isNonNegative);
      expect(lines.skip(warning + 1).take(expected.length), expected.map((line) => '    $line'));

      lines.clear();
      expect(await run(['--json']), 0);
      expect(exposureRows().single['detail'], expected);
    });

    test('an enabled channel with no exposure passes and no enabled channel omits the row', () async {
      layout();
      writeConfig('''
gateway:
  auth_mode: token
container:
  enabled: true
agent:
  execution: host
  agents:
    eng-helper: {execution: container, tools: [file_read]}
channels:
  signal:
    enabled: true
    group_access: allowlist
    group_allowlist:
      - {id: grp-eng, agent: eng-helper, domains: [eng]}
    dm_allowlist: ["+46700000001"]
''');

      expect(await run([], containerAvailable: true), 0, reason: lines.join('\n'));
      expect(lines, contains(startsWith('[pass] channels.exposure')));

      lines.clear();
      writeConfig();
      expect(await run(['--json']), 0, reason: lines.join('\n'));
      expect(exposureRows(), isEmpty);
    });

    test('a refused harness declaration skips exposure evaluation with its error', () async {
      layout();
      writeConfig('''
channels:
  signal:
    enabled: true
    group_allowlist: [grp-team]
harness:
  acp:
    agents:
      relay-agent:
        binary: unavailable-acp
        topology: relay
        container_isolation_required: true
        container_profile: workspace
''');
      expect(await run(['--json']), 0, reason: lines.join('\n'));
      final row = exposureRows().single;
      expect(row['status'], 'skip');
      expect(row['summary'], contains('relay-agent'));
      expect(row['summary'], contains('container_isolation_required'));
    });
  });

  test('DR05 malformed credential types cannot expose aliased secrets in either renderer', () async {
    const secret = 'sk-ant-DOCTOR-ALIASED-SECRET';
    writeConfig('credentials:\n  anthropic:\n    api_key: &secret $secret\n    type: *secret\n');
    layout();
    for (final args in [
      <String>[],
      ['--json'],
    ]) {
      lines.clear();
      expect(await run(args), 1);
      expect(lines.join('\n'), allOf(isNot(contains(secret)), isNot(contains('sk-ant-'))));
      expect(lines.join('\n'), contains('credentials.anthropic'));
    }
  });

  test('DR01 shadowed entries survive the fix rerun and only layout directories are created', () async {
    writeConfig('credentials:\n  anthropic:\n    type: api-key\n    api_key: YAML-SECRET\n');
    final credentialsDir = p.join(dataDir, 'credentials');
    NamedCredentialStore.open(
      credentialsDir: credentialsDir,
      environment: environment,
    ).write('anthropic', const CredentialEntry(apiKey: 'STORED-SECRET'));
    expect(await run(['--fix', '--json'], realCredentials: true), 1);
    final rows = (json()['checks'] as List).cast<Map<String, dynamic>>();
    expect(rows.singleWhere((r) => r['id'] == 'secrets.shadowed')['status'], 'fail');
    expect(rows.singleWhere((r) => r['id'] == 'data_dir.layout')['fixed'], isTrue);
    expect(
      Directory(dataDir).listSync().map((e) => p.basename(e.path)),
      unorderedEquals(['credentials', 'workspace', 'sessions', 'logs']),
    );
    expect(Directory(credentialsDir).listSync().map((e) => p.basename(e.path)), ['named']);
    expect(lines.single, allOf(isNot(contains('YAML-SECRET')), isNot(contains('STORED-SECRET'))));
  });

  test('DR02 verification preserves missing stores and existing modes', () async {
    writeConfig();
    layout();
    expect(await run(['--json'], realCredentials: true), 1);
    final credentials = Directory(p.join(dataDir, 'credentials'));
    expect(credentials.existsSync(), isFalse);
    credentials.createSync();
    if (!Platform.isWindows) Process.runSync('chmod', ['755', credentials.path]);
    final before = credentials.statSync().mode;
    lines.clear();
    expect(await run(['--json'], realCredentials: true), 1);
    expect(credentials.statSync().mode, before);
    expect(credentials.listSync(), isEmpty);
  });

  test('DR04 a path collision cannot be reported as fixed', () async {
    writeConfig();
    Directory(dataDir).createSync();
    File(p.join(dataDir, 'sessions')).writeAsStringSync('keep');
    expect(await run(['--fix', '--json']), 1);
    final rows = (json()['checks'] as List).cast<Map<String, dynamic>>();
    final row = rows.singleWhere((r) => r['id'] == 'data_dir.layout');
    expect(row['status'], 'fail');
    expect(row.containsKey('fixed'), isFalse);
    expect(File(p.join(dataDir, 'sessions')).readAsStringSync(), 'keep');
  });

  test('S04 --fix never writes when the loader rejected the config', () async {
    writeConfig('unknown_field: true\n');
    final before = config.readAsBytesSync();
    expect(await run(['--fix', '--json']), 1);
    expect(Directory(dataDir).existsSync(), isFalse);
    expect(config.readAsBytesSync(), before);
  });

  test('--fix reruns PostgreSQL readiness with empty-schema bootstrap enabled', () async {
    writeConfig();
    layout();
    final bootstrapRequests = <bool>[];

    expect(
      await run(
        ['--fix'],
        databaseReadiness: (_, {required bootstrap, required environment}) async {
          bootstrapRequests.add(bootstrap);
          return const [];
        },
      ),
      0,
    );

    expect(bootstrapRequests, [false, true]);
  });
}
