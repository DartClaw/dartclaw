import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:test/test.dart';

void main() {
  late Directory tempDir;
  late File file;
  late RunThreadBindingStore store;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('run_thread_binding_test_');
    file = File('${tempDir.path}/thread-bindings.json');
    store = RunThreadBindingStore(file);
  });

  tearDown(() => tempDir.deleteSync(recursive: true));

  RunThreadBinding run(String id, String thread, {String channelType = 'slack'}) =>
      RunThreadBinding(channelType: channelType, threadId: thread, runId: id);

  Future<RunThreadBindingStore> reopen() async {
    final reopened = RunThreadBindingStore(file);
    await reopened.load();
    return reopened;
  }

  test('a binding is found by its thread and its run, in memory and after a reload', () async {
    await store.create(run('run-1', 'C1:1.5'));

    for (final view in [store, await reopen()]) {
      expect(view.lookupByThread('slack', 'C1:1.5')?.runId, 'run-1');
      expect(view.lookupByRun('run-1').single.threadId, 'C1:1.5');
      expect(view.lookupByThread('googlechat', 'C1:1.5'), isNull);
      expect(view.lookupByRun('run-2'), isEmpty);
    }
  });

  test('a later run takes over a thread', () async {
    await store.create(run('run-1', 'C1:1'));
    await store.create(run('run-2', 'C1:1'));

    expect(store.lookupByThread('slack', 'C1:1')?.runId, 'run-2');
    expect(store.lookupByRun('run-1'), isEmpty);
  });

  test('failed writes publish nothing and a later write can still commit', () async {
    file = File('${tempDir.path}/missing/bindings.json');
    final failed = RunThreadBindingStore(file);
    await expectLater(failed.create(run('lost', 'C1:1')), throwsA(isA<FileSystemException>()));
    expect(failed.lookupByRun('lost'), isEmpty);

    file.parent.createSync();
    await failed.create(run('saved', 'C1:1'));
    expect((await reopen()).lookupByRun('saved'), hasLength(1));
  });

  test('a create, concurrent delete and unrelated create publish in order through restart', () async {
    final create = store.create(run('run-1', 'C1:1'));
    expect(store.lookupByRun('run-1'), isEmpty);
    final removed = store.deleteByRun('run-1');
    final other = store.create(run('other', 'C1:2'));
    await Future.wait([create, removed, other]);

    for (final view in [store, await reopen()]) {
      expect(view.lookupByRun('run-1'), isEmpty);
      expect(view.lookupByRun('other'), hasLength(1));
    }
  });

  test('deleteByRun removes every thread of that run and no other', () async {
    await store.create(run('run-1', 'C1:1'));
    await store.create(run('run-1', 'spaces/X/threads/Y', channelType: 'googlechat'));
    await store.create(run('run-2', 'C1:2'));

    await store.deleteByRun('run-1');
    await store.deleteByRun('missing');

    final reopened = await reopen();
    expect(reopened.lookupByRun('run-1'), isEmpty);
    expect(reopened.lookupByRun('run-2'), hasLength(1));
  });

  test('retainRuns drops the threads of every other run and counts them', () async {
    await store.create(run('active', 'C1:1'));
    await store.create(run('ended', 'C1:2'));
    await store.create(run('unknown', 'C1:3'));

    expect(await store.retainRuns({'active'}), 2);

    final reopened = await reopen();
    expect(reopened.lookupByRun('active'), hasLength(1));
    expect(reopened.lookupByThread('slack', 'C1:2'), isNull);
    expect(reopened.lookupByThread('slack', 'C1:3'), isNull);
    expect(await store.retainRuns({'active'}), 0);
  });

  test(
    'rows of an earlier version load: runs stay, task bindings are ignored until the next write drops them',
    () async {
      const at = '2026-03-21T00:00:00.000Z';
      final rows = [
        {
          'channelType': 'googlechat',
          'threadId': 'spaces/X/threads/Y',
          'kind': 'task',
          'taskId': 'task-1',
          'createdAt': at,
          'lastActivity': at,
        },
        {
          'channelType': 'whatsapp',
          'threadId': 'group-a@g.us',
          'taskId': 'task-legacy',
          'sessionKey': 'sk:2',
          'createdAt': at,
          'lastActivity': at,
        },
        {
          'channelType': 'slack',
          'threadId': 'C1:1700000000.000000',
          'kind': 'run',
          'runId': 'run-slack',
          'createdAt': at,
          'lastActivity': at,
        },
      ];
      file.writeAsStringSync(jsonEncode(rows));

      await store.load();

      expect(store.lookupByThread('slack', 'C1:1700000000.000000')?.runId, 'run-slack');
      expect(store.lookupByThread('googlechat', 'spaces/X/threads/Y'), isNull);
      expect(store.lookupByThread('whatsapp', 'group-a@g.us'), isNull);
      expect(jsonDecode(file.readAsStringSync()), rows, reason: 'load() rewrites nothing');

      await store.create(run('run-new', 'C1:2'));
      expect(jsonDecode(file.readAsStringSync()), [
        {'channelType': 'slack', 'threadId': 'C1:1700000000.000000', 'runId': 'run-slack'},
        {'channelType': 'slack', 'threadId': 'C1:2', 'runId': 'run-new'},
      ]);
    },
  );

  test('a missing file, corrupt JSON and a non-array start empty, and a malformed row is skipped', () async {
    await store.load();
    expect(store.lookupByThread('slack', 'C1:1'), isNull);
    for (final content in ['NOT VALID JSON }{', '{"foo":"bar"}']) {
      file.writeAsStringSync(content);
      await store.load();
      expect(store.lookupByThread('slack', 'C1:1'), isNull, reason: content);
    }
    file.writeAsStringSync(
      '[{"runId":"no-thread","channelType":"slack"},{"channelType":"slack","threadId":"C1:1","runId":"run-1"}]',
    );
    await store.load();
    expect(store.lookupByRun('no-thread'), isEmpty);
    expect(store.lookupByRun('run-1'), hasLength(1));
  });
}
