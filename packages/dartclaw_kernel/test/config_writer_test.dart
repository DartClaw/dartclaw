import 'dart:async';
import 'dart:io';

import 'package:collection/collection.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

void main() {
  late Directory tempDir;
  late String configPath;
  late ConfigWriter writer;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('config_writer_test_');
    configPath = '${tempDir.path}/dartclaw.yaml';
    writer = ConfigWriter(configPath: configPath);
  });

  tearDown(() async {
    await writer.dispose();
    tempDir.deleteSync(recursive: true);
  });

  group('round-trip preservation', () {
    test('preserves comments and blank lines', () async {
      final original = '''
# DartClaw configuration
port: 3000

# Agent settings
agent:
  model: sonnet  # default model
  max_turns: 25

# Unknown section
custom:
  foo: bar
''';
      File(configPath).writeAsStringSync(original);

      await writer.updateFields({'port': 3001});

      final result = File(configPath).readAsStringSync();
      expect(result, contains('# DartClaw configuration'));
      expect(result, contains('# Agent settings'));
      expect(result, contains('# default model'));
      expect(result, contains('port: 3001'));
      expect(result, contains('agent:'));
      expect(result, contains('model: sonnet'));
      expect(result, contains('max_turns: 25'));
      expect(result, contains('custom:'));
      expect(result, contains('foo: bar'));
    });

    test('preserves unknown keys', () async {
      final original = '''
port: 3000
unknown_key: some_value
another_unknown:
  nested: true
''';
      File(configPath).writeAsStringSync(original);

      await writer.updateFields({'port': 3001});

      final result = File(configPath).readAsStringSync();
      expect(result, contains('unknown_key: some_value'));
      expect(result, contains('another_unknown:'));
      expect(result, contains('nested: true'));
    });
  });

  group('nested path creation', () {
    test('creates nested path from empty file', () async {
      File(configPath).writeAsStringSync('');

      await writer.updateFields({'agent.model': 'sonnet'});

      final result = File(configPath).readAsStringSync();
      expect(result, contains('agent'));
      expect(result, contains('model: sonnet'));
    });

    test('creates deeply nested path alongside existing keys', () async {
      File(configPath).writeAsStringSync('port: 3000\n');

      await writer.updateFields({'scheduling.heartbeat.interval_minutes': 15});

      final result = File(configPath).readAsStringSync();
      expect(result, contains('port: 3000'));
      expect(result, contains('scheduling'));
      expect(result, contains('heartbeat'));
      expect(result, contains('interval_minutes: 15'));
    });

    test('adds sibling key without disturbing existing keys', () async {
      File(configPath).writeAsStringSync('agent:\n  model: sonnet\n');

      await writer.updateFields({'agent.max_turns': 10});

      final result = File(configPath).readAsStringSync();
      expect(result, contains('model: sonnet'));
      expect(result, contains('max_turns: 10'));
    });
  });

  group('named entries', () {
    Map<Object?, Object?> document() => loadYaml(File(configPath).readAsStringSync()) as Map;

    test('a map write replaces the entry it names, deletes the null one and keeps the rest', () async {
      File(configPath).writeAsStringSync('''
providers:
  # the primary harness
  claude:
    executable: claude
    pool_size: 3
  codex:
    executable: codex
    pool_size: 2
  goose:
    executable: goose
''');

      await writer.updateFields({
        'providers': {
          'codex': {'executable': '/opt/codex'},
          'goose': null,
          'never-there': null,
        },
      });

      expect(document()['providers'], {
        'claude': {'executable': 'claude', 'pool_size': 3},
        'codex': {'executable': '/opt/codex'},
      });
      expect(File(configPath).readAsStringSync(), contains('# the primary harness'));
    });

    test('a map write reaches a stored entry whose key the loader reads as the same name', () async {
      File(configPath).writeAsStringSync('''
providers:
  Claude:
    executable: claude
  Codex:
    executable: codex
harness:
  acp:
    agents:
      Goose:
        binary: goose
      Vibe:
        binary: vibe
mcp_servers:
  1:
    url: https://old.example.com
''');

      await writer.updateFields({
        'providers': {
          'claude': {'executable': 'claude', 'sandbox': 'read-only'},
          'codex': null,
        },
        'harness.acp.agents': {
          'goose': {'binary': '/opt/goose'},
          'vibe': null,
        },
        'mcp_servers': {
          '1': {'url': 'https://new.example.com'},
        },
      });

      expect(document()['providers'], {
        'Claude': {'executable': 'claude', 'sandbox': 'read-only'},
      });
      expect(document()['harness'], {
        'acp': {
          'agents': {
            'Goose': {'binary': '/opt/goose'},
          },
        },
      });
      expect(document()['mcp_servers'], {
        1: {'url': 'https://new.example.com'},
      });
    });

    test('deleting the last entry leaves a config that still loads', () async {
      File(configPath).writeAsStringSync('providers:\n  claude:\n    executable: claude\n');
      await writer.updateFields({
        'providers': {'claude': null},
      });
      expect(document()['providers'], isEmpty);
    });

    for (final (name, stored) in [
      ('absent', 'port: 3000\n'),
      ('empty', 'port: 3000\nmcp_servers:\n'),
      ('from an empty file', ''),
    ]) {
      test('a map write creates a section that is $name', () async {
        File(configPath).writeAsStringSync(stored);
        await writer.updateFields({
          'mcp_servers': {
            'acme': {'url': 'https://mcp.example.com', 'network_class': 'public'},
            'gone': null,
          },
        });
        expect(document()['mcp_servers'], {
          'acme': {'url': 'https://mcp.example.com', 'network_class': 'public'},
        });
      });
    }

    test('a list of entries still replaces', () async {
      File(configPath).writeAsStringSync('alerts:\n  targets:\n    - {channel: signal, recipient: a}\n');
      await writer.updateFields({
        'alerts.targets': [
          {'channel': 'signal', 'recipient': 'b'},
        ],
      });
      expect((document()['alerts'] as Map)['targets'], [
        {'channel': 'signal', 'recipient': 'b'},
      ]);
    });
  });

  group('value removal', () {
    test('removes existing key', () async {
      File(configPath).writeAsStringSync('agent:\n  model: sonnet\n  max_turns: 25\n');

      await writer.updateFields({'agent.model': null});

      final result = File(configPath).readAsStringSync();
      expect(result, isNot(contains('model:')));
      expect(result, contains('max_turns: 25'));
    });

    test('removing non-existent key is a no-op', () async {
      final original = 'port: 3000\n';
      File(configPath).writeAsStringSync(original);

      await writer.updateFields({'nonexistent.key': null});

      final result = File(configPath).readAsStringSync();
      expect(result, contains('port: 3000'));
    });
  });

  group('backup behavior', () {
    test('creates backup with original content', () async {
      final original = 'port: 3000\n';
      File(configPath).writeAsStringSync(original);

      await writer.updateFields({'port': 3001});

      final backup = File(writer.backupPath);
      expect(backup.existsSync(), isTrue);
      expect(backup.readAsStringSync(), equals(original));
    });

    test('second write overwrites backup with previous content', () async {
      File(configPath).writeAsStringSync('port: 3000\n');

      await writer.updateFields({'port': 3001});
      await writer.updateFields({'port': 3002});

      final backup = File(writer.backupPath);
      final backupContent = backup.readAsStringSync();
      expect(backupContent, contains('port: 3001'));
    });

    test('lastBackupTime returns DateTime after write', () async {
      File(configPath).writeAsStringSync('port: 3000\n');

      expect(writer.lastBackupTime, isNull);

      await writer.updateFields({'port': 3001});

      expect(writer.lastBackupTime, isNotNull);
      expect(writer.lastBackupTime, isA<DateTime>());
    });
  });

  group('backup failure aborts write', () {
    test('write aborted when backup target is read-only', () async {
      final original = 'port: 3000\n';
      File(configPath).writeAsStringSync(original);

      // Create a directory at the backup path to make File.copy fail
      Directory(writer.backupPath).createSync();

      await expectLater(writer.updateFields({'port': 3001}), throwsA(isA<StateError>()));

      // Original file should be unchanged
      expect(File(configPath).readAsStringSync(), equals(original));
    });
  });

  group('atomic write safety', () {
    test('no temp file remains after successful write', () async {
      File(configPath).writeAsStringSync('port: 3000\n');

      await writer.updateFields({'port': 3001});

      expect(File('$configPath.tmp').existsSync(), isFalse);
    });

    test('file content matches expected output', () async {
      File(configPath).writeAsStringSync('port: 3000\n');

      await writer.updateFields({'port': 3001});

      final result = File(configPath).readAsStringSync();
      expect(result, contains('port: 3001'));
    });
  });

  group('symlinked config', () {
    test('writes through the link to its target and keeps the link', () async {
      final realPath = '${tempDir.path}/versioned/dartclaw.yaml';
      File(realPath)
        ..createSync(recursive: true)
        ..writeAsStringSync('port: 3000\n');
      final linkPath = '${tempDir.path}/link.yaml';
      Link(linkPath).createSync(realPath);
      final linked = ConfigWriter(configPath: linkPath);
      addTearDown(linked.dispose);

      await linked.updateFields({'port': 3001});

      expect(FileSystemEntity.isLinkSync(linkPath), isTrue, reason: 'the link must survive the write');
      expect(File(realPath).readAsStringSync(), contains('port: 3001'));
      expect(File(linked.backupPath).readAsStringSync(), contains('port: 3000'));
      expect(File('$realPath.tmp').existsSync(), isFalse);
    }, skip: Platform.isWindows ? 'symlink creation needs a privilege on Windows' : false);
  });

  group('concurrent writes', () {
    test('concurrent writes are serialized and both applied', () async {
      File(configPath).writeAsStringSync('port: 3000\nhost: localhost\n');

      final future1 = writer.updateFields({'port': 3001});
      final future2 = writer.updateFields({'host': '0.0.0.0'});

      await Future.wait([future1, future2]);

      final result = File(configPath).readAsStringSync();
      expect(result, contains('port: 3001'));
      expect(result, contains('host: 0.0.0.0'));
    });
  });

  group('error handling', () {
    test('throws FileSystemException when config file does not exist', () async {
      await expectLater(writer.updateFields({'port': 3001}), throwsA(isA<FileSystemException>()));
    });

    test('throws on invalid YAML', () async {
      File(configPath).writeAsStringSync('invalid: yaml: content: [');

      await expectLater(writer.updateFields({'port': 3001}), throwsA(anything));
    });
  });

  group('type round-trips', () {
    test('preserves int, string, bool values', () async {
      File(configPath).writeAsStringSync('port: 3000\n');

      await writer.updateFields({'port': 3001, 'host': 'localhost', 'debug': true});

      final result = File(configPath).readAsStringSync();
      expect(result, contains('port: 3001'));
      expect(result, contains('host: localhost'));
      expect(result, contains('debug: true'));
    });

    test('preserves list values', () async {
      File(configPath).writeAsStringSync('port: 3000\n');

      await writer.updateFields({
        'allowed_hosts': ['localhost', '0.0.0.0'],
      });

      final result = File(configPath).readAsStringSync();
      expect(result, contains('allowed_hosts'));
      expect(result, contains('localhost'));
      expect(result, contains('0.0.0.0'));
    });
  });

  group('empty updates', () {
    test('empty updates map is a no-op', () async {
      final original = 'port: 3000\n';
      File(configPath).writeAsStringSync(original);

      await writer.updateFields({});

      // File unchanged, no backup created
      expect(File(configPath).readAsStringSync(), equals(original));
      expect(File(writer.backupPath).existsSync(), isFalse);
    });
  });

  test('rejects every invalid memory integer representation without changing config bytes', () async {
    File(configPath).writeAsStringSync('memory:\n  max_bytes: 32768\n');
    final before = File(configPath).readAsBytesSync();

    // The refusal now comes from the field's declared `min: 1` rather than a
    // path-name special case, so the wording is the standard bounded-integer
    // and type wording every other field uses.
    const refusals = <(Object, String)>[
      (0, 'must be >= 1, got 0'),
      (-1, 'must be >= 1, got -1'),
      (1.5, 'must be an integer, got double'),
      ('1', 'must be an integer, got String'),
      (double.infinity, 'must be an integer, got double'),
    ];
    for (final (value, expected) in refusals) {
      expect(
        () => writer.updateFields({'memory.max_bytes': value}),
        throwsA(
          isA<ArgumentError>().having(
            (error) => '$error',
            'message',
            allOf(contains(expected), isNot(contains('positive integer'))),
          ),
        ),
        reason: '$value',
      );
    }

    expect(File(configPath).readAsBytesSync(), before);
  });

  test('a whole-number double is persisted as an integer so the value survives a reload', () async {
    File(configPath).writeAsStringSync('port: 3000\nmemory:\n  max_bytes: 32768\n');

    await writer.updateFields({'port': 4000.0, 'memory.max_bytes': 65536.0});

    final written = File(configPath).readAsStringSync();
    expect(written, contains('port: 4000'));
    expect(written, contains('max_bytes: 65536'));
    expect(written, isNot(contains('.0')));

    // The loader's integer readers accept only int and String, and the memory
    // reader throws rather than falling back — so a persisted double would
    // silently reset the port and refuse the config outright.
    final config = DartclawConfig.load(configPath: configPath, fileReader: (path) => File(path).readAsStringSync());
    expect(config.server.port, 4000);
    expect(config.memory.maxBytes, 65536);
    expect(config.warnings, isNot(anyElement(contains('port'))));
  });

  group('dispose', () {
    test('dispose completes without error', () async {
      await writer.dispose();
      // Recreate writer for tearDown
      writer = ConfigWriter(configPath: configPath);
    });

    test('writes after dispose are rejected', () async {
      File(configPath).writeAsStringSync('port: 3000\n');
      await writer.dispose();

      expect(() => writer.updateFields({'port': 3001}), throwsA(isA<StateError>()));

      // Recreate writer for tearDown
      writer = ConfigWriter(configPath: configPath);
    });
  });

  group('complex YAML structures', () {
    test('handles multi-line strings', () async {
      final original = '''
description: |
  This is a multi-line
  description value
port: 3000
''';
      File(configPath).writeAsStringSync(original);

      await writer.updateFields({'port': 3001});

      final result = File(configPath).readAsStringSync();
      expect(result, contains('multi-line'));
      expect(result, contains('description value'));
      expect(result, contains('port: 3001'));
    });

    test('handles flow-style maps and lists', () async {
      final original = 'tags: [a, b, c]\nport: 3000\n';
      File(configPath).writeAsStringSync(original);

      await writer.updateFields({'port': 3001});

      final result = File(configPath).readAsStringSync();
      expect(result, contains('tags:'));
      expect(result, contains('port: 3001'));
    });

    test('a scheduling job list read back and written unchanged survives flow-style nested values', () async {
      File(configPath).writeAsStringSync('''
scheduling:
  jobs:
    - id: shell-job
      type: shell
      command: ["echo", "hi"]
      env: {GREETING: hello}
    - id: task-job
      type: task
      task: {title: T, description: D}
''');

      final jobs = await writer.readSchedulingJobs();
      jobs.add({
        'id': 'added',
        'type': 'shell',
        'command': <String>['ls'],
      });

      await writer.updateFields({'scheduling.jobs': jobs});

      final reloaded = loadYaml(File(configPath).readAsStringSync()) as YamlMap;
      final reloadedJobs = (reloaded['scheduling'] as YamlMap)['jobs'] as YamlList;
      expect(reloadedJobs, hasLength(3));

      const equality = DeepCollectionEquality();
      expect(
        equality.equals(reloadedJobs[0]['command'], ['echo', 'hi']),
        isTrue,
        reason: 'flow command survives the round trip',
      );
      expect(equality.equals(reloadedJobs[0]['env'], {'GREETING': 'hello'}), isTrue);
      expect(
        equality.equals(reloadedJobs[1]['task'], {'title': 'T', 'description': 'D'}),
        isTrue,
        reason: 'flow task map survives the round trip',
      );
      expect(equality.equals(reloadedJobs[2]['command'], ['ls']), isTrue);
      expect(reloadedJobs.map((job) => job['id']), ['shell-job', 'task-job', 'added']);
    });
  });
}
