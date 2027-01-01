import 'dart:async';
import 'dart:io';

import 'package:dartclaw_cli/src/commands/serve_command.dart';
import 'package:dartclaw_cli/src/runner.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show InstallationOpener;
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:shelf/shelf_io.dart' as shelf;

Future<void> main(List<String> args) async {
  final mode = args.single;
  final root = Platform.environment['DARTCLAW_HOME']!;
  final config = DartclawConfig(
    server: ServerConfig(port: 0, dataDir: root, claudeExecutable: Platform.resolvedExecutable),
    database: DatabaseConfig(url: Platform.environment['DARTCLAW_DATABASE_URL']),
    container: const ContainerConfig(enabled: false),
    credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'synthetic-fixture')}),
    providers: ProvidersConfig(
      entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)},
    ),
    gateway: const GatewayConfig(authMode: 'none'),
  );
  final factory = HarnessFactory()..register('claude', (_) => FakeAgentHarness());
  final now = DateTime.utc(2024);
  var elapsed = Duration.zero;
  var attempts = 0;
  final runner = DartclawRunner()
    ..addCommand(
      ServeCommand(
        config: config,
        openInstallation: InstallationOpener(
          writerFactory: (recover) => PostgresInterlock(
            clock: () {
              if (mode == 'retry' && ++attempts >= 4) elapsed = const Duration(minutes: 10);
              return now.add(elapsed);
            },
            checkInterval: const Duration(milliseconds: 250),
            reconcile: (candidate) async {
              await recover(candidate);
              if (mode != 'paused' || attempts++ == 0) return;
              stdout.writeln('reconciling');
              await stdin.first;
              elapsed = const Duration(minutes: 10);
            },
          ),
        ),
        harnessFactory: factory,
        connectChannels: false,
        serveFn: (handler, host, port) async {
          final server = await shelf.serve(handler, InternetAddress.loopbackIPv4, 0);
          stdout.writeln('ready ${server.port}');
          return server;
        },
      ),
    );
  await runner.run(['--config', '$root/dartclaw.yaml', 'serve']);
}
