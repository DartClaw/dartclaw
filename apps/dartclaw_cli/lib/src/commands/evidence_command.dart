import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show InstallationOpener;

import 'config_loader.dart';

/// Local administration only. Changes require exclusive ownership.
final class EvidenceCommand extends Command<void> {
  new({this.config, this.writeLine, this.exitFn}) {
    argParser
      ..addOption('expect', help: 'Current content digest')
      ..addOption('replace', help: 'Corrected body')
      ..addFlag('purge', negatable: false, help: 'Erase an already withdrawn Slack body and its search copies')
      ..addFlag('withdraw', negatable: false, help: 'Withdraw this Slack record');
  }
  final DartclawConfig? config;
  final void Function(String)? writeLine;
  final void Function(int)? exitFn;
  @override
  String get name => 'evidence';
  @override
  String get description =>
      'Inspect a Slack locator digest, correct or withdraw the record, or erase withdrawn content offline';
  @override
  Future<void> run() async {
    final args = argResults!;
    final id = args.rest.length == 1 ? EvidenceLocator.tryParse(args.rest.single) : null;
    final expected = args.option('expect');
    final replacement = args.option('replace');
    final withdraw = args.flag('withdraw');
    final purge = args.flag('purge');
    if (id == null ||
        !EvidenceLocator.hostedSlack(id.source) ||
        [withdraw, purge, replacement != null].where((selected) => selected).length != (expected == null ? 0 : 1) ||
        replacement?.trim().isEmpty == true) {
      usageException('Supply one Slack locator and, to edit, --expect with --replace, --withdraw or --purge.');
    }
    final settings = config ?? loadCliConfig(configPath: globalResults?['config'] as String?);
    final write = writeLine ?? stdout.writeln;
    try {
      const open = InstallationOpener();
      if (expected == null) {
        final digest = await open.inspect(
          settings,
          (tx) => EvidenceStore(tx, ftsLanguage: settings.database.ftsLanguage).currentDigest(id),
        );
        write(digest ?? 'No live record');
        return;
      }
      final backend = await open(settings);
      try {
        final store = EvidenceStore(backend, ftsLanguage: settings.database.ftsLanguage);
        if (purge) {
          await store.purgeWithdrawn(id, expected);
          write('Purged');
        } else {
          await store.editSlack(id, expected, replacement: replacement);
          write(withdraw ? 'Withdrawn' : 'Corrected');
        }
      } finally {
        await backend.close();
      }
    } on StorageException catch (error) {
      write(error.toString());
      (exitFn ?? exit)(1);
    } on StateError catch (error) {
      write(error.message);
      (exitFn ?? exit)(1);
    }
  }
}
