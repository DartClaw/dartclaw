import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:dartclaw_client/dartclaw_client.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show InstallationOpener, OperatorRecovery, WriteLine, dartclawVersion, formatUptime;

import 'cli_global_options.dart';
import 'connected_command_support.dart';
import 'config_loader.dart';

/// Reports server health and the state of the local installation.
class StatusCommand extends ConnectedCommand {
  new({
    super.config,
    super.apiClient,
    super.writeLine,
    super.exitFn,
    super.stderrLine,
    this.openInstallation = const InstallationOpener(),
  }) {
    argParser
      ..addFlag('offline', negatable: false, help: 'Inspect the local installation without contacting the server.')
      ..addFlag('restore', negatable: false, help: 'Check offline recovery inventory and required volumes.')
      ..addOption('operation', help: 'Inspect one owner:id.');
  }
  final InstallationOpener openInstallation;

  WriteLine get _writeLine => writeLine;

  @override
  String get name => 'status';

  @override
  String get description => 'Show DartClaw status';

  @override
  Future<void> run() async {
    final config = injectedConfig ?? loadCliConfig(configPath: globalResults?['config'] as String?);

    final offline = argResults?['offline'] == true;
    final id = argResults?['operation'] as String?;
    final restore = argResults?['restore'] == true;
    if (id != null && (!id.contains(':') || id.endsWith(':') || id.startsWith(':'))) {
      usageException('Choose an owner:id from the outstanding list.');
    }
    if (restore && (!offline || id != null)) {
      usageException('Choose status --offline --restore to check the whole recovery point.');
    }
    late final apiClient =
        injectedApiClient ??
        apiClientFromConfig(
          config: config,
          serverOverride: serverOverride(globalResults),
          tokenOverride: globalOptionString(globalResults, 'token'),
        );
    if (id == null) {
      _writeLine('DartClaw Status');
    }
    late final origin = apiClient.baseUri.origin;
    if (!offline) {
      try {
        final health = await readServerHealth(apiClient);
        final uptime = health['uptime_s'] as int;
        final version = health['version'];
        final workerState = health['worker_state'];
        if (workerState is! String) {
          throw DartclawApiException('Invalid health response from /health.', code: 'INVALID_RESPONSE');
        }
        final mismatch = version == dartclawVersion ? '' : '; CLI is v$dartclawVersion';
        if (health['storage'] case final Map<String, dynamic> storage) {
          if (id == null) {
            _writeLine('  Server:    running at $origin (v$version, up ${formatUptime(uptime)}$mismatch)');
            _writeLine('  Harness:   $workerState');
          }
          if (storage['ready'] != true) {
            _writeLine('Storage: unready (ownership_unverified). Details: unavailable');
            if (id != null) exitFn(1);
            return;
          }
          if (id == null) _writeLine('Storage: ready');
          try {
            _report(await apiClient.postObject('/api/operator/status', body: {'operation': ?id}), id);
          } on Object {
            _writeLine('Details: unavailable');
            exitFn(1);
          }
          return;
        }
        _writeLine('  Server:    running at $origin (v$version, up ${formatUptime(uptime)}$mismatch)');
        _writeLine('  Harness:   $workerState');
      } on DartclawApiException catch (error) {
        _writeLine(
          error.statusCode == null && error.code == 'CONNECTION_REFUSED'
              ? '  Server:    not running at $origin'
              : '  Server:    unreachable at $origin: ${error.message}',
        );
      } on TimeoutException {
        _writeLine('  Server:    unreachable at $origin: health request timed out');
      } on HttpException catch (error) {
        _writeLine('  Server:    unreachable at $origin: ${error.message}');
      } on FormatException catch (error) {
        _writeLine('  Server:    unreachable at $origin: ${error.message}');
      }
    }

    if (!offline && id != null) {
      _writeLine('Details: unavailable');
      exitFn(1);
    }
    try {
      final report = await openInstallation.inspect(config, (tx) async {
        final recovery = OperatorRecovery(tx, config);
        if (restore) return recovery.inventory();
        return id == null ? recovery.status() : recovery.inspect(id);
      });
      _report(report, id);
      if (restore && report.values.any((v) => v == 'workspace_unverified' || v == 'attachment_unverified')) exitFn(1);
    } on StorageException catch (error) {
      _writeLine(error.message);
      exitFn(1);
    }
  }

  void _report(Map<String, dynamic> result, String? id) {
    if (id != null) {
      _writeLine(jsonEncode(result));
      return;
    }
    for (final entry in result.entries) {
      _writeLine(entry.key == 'Sessions' ? '  Sessions:  ${entry.value}' : '${entry.key}: ${entry.value}');
    }
  }
}
