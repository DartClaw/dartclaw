import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_client/dartclaw_client.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show dartclawVersion, InstallationOpener;
import 'package:dartclaw_cli/src/commands/status_command.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:test/test.dart';

import '../helpers/fake_api_transport.dart';
import '../helpers/fake_exit.dart';
import '../helpers/fake_installation_opener.dart';

void main() {
  late StatusCommand statusCommand;

  setUp(() {
    statusCommand = StatusCommand();
  });

  group('StatusCommand', () {
    test('can select offline inspection or one operation', () {
      expect(statusCommand.argParser.options.keys, equals(['help', 'offline', 'restore', 'operation']));
    });

    test('a truncated operator reply never falls through to local inspection', () async {
      final status = StatusCommand(
        config: const DartclawConfig(),
        openInstallation: const InstallationOpener(),
        apiClient: DartclawApiClient(
          baseUri: Uri.parse('https://remote.example'),
          transport: FakeApiTransport(
            sendResponses: [
              jsonResponse(200, {
                'status': 'healthy',
                'uptime_s': 31,
                'worker_state': 'idle',
                'version': dartclawVersion,
                'storage': {'ready': true},
              }),
              ApiResponse(
                statusCode: 200,
                headers: const {},
                body: Stream.error(const HttpException('protected canary')),
              ),
            ],
          ),
        ),
        exitFn: fakeExit,
        writeLine: (line) => expect(line, 'Details: unavailable'),
      );
      final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(status);
      await expectLater(runner.run(['status', '--operation', 'schedule:key']), throwsA(isA<FakeExit>()));
    });

    test('a running server reports its health and the local installation', () async {
      final output = <String>[];
      await StatusCommand(
        config: const DartclawConfig(),
        openInstallation: _installation(),
        apiClient: _healthClient(),
        writeLine: output.add,
        exitFn: fakeExit,
        stderrLine: (line) => fail(line),
      ).run();

      expect(output, [
        'DartClaw Status',
        '  Server:    running at http://localhost:3333 (v$dartclawVersion, up 3h 12m)',
        '  Harness:   idle',
        '  Sessions:  1',
        'Index: current',
      ]);
    });

    test('server and token overrides reach the health endpoint without loading config again', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final port = server.port;
      addTearDown(() => server.close(force: true));
      final requestHandled = server.first.then((request) async {
        expect(request.method, 'GET');
        expect(request.uri.path, '/health');
        expect(request.headers.value('authorization'), 'Bearer remote-token');
        request.response.write(
          jsonEncode({'status': 'healthy', 'uptime_s': 11520, 'worker_state': 'idle', 'version': dartclawVersion}),
        );
        await request.response.close();
      });
      final output = <String>[];
      final runner = CommandRunner<void>('dartclaw', 'test')
        ..argParser.addOption('server')
        ..argParser.addOption('token')
        ..addCommand(
          StatusCommand(
            config: DartclawConfig(gateway: const GatewayConfig(authMode: 'none')),
            openInstallation: _installation(),
            writeLine: output.add,
            stderrLine: (line) => fail(line),
            exitFn: fakeExit,
          ),
        );
      await runner.run(['--server', 'http://127.0.0.1:$port', '--token', 'remote-token', 'status']);
      await requestHandled;
      expect(output[1], '  Server:    running at http://127.0.0.1:$port (v$dartclawVersion, up 3h 12m)');
    });

    test('refused probe reports not running and still reports the local installation', () async {
      final output = <String>[];
      final errors = <String>[];
      await StatusCommand(
        config: const DartclawConfig(),
        openInstallation: _installation(),
        apiClient: DartclawApiClient(
          baseUri: Uri.parse('http://localhost:3333'),
          transport: _FailedProbeTransport(DartclawApiException('Refused', code: 'CONNECTION_REFUSED')),
        ),
        writeLine: output.add,
        stderrLine: errors.add,
        exitFn: fakeExit,
      ).run();
      expect(output, [
        'DartClaw Status',
        '  Server:    not running at http://localhost:3333',
        '  Sessions:  1',
        'Index: current',
      ]);
      expect(errors, isEmpty);
    });

    for (final (name, transport, message) in <(String, ApiTransport, String)>[
      (
        'TLS',
        _FailedProbeTransport(
          DartclawApiException(
            'TLS handshake failed for https://remote.example:4000: certificate',
            code: 'TLS_HANDSHAKE_FAILED',
          ),
        ),
        'TLS handshake failed for https://remote.example:4000: certificate',
      ),
      (
        '502',
        FakeApiTransport(
          sendResponses: [
            ApiResponse(statusCode: 502, headers: const {}, body: Stream.value(utf8.encode('Bad gateway'))),
          ],
        ),
        'The DartClaw server returned an internal error while handling /health.',
      ),
      (
        'non-200 success',
        FakeApiTransport(
          sendResponses: [
            jsonResponse(201, {
              'status': 'healthy',
              'uptime_s': 11520,
              'worker_state': 'idle',
              'version': dartclawVersion,
            }),
          ],
        ),
        'Expected HTTP 200 from /health, received HTTP 201.',
      ),
      (
        'malformed JSON',
        FakeApiTransport(
          sendResponses: [
            ApiResponse(statusCode: 200, headers: const {}, body: Stream.value(utf8.encode('<html>proxy</html>'))),
          ],
        ),
        'Unexpected character',
      ),
      (
        'malformed error code',
        FakeApiTransport(
          sendResponses: [
            jsonResponse(502, {
              'error': {'code': 123, 'message': 'proxy failure'},
            }),
          ],
        ),
        'Invalid error response from /health.',
      ),
      (
        'malformed error message',
        FakeApiTransport(
          sendResponses: [
            jsonResponse(502, {
              'error': {'code': 'PROXY_ERROR', 'message': []},
            }),
          ],
        ),
        'Invalid error response from /health.',
      ),
      (
        'HTTP refusal code collision',
        FakeApiTransport(
          sendResponses: [
            jsonResponse(502, {
              'error': {'code': 'CONNECTION_REFUSED', 'message': 'upstream refused'},
            }),
          ],
        ),
        'upstream refused',
      ),
      ('non-object', FakeApiTransport(sendResponses: [jsonResponse(200, [])]), 'Expected a JSON object from /health.'),
      (
        'missing fields',
        FakeApiTransport(sendResponses: [jsonResponse(200, {})]),
        'Invalid health response from /health.',
      ),
    ]) {
      test('$name probe failure reports unreachable with its origin and message', () async {
        final output = <String>[];
        final runner = CommandRunner<void>('dartclaw', 'test')
          ..argParser.addOption('server')
          ..addCommand(
            StatusCommand(
              config: const DartclawConfig(),
              openInstallation: _installation(),
              apiClient: DartclawApiClient(baseUri: Uri.parse('https://remote.example:4000'), transport: transport),
              writeLine: output.add,
              stderrLine: (line) => fail(line),
              exitFn: fakeExit,
            ),
          );
        await runner.run(['--server', 'https://remote.example:4000', 'status']);
        expect(output, [
          'DartClaw Status',
          '  Server:    unreachable at https://remote.example:4000: $message',
          '  Sessions:  1',
          'Index: current',
        ]);
      });
    }

    test('dropped HTTP exchange reports unreachable and still reports the local installation', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final origin = 'http://127.0.0.1:${server.port}';
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        final socket = await request.response.detachSocket(writeHeaders: false);
        socket.destroy();
      });
      final output = <String>[];
      await StatusCommand(
        config: const DartclawConfig(),
        openInstallation: _installation(),
        apiClient: DartclawApiClient(baseUri: Uri.parse(origin)),
        writeLine: output.add,
        stderrLine: (line) => fail(line),
        exitFn: fakeExit,
      ).run();
      expect(output[1], startsWith('  Server:    unreachable at $origin: Connection closed'));
      expect(output.skip(2), ['  Sessions:  1', 'Index: current']);
    });

    for (final version in [dartclawVersion, '0.0.0-other']) {
      test('health version $version renders mismatch only when needed and probes once', () async {
        final transport = FakeApiTransport(
          sendResponses: [
            jsonResponse(200, {'status': 'healthy', 'uptime_s': 11520, 'worker_state': 'idle', 'version': version}),
          ],
        );
        final output = <String>[];
        await StatusCommand(
          config: const DartclawConfig(),
          openInstallation: _installation(),
          apiClient: DartclawApiClient(baseUri: Uri.parse('http://localhost:3333'), transport: transport),
          writeLine: output.add,
          stderrLine: (line) => fail(line),
          exitFn: fakeExit,
        ).run();
        final mismatch = version == dartclawVersion ? '' : '; CLI is v$dartclawVersion';
        expect(output[1], '  Server:    running at http://localhost:3333 (v$version, up 3h 12m$mismatch)');
        expect(transport.requests.single.method, 'GET');
        expect(transport.requests.single.uri.path, '/health');
      });
    }
  });
}

FakeInstallationOpener _installation() => FakeInstallationOpener(report: {'Sessions': 1, 'Index': 'current'});

DartclawApiClient _healthClient() => DartclawApiClient(
  baseUri: Uri.parse('http://localhost:3333'),
  transport: FakeApiTransport(
    sendResponses: [
      jsonResponse(200, {'status': 'healthy', 'uptime_s': 11520, 'worker_state': 'idle', 'version': dartclawVersion}),
    ],
  ),
);

class _FailedProbeTransport implements ApiTransport {
  final DartclawApiException error;
  new(this.error);
  @override
  Future<ApiResponse> send(ApiRequest request) async => throw error;
  @override
  Future<ApiResponse> openStream(ApiRequest request) => throw StateError('No stream expected');
}
