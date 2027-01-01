import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dartclaw_cli/src/commands/serve_command.dart';
import 'package:dartclaw_cli/src/runner.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show AssetResolver, LogService;
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show embeddedWorkflowAssets;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart' show Handler, Request;
import 'package:test/test.dart';

import '../helpers/log_service_capture.dart';

const _editedPlan = '''
name: implement-plan
description: Hand edited
steps:
  - id: work
    name: Work
    prompt: Do the work.
''';

late String _templatesDir;
late List<LogRecord> _testLogRecords;
late StreamSubscription<LogRecord> _testLogSubscription;

Future<String> _resolveServerAssetDir(String child) async {
  final uri = await Isolate.resolvePackageUri(Uri.parse('package:dartclaw_runtime/dartclaw_runtime.dart'));
  if (uri == null) throw StateError('Could not resolve package:dartclaw_runtime.');
  return p.join(File.fromUri(uri).parent.path, 'src', child);
}

class _ExitIntercept implements Exception {
  final int code;
  new(this.code);
}

class _WorkerHarness extends FakeAgentHarness {
  @override
  Future<TurnResult> turn({
    required String sessionId,
    required List<Map<String, dynamic>> messages,
    required String systemPrompt,
    Map<String, dynamic>? mcpServers,
    String? providerSessionId,
    bool requestProviderSessionResume = false,
    String? directory,
    String? model,
    String? effort,
    int? maxTurns,
    String? agentId,
    Map<String, dynamic>? outputSchema,
  }) async => const TurnResult();
}

HarnessFactory _harnessFactory() {
  final factory = HarnessFactory();
  factory.register('claude', (_) => _WorkerHarness());
  return factory;
}

FullTextIndex _inMemorySearchIndex(
  DatabaseBackend backend,
  PostgresFtsTable table, {
  required bool withinTransaction,
}) => InMemoryFullTextIndex();

DartclawConfig _config(
  String dataDir, {
  required String templatesDir,
  required String staticDir,
  bool devMode = false,
}) {
  return DartclawConfig(
    container: const ContainerConfig(enabled: false),
    gateway: const GatewayConfig(authMode: 'none'),
    credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'test-key')}),
    server: ServerConfig(
      dataDir: dataDir,
      templatesDir: templatesDir,
      staticDir: staticDir,
      devMode: devMode,
      claudeExecutable: Platform.resolvedExecutable,
    ),
  );
}

Future<({Handler handler, List<LogRecord> logs})> _startUntilBindFailure(
  DartclawConfig config, {
  List<String> arguments = const ['serve'],
}) async {
  late Handler handler;
  final command = ServeCommand(
    config: config,
    environment: {'DARTCLAW_HOME': config.server.dataDir},
    taskBackendFactory: (_) async => openPreparedTaskBackend(),
    searchIndexFactory: _inMemorySearchIndex,
    harnessFactory: _harnessFactory(),
    serverFactory: (server) => server,
    serveFn: (candidate, address, port) async {
      handler = candidate;
      throw const SocketException('Address already in use');
    },
    stderrLine: (_) {},
    exitFn: (code) => throw _ExitIntercept(code),
    assetResolver: const AssetResolver(),
  );
  final runner = DartclawRunner()..addCommand(command);
  final logs = await captureLogServiceRecords(
    () async {
      await expectLater(runner.run(arguments), throwsA(isA<_ExitIntercept>().having((error) => error.code, 'code', 1)));
    },
    expectedSevereSubstrings: const ['Cannot bind to localhost:3333'],
    failOnUnexpectedSevere: true,
  );
  return (handler: handler, logs: logs);
}

Future<String> _get(Handler handler, String path) async {
  final response = await handler(Request('GET', Uri.parse('http://localhost$path')));
  final body = await response.readAsString();
  expect(response.statusCode, 200, reason: body);
  return body;
}

void _copyDirectory(Directory source, Directory target) {
  target.createSync(recursive: true);
  for (final entity in source.listSync(recursive: true)) {
    final destination = p.join(target.path, p.relative(entity.path, from: source.path));
    if (entity is Directory) {
      Directory(destination).createSync(recursive: true);
    } else if (entity is File) {
      Directory(p.dirname(destination)).createSync(recursive: true);
      entity.copySync(destination);
    }
  }
}

