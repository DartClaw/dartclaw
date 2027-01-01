import 'package:dartclaw_cli/src/commands/config_loader.dart';
import 'package:dartclaw_cli/src/commands/init/setup_checks.dart';
import 'package:dartclaw_core/dartclaw_core.dart' show PostgresProvisioning;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:test/test.dart';

import '../../helpers/fake_installation_opener.dart';

/// The manual path: a database URL is already exported, so `init` must not
/// provision. Tests on the provisioning path pass their own environment.
const manualInitDatabaseEnvironment = {'DARTCLAW_DATABASE_URL': 'postgresql://dartclaw@127.0.0.1/dartclaw'};

/// What the production loader answers for a missing file: the default configuration, never null.
DartclawConfig missingInitConfig([String? path]) =>
    loadCliConfig(configPath: path, env: const {'HOME': '/home/init-test'}, fileReader: (_) => null);

Future<PostgresProvisioning> failIfInitProvisionsDatabase({
  String? adminUrl,
  String? storedRuntimeDsn,
  bool resetPassword = false,
  required Map<String, String> environment,
}) async => fail('init provisioned PostgreSQL on the manual path');

SetupChecks passingInitChecks() => SetupChecks(
  openInstallation: FakeInstallationOpener(),
  probeBinary: (_) async => (outcome: BinaryProbeOutcome.responded, version: null),
  configParseable: (_) async => true,
  writeProbeFile: (_) {},
  portFree: (_, _) async => true,
  providerVerified: (_, _, _, {required hostExecution}) async => null,
);
