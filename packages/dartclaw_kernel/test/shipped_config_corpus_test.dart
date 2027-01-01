import 'dart:io';
import 'dart:isolate';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

/// Every configuration this repository ships must survive the load sweep.
///
/// The cheapest detector the accept-set has: a path a working config uses and
/// the registry does not describe is a registry gap, and it is fixed by
/// registering the field — never by tolerating the path.
void main() {
  late String root;

  setUpAll(() async {
    final libUri = await Isolate.resolvePackageUri(Uri.parse('package:dartclaw_kernel/dartclaw_kernel.dart'));
    root = p.normalize(p.join(p.dirname(libUri!.toFilePath()), '..', '..', '..'));
  });

  group('shipped config corpus', () {
    setUp(DartclawConfig.clearExtensionParsers);
    tearDown(DartclawConfig.clearExtensionParsers);

    test('every shipped configuration sweeps clean and loads', () {
      ensureGitHubWebhookConfigRegistered();
      final configs = _shippedConfigs(root);
      expect(configs, hasLength(greaterThanOrEqualTo(9)), reason: 'shipped configs: ${configs.map((f) => f.path)}');

      for (final file in configs) {
        // Assert the sweep verdict, not the absence of a warning: a refusal
        // throws rather than warning, so a warnings assertion could not fail.
        final sweep = DartclawConfig.sweepConfigPathsForTesting(
          (loadYaml(file.readAsStringSync()) as Map).cast<Object?, Object?>(),
          extensionKeys: DartclawConfig.registeredExtensionKeysForTesting(),
        );
        expect(sweep.unaccepted, isEmpty, reason: file.path);

        expect(
          () => DartclawConfig.load(
            configPath: file.path,
            fileReader: (path) => path == file.path ? file.readAsStringSync() : null,
            env: const {'HOME': '/home/user'},
          ),
          returnsNormally,
          reason: file.path,
        );
      }
    });

    test('every config block in the guides sweeps clean, and the configuration guide ones load', () {
      ensureGitHubWebhookConfigRegistered();
      final roots = {
        for (final path in [...ConfigMeta.fields.keys, ...ConfigMeta.toleratedLegacyKeys.keys]) path.split('.').first,
      };
      final fence = RegExp(r'^([ \t]*)```yaml\n(.*?)^\1```', dotAll: true, multiLine: true);
      final guides = Directory(p.join(root, 'docs', 'guide')).listSync(recursive: true).whereType<File>();
      var checked = 0;
      var loaded = 0;
      for (final guide in guides.where((file) => file.path.endsWith('.md'))) {
        for (final match in fence.allMatches(guide.readAsStringSync())) {
          final block = match.group(2)!;
          final Object? document;
          try {
            document = loadYaml(block);
          } on YamlException {
            continue; // A fragment of a workflow definition.
          }
          if (document is! Map || !document.keys.every(roots.contains)) continue;
          checked++;
          expect(
            DartclawConfig.sweepConfigPathsForTesting(
              document.cast<Object?, Object?>(),
              extensionKeys: DartclawConfig.registeredExtensionKeysForTesting(),
            ).unaccepted,
            isEmpty,
            reason: '${guide.path}\n$block',
          );
          if (p.basename(guide.path) != 'configuration.md') continue;
          loaded++;
          expect(
            () =>
                DartclawConfig.load(configPath: '/c.yaml', fileReader: (_) => block, env: const {'HOME': '/home/user'}),
            returnsNormally,
            reason: block,
          );
        }
      }
      expect(checked, greaterThan(50));
      expect(loaded, greaterThanOrEqualTo(3));
    });

    test('the gate fails on a shipped file carrying an undescribed key', () {
      // Proves the sweep, not the discovery: a file placed in either shipped
      // location goes through exactly the load above.
      final sample = _shippedConfigs(root).first;
      final poisoned = '${sample.readAsStringSync()}\nnot_a_real_section:\n  x: 1\n';
      expect(
        () => DartclawConfig.load(
          configPath: sample.path,
          fileReader: (path) => path == sample.path ? poisoned : null,
          env: const {'HOME': '/home/user'},
        ),
        throwsA(isA<FormatException>().having((e) => e.message, 'message', contains("'not_a_real_section'"))),
      );
    });
  });
}

/// The shipped corpus, discovered rather than listed, so a new shipped config
/// joins this gate without an edit here.
List<File> _shippedConfigs(String root) {
  return [
    ...Directory(p.join(root, 'examples')).listSync().whereType<File>().where((f) => f.path.endsWith('.yaml')),
    ...Directory(p.join(root, 'dev', 'testing', 'profiles'))
        .listSync()
        .whereType<Directory>()
        .map((dir) => File(p.join(dir.path, 'data', 'dartclaw.yaml')))
        .where((file) => file.existsSync()),
    // The checked-in instance config the workflow runner loads.
    File(p.join(root, '.dartclaw', 'dartclaw.yaml')),
  ].where((file) => file.existsSync()).toList()..sort((a, b) => a.path.compareTo(b.path));
}
