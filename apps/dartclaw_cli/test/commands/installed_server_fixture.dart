import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'installation_live_support.dart';

final class InstalledServer {
  new(this.fixture, this.port, this.binary);
  final TestPostgresInstallation fixture;
  final int port;
  final String binary;
  // Compile the actual entry once for all fresh processes. Running dart run would contend on test hooks.
  static late String _kernel;
  static Future<void> compile({bool workflow = false}) async {
    final cli = await Isolate.resolvePackageUri(Uri.parse('package:dartclaw_cli/src/runner.dart'));
    final root = cli!.resolve('../../bin/');
    // The gate shares a fresh directory across processes and search modes. Publish only complete kernels.
    final shared = Platform.environment['DARTCLAW_TEST_CLI_KERNELS'];
    final directory = shared == null ? await Directory.systemTemp.createTemp('installed-cli-') : Directory(shared);
    if (shared == null) addTearDown(() => directory.delete(recursive: true));
    _kernel = p.join(directory.path, 'dartclaw.dill');
    for (final name in ['dartclaw', if (workflow) 'dartclaw_workflow']) {
      final binary = root.resolve('$name.dart').toFilePath();
      final output = p.join(directory.path, '$name.dill');
      if (await File(output).exists()) continue;
      final temporary = File('$output.$pid.tmp');
      final result = await Process.run(Platform.resolvedExecutable, [
        'compile',
        'kernel',
        binary,
        '-o',
        temporary.path,
      ]);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      await temporary.rename(output);
    }
  }

  String token = 'SyntheticLocalInstallX9';
  Map<String, String> environment({String? dsn}) => {
    ...installationEnvironment(fixture, dsn: dsn),
    'PATH': '/usr/bin:/bin',
    'FIXTURE_ACCESS_TOKEN': token,
  };

  Future<ProcessResult> command(List<String> arguments, {String? dsn, bool workflow = false}) async {
    final entry = workflow ? binary.replaceFirst('dartclaw.dill', 'dartclaw_workflow.dill') : binary;
    return Process.run(
      Platform.resolvedExecutable,
      [entry, ...arguments],
      workingDirectory: fixture.root.path,
      environment: environment(dsn: dsn),
      includeParentEnvironment: false,
    );
  }

  final logs = <String>[];
  Process? process;
  final client = HttpClient();
  Directory get sessions => Directory(p.join(fixture.root.path, 'sessions'));
  static Future<InstalledServer> create(TestPostgresInstallation fixture, {bool hybrid = false, Uri? embedding}) async {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final app = InstalledServer(fixture, socket.port, _kernel);
    await socket.close();
    addTearDown(() async {
      app.client.close(force: true);
      await app.close();
    });
    await (await fixture.open(initialize: true, hybrid: hybrid)).close();
    final stub = File(p.join(fixture.root.path, 'provider'));
    await stub.writeAsString('''#!${Platform.resolvedExecutable}
import 'dart:convert';
import 'dart:io';
Future<void> main(List<String> args) async {
  if (args.contains('--version')) {
    print('2.1.80');
    return;
  }
  await for (final line in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    final event = jsonDecode(line) as Map;
    if (event['type'] == 'control_request') {
      print(jsonEncode({'type': 'control_response', 'response': {'subtype':'success','request_id':event['request_id'],'response':{}}}));
    } else if (event['type'] == 'user') {
      print(jsonEncode({'type':'system','subtype':'init','session_id':'synthetic-session'}));
      print(jsonEncode({'type':'result','result':'Fixture response','is_error':false,'session_id':'synthetic-session','usage':{'input_tokens':7,'output_tokens':3}}));
    }
  }
}
''');
    expect((await Process.run('chmod', ['700', stub.path])).exitCode, 0);
    await secureWriteFile(File(p.join(fixture.root.path, 'dartclaw.yaml')), '''
data_dir: ${fixture.root.path}
host: 127.0.0.1
port: ${app.port}
database:
  url: \${DARTCLAW_DATABASE_URL}
  pool_size: 3
agent:
  provider: claude
providers:
  claude:
    executable: ${stub.path}
    pool_size: 1
container:
  enabled: false
gateway:
  auth_mode: token
  token: \${FIXTURE_ACCESS_TOKEN}
search:
  backend: ${hybrid ? 'hybrid' : 'lexical'}
${embedding == null ? '' : '''  embedding:
    provider: http
    endpoint: $embedding
    model: installed-synthetic-vector
'''}
credentials:
  anthropic:
    api_key: SyntheticProviderKeyQ8
''');
    return app;
  }

  Future<void> start() async {
    final child = process = await Process.start(
      Platform.resolvedExecutable,
      [binary, 'serve'],
      workingDirectory: fixture.root.path,
      environment: environment(),
      includeParentEnvironment: false,
    );
    final lines = logs..clear();
    for (final stream in [child.stdout, child.stderr]) {
      stream.transform(utf8.decoder).transform(const LineSplitter()).listen(lines.add);
    }
    var exited = false;
    unawaited(child.exitCode.then((_) => exited = true));
    for (var attempt = 0; attempt < 400 && !exited; attempt++) {
      try {
        await get('/health');
        return;
      } on SocketException {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    fail('serve failed to start\n${lines.join('\n')}');
  }

  Future<void> close() async {
    final child = process;
    if (child == null) return;
    process = null;
    child.kill(ProcessSignal.sigint);
    expect(await child.exitCode.timeout(const Duration(seconds: 15)), 0, reason: logs.join('\n'));
  }

  Future<String> createSession() async {
    final session = await request('POST', '/api/sessions');
    return (jsonDecode(session) as Map)['id'] as String;
  }

  Future<Map<String, dynamic>> turn(String id, String message, String bytes) async {
    final encoded = utf8.encode(bytes);
    final uploaded = await request(
      'POST',
      '/api/sessions/$id/attachments',
      body: {
        'filename': '$message.txt',
        'mediaType': 'text/plain',
        'size': encoded.length,
        'contentBase64': base64Encode(encoded),
      },
    );
    final metadata = jsonDecode(uploaded) as Map<String, dynamic>;
    await request(
      'POST',
      '/api/sessions/$id/send',
      status: 202,
      body: {
        'message': message,
        'attachments': jsonEncode([metadata]),
      },
    );
    for (var attempt = 0; attempt < 250; attempt++) {
      final history = jsonDecode(await get('/api/sessions/$id/messages')) as List;
      if (history.isNotEmpty &&
          (history.last as Map)['content'] == 'Fixture response' &&
          history.any((m) => (m as Map)['content'] == message)) {
        return metadata;
      }
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
    fail('Turn did not settle: ${await get('/api/sessions/$id/messages')}');
  }

  Future<String> get(String path) => request('GET', path);
  Future<String> request(
    String method,
    String path, {
    int? status,
    Map<String, Object?>? body,
    bool owner = true,
    String? credential,
  }) async {
    final req = await client.openUrl(method, Uri.parse('http://127.0.0.1:$port$path'));
    req.headers.set('accept', 'application/json');
    if (owner) req.headers.set('authorization', 'Bearer ${credential ?? token}');
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(body));
    }
    final response = await req.close();
    final data = await response.transform(utf8.decoder).join();
    expect(response.statusCode, status ?? (method == 'POST' ? 201 : 200), reason: '$path $data');
    return data;
  }
}
