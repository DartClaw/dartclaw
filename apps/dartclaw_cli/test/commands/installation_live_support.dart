import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_cli/src/commands/cleanup_command.dart';
import 'package:dartclaw_cli/src/commands/config_loader.dart';
import 'package:dartclaw_cli/src/commands/evidence_command.dart';
import 'package:dartclaw_cli/src/commands/doctor_command.dart';
import 'package:dartclaw_cli/src/commands/init/init_command.dart';
import 'package:dartclaw_cli/src/commands/init/setup_checks.dart';
import 'package:dartclaw_cli/src/commands/rebuild_index_command.dart';
import 'package:dartclaw_cli/src/commands/serve_command.dart';
import 'package:dartclaw_cli/src/commands/status_command.dart';
import 'package:dartclaw_cli/src/runner.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show InstallationOpener;
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../helpers/fake_exit.dart';

Map<String, String> installationEnvironment(TestPostgresInstallation fixture, {String? dsn}) => {
  'HOME': fixture.root.path,
  'PATH': '',
  'DARTCLAW_DATABASE_URL': dsn ?? fixture.dsn,
  'DARTCLAW_HOME': fixture.root.path,
  'ANTHROPIC_API_KEY': 'FixtureSyntheticX9',
};

SetupChecks _installationChecks([Map<String, String>? environment]) => SetupChecks(
  loadConfig: environment == null ? null : (path) => loadCliConfig(configPath: path, env: environment),
  openInstallation: const InstallationOpener(),
  probeBinary: (_) async => (outcome: BinaryProbeOutcome.responded, version: '2.1.80'),
  serverHealth: (_, _) async => null,
  writeProbeFile: (_) => fail('doctor wrote to the protected instance before validation'),
  portFree: (_, _) async => true,
  providerVerified: (_, _, _, {required hostExecution}) async => null,
  runCommand: (_, _) async => ProcessResult(0, 1, '', ''),
);

Future<String> doctor(TestPostgresInstallation fixture, {bool fix = false, String? dsn}) async {
  final lines = <String>[];
  final runner = DartclawRunner()
    ..addCommand(
      DoctorCommand(
        setupChecks: _installationChecks(),
        writeLine: lines.add,
        exitFn: fakeExit,
        environment: installationEnvironment(fixture, dsn: dsn),
      ),
    );
  try {
    await runner.run(['--config', p.join(fixture.root.path, 'dartclaw.yaml'), 'doctor', if (fix) '--fix']);
  } on FakeExit catch (error) {
    expect(error.code, 1);
  }
  return lines.join('\n');
}

Future<Map<String, Object>> snapshot(Directory root) async => {
  await for (final entry in root.list(recursive: true, followLinks: false))
    p.relative(entry.path, from: root.path): entry is File
        ? await entry.readAsBytes()
        : await FileSystemEntity.type(entry.path, followLinks: false),
};

Future<String> offline(DartclawConfig config, String command) async {
  final lines = <String>[];
  const open = InstallationOpener();
  final runner = CommandRunner<void>('dartclaw', 'test')
    ..addCommand(EvidenceCommand(config: config, writeLine: lines.add, exitFn: fakeExit))
    ..addCommand(StatusCommand(config: config, openInstallation: open, writeLine: lines.add, exitFn: fakeExit))
    ..addCommand(CleanupCommand(config: config, openInstallation: open, writeLine: lines.add, exitFn: fakeExit))
    ..addCommand(RebuildIndexCommand(config: config, openInstallation: open, writeLine: lines.add, exitFn: fakeExit))
    ..addCommand(
      ServeCommand(
        config: config,
        openInstallation: open,
        stderrLine: lines.add,
        exitFn: fakeExit,
        serveFn: (_, _, _) => fail('serve started on incompatible storage'),
      ),
    );
  try {
    await runner.run(command.split(' '));
  } on FakeExit catch (error) {
    lines.add('exit=${error.code}');
  } on StorageException catch (error) {
    lines.add(error.message);
    lines.add('exit=1');
  }
  return lines.join('\n');
}

Future<void> provisionWithInit(
  TestPostgresInstallation fixture, {
  String? dsn,
  bool manual = false,
  bool? exportUrl,
  bool skipLaunch = true,
  void Function()? beforeProvision,
  String? configPath,
  List<String>? output,
}) async {
  final environment = installationEnvironment(fixture, dsn: dsn);
  if (!(exportUrl ?? manual)) environment.remove('DARTCLAW_DATABASE_URL');
  final runner = DartclawRunner()
    ..addCommand(
      InitCommand(
        environment: environment,
        hasTerminal: () => false,
        writeLine: (line) => output?.add(line),
        setupChecks: _installationChecks(environment),
        provisionDatabase: ({adminUrl, storedRuntimeDsn, resetPassword = false, required environment}) async {
          if (manual) fail('manual setup provisioned the database');
          beforeProvision?.call();
          return PostgresProvisioning(
            runtimeDsn: dsn ?? fixture.dsn,
            databaseIdentity: 'fixture',
            changes: ['created database'],
          );
        },
      ),
    );
  await runner.run([
    if (configPath != null) ...['--config', configPath],
    'init',
    '--non-interactive',
    '--provider',
    'claude',
    '--auth-claude',
    'env',
    '--model-claude',
    'sonnet',
    '--instance-dir',
    fixture.root.path,
    '--gateway-auth',
    'none',
    if (!skipLaunch) ...['--launch', 'foreground'],
    manual ? '--no-provision-database' : '--provision-database',
    '--skip-verify',
  ]);
}

DartclawConfig installationConfig(TestPostgresInstallation fixture) => DartclawConfig(
  server: ServerConfig(port: 0, dataDir: fixture.root.path, claudeExecutable: Platform.resolvedExecutable),
  database: DatabaseConfig(url: fixture.dsn, urlEnvVars: const ['DARTCLAW_DATABASE_URL']),
  agent: const AgentConfig(provider: 'claude'),
  credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'synthetic-fixture')}),
  providers: ProvidersConfig(entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)}),
  gateway: const GatewayConfig(authMode: 'none'),
);

Future<List<Object?>> databaseSnapshot(PostgresBackend backend) async {
  final tables = await backend.query(
    'SELECT tablename FROM pg_tables WHERE schemaname=current_schema() ORDER BY tablename',
  );
  return [
    ...await backend.query('''
      SELECT c.relname, c.relkind::text, c.oid::bigint AS oid, a.attname, a.atttypid::bigint AS type, a.attnotnull
      FROM pg_class c LEFT JOIN pg_attribute a ON c.oid = a.attrelid
      WHERE c.relnamespace=current_schema()::regnamespace
      ORDER BY c.relname, a.attnum
    '''),
    ...await backend.query(
      'SELECT indexname, indexdef FROM pg_indexes WHERE schemaname=current_schema() ORDER BY indexname',
    ),
    ...await backend.query(
      'SELECT conname, pg_get_constraintdef(oid) AS definition FROM pg_constraint WHERE connamespace=current_schema()::regnamespace ORDER BY conname',
    ),
    for (final table in tables)
      await backend.query('SELECT to_jsonb(t)::text AS contents FROM "${table['tablename']}" t ORDER BY contents'),
  ];
}

Future<void> populateTask(PostgresBackend backend, String id) =>
    DatabaseTaskRepository(backend)
        .insert(Task(id: id, title: 'retain', description: 'setup', createdAt: DateTime.utc(2026, 1, 1)));
