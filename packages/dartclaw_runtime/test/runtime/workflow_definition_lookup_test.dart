import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DartclawConfig, ServerConfig;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show loadWorkflowDefinitions;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        WorkflowDefinitionParser,
        WorkflowDefinitionValidator,
        WorkflowRegistry,
        WorkflowSource,
        embeddedWorkflowAssets;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory tempDir;
  late String dataDir;

  final builtIns = {
    for (final entry in embeddedWorkflowAssets.entries)
      if (entry.key.startsWith('workflows/')) p.basenameWithoutExtension(entry.key): entry.value,
  };

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('workflow_definition_lookup_test_');
    dataDir = p.join(tempDir.path, 'data');
    Directory(dataDir).createSync();
  });
  tearDown(() => tempDir.deleteSync(recursive: true));

  Future<(WorkflowRegistry, String?)> load({String? builtInSourceDir}) async {
    final registry = WorkflowRegistry(parser: WorkflowDefinitionParser(), validator: WorkflowDefinitionValidator());
    final notice = await loadWorkflowDefinitions(
      registry,
      DartclawConfig(server: ServerConfig(dataDir: dataDir)),
      dataDir: dataDir,
      builtInSourceDir: builtInSourceDir,
    );
    return (registry, notice);
  }

  test('built-ins load from the binary and nothing is written to the data directory', () async {
    final (registry, notice) = await load();

    expect(notice, isNull);
    expect(registry.listBuiltIns().map((definition) => definition.name).toSet(), builtIns.keys.toSet());
    for (final MapEntry(key: name, value: yaml) in builtIns.entries) {
      expect(registry.originOf(name)?.source, WorkflowSource.builtIn);
      expect(registry.authoredYaml(name), yaml, reason: name);
    }
    expect(Directory(dataDir).listSync(), isEmpty);
  });

  test('a checkout definitions directory is read in place and an edit applies on the next read', () async {
    final definitions = Directory(p.join(tempDir.path, 'definitions'))..createSync();
    for (final MapEntry(key: name, value: yaml) in builtIns.entries) {
      File(p.join(definitions.path, '$name.yaml')).writeAsStringSync(yaml);
    }

    final (registry, _) = await load(builtInSourceDir: definitions.path);
    expect(registry.originOf('implement-plan')?.source, WorkflowSource.builtIn);
    final shipped = registry.getByName('implement-plan')!.description;

    final file = File(p.join(definitions.path, 'implement-plan.yaml'));
    file.writeAsStringSync(_withDescription(file.readAsStringSync(), 'Edited in the checkout'));

    expect(shipped, isNot('Edited in the checkout'));
    expect(registry.getByName('implement-plan')!.description, 'Edited in the checkout');
    expect(registry.authoredYaml('implement-plan'), file.readAsStringSync());
    expect(Directory(dataDir).listSync(), isEmpty);
  });

  test('a workflows built-in directory from an earlier version is not read and is reported once', () async {
    final retired = Directory(p.join(dataDir, 'workflows', 'built-in'))..createSync(recursive: true);
    final seeded = {
      File(p.join(retired.path, 'implement-plan.yaml')): _withDescription(builtIns['implement-plan']!, 'Hand edited'),
      File(p.join(retired.path, 'implement-plan.yaml.dartclaw-managed.json')): '{"fingerprint":"0"}',
    };
    seeded.forEach((file, content) => file.writeAsStringSync(content));

    final (registry, notice) = await load();

    expect(registry.originOf('implement-plan')?.source, WorkflowSource.builtIn);
    expect(registry.authoredYaml('implement-plan'), builtIns['implement-plan']);
    expect(
      notice,
      allOf(
        contains(retired.path),
        contains('no longer read'),
        contains('from the binary'),
        contains("project's workflows/"),
        contains(p.join(dataDir, 'workflows', 'custom')),
      ),
    );

    final (_, secondNotice) = await load();

    expect(secondNotice, isNull);
    seeded.forEach((file, content) => expect(file.readAsStringSync(), content, reason: file.path));
  });
}

String _withDescription(String yaml, String description) {
  final edited = yaml.replaceFirst(RegExp(r'^description:.*(\n .*)*', multiLine: true), 'description: $description');
  if (edited == yaml) throw StateError('No description to edit');
  return edited;
}
