import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_core/dartclaw_core.dart' show PostgresInterlock;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show InstallationOpener, OperatorRecovery;

import 'config_loader.dart';

/// Local administration only. Dispositions do not dispatch work.
final class ResolveCommand extends Command<void> {
  new() {
    argParser.addOption(
      'input',
      mandatory: true,
      help: 'Protected JSON file containing expected operation and evidence.',
    );
  }

  @override
  String get name => 'resolve';
  @override
  String get description => 'Record verified evidence for a held operation offline';

  @override
  Future<void> run() async {
    final config = loadCliConfig(configPath: globalResults?['config'] as String?);
    final input = File(argResults!.option('input')!);
    try {
      if (await FileSystemEntity.type(input.path, followLinks: false) != FileSystemEntityType.file ||
          (!Platform.isWindows && (await input.stat()).mode & 0x3f != 0)) {
        throw StateError('Private input file required');
      }
      final evidence = jsonDecode(await input.readAsString()) as Map<String, dynamic>;
      // Applying startup recovery here could settle an unrelated restored item before it has been inspected.
      final writer = await InstallationOpener(writerFactory: (_) => PostgresInterlock())(config);
      try {
        final state = await OperatorRecovery(writer, config).resolve(evidence);
        stdout.writeln('Disposition: $state');
      } finally {
        await writer.close();
      }
    } on StorageUnknownOutcomeException {
      stderr.writeln('Outcome unknown. Inspect the operation offline before retrying.');
      exit(1);
    } on StorageException {
      rethrow;
    } on Object {
      stderr.writeln('Disposition refused. Check protected evidence, expected state and installation.');
      exit(1);
    }
  }
}