void main() {
  setUpAll(() async {
    _templatesDir = await _resolveServerAssetDir('templates');
  });

  setUp(() {
    LogService.suppressOutputForTests = true;
    _testLogRecords = [];
    _testLogSubscription = Logger.root.onRecord.listen(_testLogRecords.add);
  });

  tearDown(() async {
    await _testLogSubscription.cancel();
    LogService.suppressOutputForTests = false;
  });

  test('embedded fallback serves static assets and writes no skill or workflow definition', () async {
    final tempDir = Directory.systemTemp.createTempSync('dartclaw_embedded_assets_');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final dataDir = p.join(tempDir.path, 'data');

    final started = await _startUntilBindFailure(
      _config(
        dataDir,
        templatesDir: p.join(tempDir.path, 'missing-templates'),
        staticDir: p.join(tempDir.path, 'missing-static'),
      ),
    );

    final response = await started.handler(Request('GET', Uri.parse('http://localhost/static/tokens.css')));
    expect(response.statusCode, 200);
    expect(response.headers['content-type'], startsWith('text/css'));
    expect(started.logs.any((record) => record.message == 'Assets: embedded'), isTrue);
    expect(
      [
        for (final definition in jsonDecode(await _get(started.handler, '/api/workflows/definitions')) as List)
          (definition as Map)['name'],
      ],
      ['implement-plan'],
    );
    expect(Directory(p.join(dataDir, 'workflows')).existsSync(), isFalse);
    for (final provider in ['.agents', '.claude']) {
      expect(Directory(p.join(dataDir, provider)).existsSync(), isFalse, reason: provider);
    }
  });

  test('a workflows built-in directory from an earlier version is logged once and not loaded', () async {
    final tempDir = Directory.systemTemp.createTempSync('dartclaw_retired_built_ins_');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final dataDir = p.join(tempDir.path, 'data');
    final shipped = embeddedWorkflowAssets['workflows/implement-plan.yaml']!;
    final retired = File(p.join(dataDir, 'workflows', 'built-in', 'implement-plan.yaml'))
      ..createSync(recursive: true)
      ..writeAsStringSync(_editedPlan);
    final config = _config(
      dataDir,
      templatesDir: p.join(tempDir.path, 'missing-templates'),
      staticDir: p.join(tempDir.path, 'missing-static'),
    );
    Iterable<LogRecord> notices(List<LogRecord> logs) =>
        logs.where((record) => record.level == Level.WARNING && record.message.contains(retired.parent.path));

    final first = await _startUntilBindFailure(config);
    expect(notices(first.logs), hasLength(1));
    expect(await _get(first.handler, '/api/workflows/definitions/implement-plan'), shipped);

    final second = await _startUntilBindFailure(config);
    expect(notices(second.logs), isEmpty);
    expect(await _get(second.handler, '/api/workflows/definitions/implement-plan'), shipped);
    expect(retired.readAsStringSync(), _editedPlan);
  });

  test('serve reads the built-ins from the binary beside an unnamed source checkout', () async {
    final tempDir = Directory.systemTemp.createTempSync('dartclaw_undiscovered_checkout_');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final checkout = Directory(p.join(tempDir.path, 'checkout'));
    File(p.join(checkout.path, 'packages/dartclaw_workflow/lib/src/workflow/definitions/implement-plan.yaml'))
      ..createSync(recursive: true)
      ..writeAsStringSync(_editedPlan);

    final started = await IOOverrides.runZoned(
      () => _startUntilBindFailure(
        _config(
          p.join(tempDir.path, 'data'),
          templatesDir: p.join(tempDir.path, 'missing-templates'),
          staticDir: p.join(tempDir.path, 'missing-static'),
        ),
      ),
      getCurrentDirectory: () => checkout,
    );

    expect(
      await _get(started.handler, '/api/workflows/definitions/implement-plan'),
      embeddedWorkflowAssets['workflows/implement-plan.yaml'],
    );
  });

  test('explicit directories win over embedded assets', () async {
    final tempDir = Directory.systemTemp.createTempSync('dartclaw_explicit_assets_');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final templates = Directory(p.join(tempDir.path, 'templates'));
    final staticAssets = Directory(p.join(tempDir.path, 'static'))..createSync(recursive: true);
    _copyDirectory(Directory(_templatesDir), templates);
    File(p.join(staticAssets.path, 'custom.css')).writeAsStringSync('body { color: purple; }');

    final started = await _startUntilBindFailure(
      _config(tempDir.path, templatesDir: templates.path, staticDir: staticAssets.path),
      arguments: ['serve', '--templates-dir', templates.path, '--static-dir', staticAssets.path],
    );

    final response = await started.handler(Request('GET', Uri.parse('http://localhost/static/custom.css')));
    expect(response.statusCode, 200);
    expect(started.logs.any((record) => record.message.startsWith('Assets: explicitConfig')), isTrue);
  });

  test('dev source tree serves live filesystem assets', () async {
    final tempDir = Directory.systemTemp.createTempSync('dartclaw_dev_assets_');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final root = Directory(p.join(tempDir.path, 'checkout'))..createSync(recursive: true);
    final templates = Directory(p.join(root.path, 'packages', 'dartclaw_runtime', 'lib', 'src', 'templates'));
    final staticAssets = Directory(p.join(root.path, 'packages', 'dartclaw_runtime', 'lib', 'src', 'static'))
      ..createSync(recursive: true);
    _copyDirectory(Directory(_templatesDir), templates);
    File(p.join(staticAssets.path, 'live.css')).writeAsStringSync('/* local edit */');

    final started = await _startUntilBindFailure(
      _config(tempDir.path, templatesDir: templates.path, staticDir: staticAssets.path, devMode: true),
    );

    final response = await started.handler(Request('GET', Uri.parse('http://localhost/static/live.css')));
    expect(await response.readAsString(), '/* local edit */');
    expect(started.logs.any((record) => record.message.startsWith('Assets: devSourceTree')), isTrue);
  });

  test('partial explicit directories fail instead of using embedded assets', () async {
    final tempDir = Directory.systemTemp.createTempSync('dartclaw_partial_assets_');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final stderrLines = <String>[];
    final staticAssets = Directory(p.join(tempDir.path, 'static'))..createSync();
    final command = ServeCommand(
      config: _config(
        tempDir.path,
        templatesDir: p.join(tempDir.path, 'missing-templates'),
        staticDir: staticAssets.path,
      ),
      environment: {'DARTCLAW_HOME': tempDir.path},
      taskBackendFactory: (_) async => openPreparedTaskBackend(),
      stderrLine: stderrLines.add,
      exitFn: (code) => throw _ExitIntercept(code),
    );

    await expectLater(
      (DartclawRunner()..addCommand(command)).run(['serve', '--static-dir', staticAssets.path]),
      throwsA(isA<_ExitIntercept>().having((error) => error.code, 'code', 1)),
    );
    expect(stderrLines.join('\n'), contains('Explicit asset directories are incomplete'));
  });
}
