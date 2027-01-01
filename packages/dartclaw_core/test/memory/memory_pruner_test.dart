import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_core/src/memory/memory_corpus_service.dart' show MemoryCorpusPostCommitException;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:test/test.dart';

void main() {
  late Directory tempDir;
  late FullTextIndex memoryIndex;
  late MemoryPruner pruner;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('memory_pruner_test');
    memoryIndex = InMemoryFullTextIndex();
    pruner = MemoryPruner(
      corpusService: MemoryCorpusService(workspaceDir: tempDir.path),
      memoryIndex: memoryIndex,
    );
  });

  tearDown(() {
    tempDir.deleteSync(recursive: true);
  });

  Future<List<MemorySearchResult>> search(String query) async =>
      (await memoryIndex.search(query, userId: 'owner')).map(MemoryIndexProjection.toSearchResult).toList();

  File archive() => File('${tempDir.path}/MEMORY.archive.md');

  Map<String, String> workspaceFiles() => {
    for (final file in tempDir.listSync(recursive: true, followLinks: false).whereType<File>())
      file.path: file.readAsStringSync(),
  };

  group('prune() integration', () {
    test('archives aged entries, keeps recent ones and leaves both searchable', () async {
      final old = DateTime.now().toUtc().subtract(const Duration(days: 120));
      await seedCanonicalMemory(
        tempDir.path,
        topics: {
          'general': ['Aged fact'],
        },
        archive: {
          'general': ['Earlier fact'],
        },
        updated: old,
      );

      final first = await pruner.prune();
      final second = await pruner.prune();

      expect(first.entriesArchived, 1);
      expect(first.entriesRemaining, 0);
      expect(second.entriesArchived, 0);
      final document = const MemoryMarkdownCodec().parse(archive().readAsStringSync()) as MemoryArchiveDocument;
      expect(document.entries.map((entry) => entry.content), unorderedEquals(['Earlier fact', 'Aged fact']));
      expect(await search('Aged'), hasLength(1));
    });

    test('keeps entries younger than the archive threshold', () async {
      await seedCanonicalMemory(
        tempDir.path,
        topics: {
          'general': ['Recent fact'],
        },
        updated: DateTime.now().toUtc().subtract(const Duration(days: 80)),
      );

      final result = await pruner.prune();

      expect(result.entriesArchived, 0);
      expect(result.entriesRemaining, 1);
      expect(archive().existsSync(), isFalse);
    });

    test('waits for the memory write lock', () async {
      await seedCanonicalMemory(
        tempDir.path,
        topics: {
          'general': ['Aged fact'],
        },
        updated: DateTime.utc(2025),
      );
      final entered = Completer<void>();
      final release = Completer<void>();
      final maintenance = RepoLock().acquire('${tempDir.resolveSymbolicLinksSync()}/MEMORY.md', () async {
        entered.complete();
        await release.future;
      });
      await entered.future;
      var pruneCompleted = false;

      final pendingPrune = Zone.root.run(
        () => pruner.prune().then((result) {
          pruneCompleted = true;
          return result;
        }),
      );
      await pumpEventQueue(times: 20);

      expect(pruneCompleted, isFalse);
      expect(archive().existsSync(), isFalse);

      release.complete();
      await maintenance;
      expect((await pendingPrune).entriesArchived, 1);
      expect(archive().readAsStringSync(), contains('Aged fact'));
    });

    for (final name in ['MEMORY.md', 'MEMORY.archive.md']) {
      test('rejects a symlinked $name without changing its target', () async {
        await seedCanonicalMemory(
          tempDir.path,
          topics: {
            'general': ['Aged fact'],
          },
          archive: {
            'general': ['Earlier fact'],
          },
          updated: DateTime.utc(2025),
        );
        final member = File('${tempDir.path}/$name');
        final external = member.renameSync('${tempDir.path}/external.txt');
        Link(member.path).createSync(external.path);
        final before = workspaceFiles();

        await expectLater(pruner.prune(), throwsA(isA<Exception>()));

        expect(workspaceFiles(), before);
      }, skip: Platform.isWindows);
    }

    test('rejects a non-regular archive without changing other documents', () async {
      await seedCanonicalMemory(
        tempDir.path,
        topics: {
          'general': ['Aged fact'],
        },
        updated: DateTime.utc(2025),
      );
      Directory(archive().path).createSync();
      final before = workspaceFiles();

      await expectLater(pruner.prune(), throwsA(isA<Exception>()));

      expect(workspaceFiles(), before);
    });

    test('no-op when MEMORY.md does not exist', () async {
      final result = await pruner.prune();
      expect(result.entriesArchived, 0);
      expect(result.duplicatesRemoved, 0);
      expect(result.entriesRemaining, 0);
    });

    test('prune remains committed when the derived index update fails', () async {
      final old = DateTime.now().toUtc().subtract(const Duration(days: 120));
      CanonicalMemoryEntry detail(String id, String content) => CanonicalMemoryEntry(
        id: id,
        revision: 1,
        topic: 'general',
        summary: content,
        content: content,
        created: old,
        updated: old,
        provenance: MemorySourceRef(sourceLocator: 'test'),
      );
      final entries = [
        detail('6fda91a3-f1b4-46c2-acd6-5bb4d13c13b9', 'Durable canonical prune'),
        detail('2277cbfe-f704-46eb-ac2f-08ca4a7ad620', 'Durable   canonical\nprune'),
        detail('c402a342-18be-4810-9887-cf4654c845fd', 'durable canonical prune'),
      ];
      final corpus = CanonicalMemoryCorpus(
        index: MemoryIndexDocument(
          metadata: MemoryCollectionMetadata(collectionId: '07f35d89-16c1-4864-8385-7b0ed720479a', revision: 8),
          entries: [
            for (final entry in entries)
              MemoryIndexEntry(
                id: entry.id,
                revision: entry.revision,
                topic: entry.topic,
                summary: entry.summary,
                updated: entry.updated,
              ),
          ],
        ),
        topics: [MemoryTopicDocument(topic: 'general', entries: entries)],
        archive: MemoryArchiveDocument(),
      );
      for (final member in corpus.byteInventory().entries) {
        final file = File('${tempDir.path}/${member.key}');
        file.parent.createSync(recursive: true);
        file.writeAsBytesSync(member.value);
      }
      memoryIndex = _FailingMemoryIndex();
      final authority = MemoryCorpusService(workspaceDir: tempDir.path);
      pruner = MemoryPruner(memoryIndex: memoryIndex, corpusService: authority);

      await expectLater(pruner.prune(), throwsA(isA<MemoryCorpusPostCommitException>()));

      final snapshot = await authority.snapshot(
        paths: const ['MEMORY.md', 'MEMORY.archive.md', 'memory/topics/general.md'],
        maxDocuments: 3,
        maxBytes: 1024 * 1024,
      );
      expect(snapshot.collectionRevision, 9);
      expect(snapshot.documents, isNot(contains('memory/topics/general.md')));
      final archive = const MemoryMarkdownCodec().parse(utf8.decode(snapshot.documents['MEMORY.archive.md']!));
      expect(archive, isA<MemoryArchiveDocument>().having((document) => document.entries.length, 'all records', 3));
      await authority.close();
    });

    // S04 – a prune with nothing to do must not advance the collection revision; the
    // seed is already in the pruner's output form (created-ordered entries, no empty
    // archive or audit member) so the only possible difference is the revision line.
    test('canonical prune with nothing to archive or dedupe leaves the revision unchanged', () async {
      final now = DateTime.now().toUtc();
      CanonicalMemoryEntry detail(String id, String content, Duration age) => CanonicalMemoryEntry(
        id: id,
        revision: 1,
        topic: 'general',
        summary: content,
        content: content,
        created: now.subtract(age),
        updated: now.subtract(age),
        provenance: MemorySourceRef(sourceLocator: 'test'),
      );
      final entries = [
        detail('6fda91a3-f1b4-46c2-acd6-5bb4d13c13b9', 'Fresh fact one', const Duration(hours: 3)),
        detail('2277cbfe-f704-46eb-ac2f-08ca4a7ad620', 'Fresh fact two', const Duration(hours: 2)),
        detail('c402a342-18be-4810-9887-cf4654c845fd', 'Fresh fact three', const Duration(hours: 1)),
      ];
      final corpus = CanonicalMemoryCorpus(
        index: MemoryIndexDocument(
          metadata: MemoryCollectionMetadata(collectionId: '07f35d89-16c1-4864-8385-7b0ed720479a', revision: 8),
          entries: [
            for (final entry in entries)
              MemoryIndexEntry(
                id: entry.id,
                revision: entry.revision,
                topic: entry.topic,
                summary: entry.summary,
                updated: entry.updated,
              ),
          ],
        ),
        topics: [MemoryTopicDocument(topic: 'general', entries: entries)],
      );
      for (final member in corpus.byteInventory().entries) {
        final file = File('${tempDir.path}/${member.key}');
        file.parent.createSync(recursive: true);
        file.writeAsBytesSync(member.value);
      }
      final authority = MemoryCorpusService(workspaceDir: tempDir.path);
      addTearDown(authority.close);
      pruner = MemoryPruner(memoryIndex: memoryIndex, corpusService: authority);
      final before = await authority.manifest();
      final rowsBefore = (await search('Fresh')).map((row) => row.locator).toList()..sort();

      final result = await pruner.prune();

      expect(result.entriesArchived, 0);
      expect(result.duplicatesRemoved, 0);
      expect(result.entriesRemaining, 3);
      final after = await authority.manifest();
      expect(after.collectionRevision, 8);
      expect(after.fingerprint, before.fingerprint);
      expect(File('${tempDir.path}/MEMORY.archive.md').existsSync(), isFalse);
      expect(File('${tempDir.path}/MEMORY.audit.md').existsSync(), isFalse);
      expect((await search('Fresh')).map((row) => row.locator).toList()..sort(), rowsBefore);
    });

    // The pruner rebuilds the whole corpus; errors and learnings are
    // outside its selection and must survive byte-identical.
    test('canonical prune leaves the error and learning documents byte-identical', () async {
      final old = DateTime.now().toUtc().subtract(const Duration(days: 120));
      final detail = CanonicalMemoryEntry(
        id: '6fda91a3-f1b4-46c2-acd6-5bb4d13c13b9',
        revision: 1,
        topic: 'general',
        summary: 'Prunable fact',
        content: 'Prunable fact',
        created: old,
        updated: old,
        provenance: MemorySourceRef(sourceLocator: 'test'),
      );
      final corpus = CanonicalMemoryCorpus(
        index: MemoryIndexDocument(
          metadata: MemoryCollectionMetadata(collectionId: '07f35d89-16c1-4864-8385-7b0ed720479a', revision: 8),
          entries: [
            MemoryIndexEntry(
              id: detail.id,
              revision: detail.revision,
              topic: detail.topic,
              summary: detail.summary,
              updated: detail.updated,
            ),
          ],
        ),
        topics: [
          MemoryTopicDocument(topic: 'general', entries: [detail]),
        ],
        archive: MemoryArchiveDocument(),
        learnings: MemoryLearningDocument(
          entries: [
            CanonicalMemoryLearning(
              id: '09c311ca-e544-4488-906d-f521e764560f',
              revision: 1,
              summary: 'Parser lesson',
              content: 'Preserve canonical fields.',
              created: old,
              updated: old,
              provenance: MemorySourceRef(sourceLocator: 'runtime-learning'),
            ),
          ],
        ),
        errors: MemoryErrorDocument(
          entries: [
            CanonicalMemoryError(
              id: '2b28cf51-3a1f-4d55-9a3e-6c6c53f7a1b2',
              revision: 1,
              summary: 'GUARD_BLOCK',
              content: 'Blocked prompt injection attempt.',
              created: old,
              updated: old,
              provenance: MemorySourceRef(sourceLocator: 'runtime-error', sessionRef: 'sess-1'),
            ),
          ],
        ),
      );
      for (final member in corpus.byteInventory().entries) {
        final file = File('${tempDir.path}/${member.key}');
        file.parent.createSync(recursive: true);
        file.writeAsBytesSync(member.value);
      }
      final authority = MemoryCorpusService(workspaceDir: tempDir.path);
      addTearDown(authority.close);
      pruner = MemoryPruner(memoryIndex: memoryIndex, corpusService: authority);
      final errorsBefore = File('${tempDir.path}/errors.md').readAsBytesSync();
      final learningsBefore = File('${tempDir.path}/learnings.md').readAsBytesSync();

      final result = await pruner.prune();

      expect(result.entriesArchived, 1);
      expect(File('${tempDir.path}/errors.md').readAsBytesSync(), errorsBefore);
      expect(File('${tempDir.path}/learnings.md').readAsBytesSync(), learningsBefore);
      final status = await authority.statusSnapshot();
      expect(status.errorEntryCount, 1);
      expect(status.learningEntryCount, 1);
    });

    test('canonical prune preserves equal content with distinct identity and provenance', () async {
      final recent = DateTime.now().toUtc().subtract(const Duration(days: 2));
      CanonicalMemoryEntry detail({required String id, required String topic, required String event}) =>
          CanonicalMemoryEntry(
            id: id,
            revision: 1,
            topic: topic,
            summary: 'Shared fact',
            content: 'The same remembered content.',
            created: recent,
            updated: recent,
            provenance: MemorySourceRef(
              originKind: MemoryOriginKind.turn,
              sourceLocator: 'session/example',
              sourceEvent: event,
              caller: 'assistant',
              sessionRef: 'example',
            ),
          );
      final entries = [
        detail(id: '6fda91a3-f1b4-46c2-acd6-5bb4d13c13b9', topic: 'preferences', event: 'message-1'),
        detail(id: '2277cbfe-f704-46eb-ac2f-08ca4a7ad620', topic: 'workflow', event: 'message-2'),
      ];
      final corpus = CanonicalMemoryCorpus(
        index: MemoryIndexDocument(
          metadata: MemoryCollectionMetadata(collectionId: '07f35d89-16c1-4864-8385-7b0ed720479a', revision: 1),
          entries: [
            for (final entry in entries)
              MemoryIndexEntry(
                id: entry.id,
                revision: entry.revision,
                topic: entry.topic,
                summary: entry.summary,
                updated: entry.updated,
              ),
          ],
        ),
        topics: [
          MemoryTopicDocument(topic: 'preferences', entries: [entries.first]),
          MemoryTopicDocument(topic: 'workflow', entries: [entries.last]),
        ],
      );
      for (final member in corpus.byteInventory().entries) {
        final file = File('${tempDir.path}/${member.key}');
        file.parent.createSync(recursive: true);
        file.writeAsBytesSync(member.value);
      }
      final authority = MemoryCorpusService(workspaceDir: tempDir.path);
      pruner = MemoryPruner(memoryIndex: memoryIndex, corpusService: authority);

      final result = await pruner.prune();
      final after = await authority.readCorpus();

      expect(result.duplicatesRemoved, 0);
      expect(
        after.topics.expand((topic) => topic.entries).map((entry) => entry.id),
        unorderedEquals(entries.map((entry) => entry.id)),
      );
      await authority.close();
    });

    test('canonical prune keeps earliest exact replay and audits each collapsed entry', () async {
      final now = DateTime.now().toUtc().subtract(const Duration(days: 2));
      final provenance = MemorySourceRef(
        originKind: MemoryOriginKind.turn,
        sourceLocator: 'session/example',
        sourceEvent: 'turn-42/message-3',
        caller: 'chat',
        sessionRef: 'example',
      );
      final entries = [
        for (var index = 0; index < 3; index++)
          CanonicalMemoryEntry(
            id: [
              '6fda91a3-f1b4-46c2-acd6-5bb4d13c13b9',
              '2277cbfe-f704-46eb-ac2f-08ca4a7ad620',
              'c402a342-18be-4810-9887-cf4654c845fd',
            ][index],
            revision: 1,
            topic: 'preferences',
            summary: 'Shared fact',
            content: index == 1 ? '  The  same\n fact. ' : 'The same fact.',
            created: now.add(Duration(minutes: index)),
            updated: now.add(Duration(minutes: index)),
            provenance: provenance,
          ),
      ];
      final corpus = CanonicalMemoryCorpus(
        index: MemoryIndexDocument(
          metadata: MemoryCollectionMetadata(collectionId: '07f35d89-16c1-4864-8385-7b0ed720479a', revision: 1),
          entries: [
            for (final entry in entries)
              MemoryIndexEntry(
                id: entry.id,
                revision: 1,
                topic: entry.topic,
                summary: entry.summary,
                updated: entry.updated,
              ),
          ],
        ),
        topics: [MemoryTopicDocument(topic: 'preferences', entries: entries)],
      );
      for (final member in corpus.byteInventory().entries) {
        final file = File('${tempDir.path}/${member.key}');
        file.parent.createSync(recursive: true);
        file.writeAsBytesSync(member.value);
      }
      final authority = MemoryCorpusService(workspaceDir: tempDir.path);
      pruner = MemoryPruner(memoryIndex: memoryIndex, corpusService: authority);

      final result = await pruner.prune();
      final after = await authority.readCorpus();

      expect(result.duplicatesRemoved, 2);
      expect(after.index.metadata.revision, 2);
      expect(after.topics.single.entries.single.id, entries.first.id);
      expect(
        after.audit!.records.map((record) => record.entryId),
        unorderedEquals(entries.skip(1).map((entry) => entry.id)),
      );
      expect(
        after.audit!.records,
        everyElement(
          isA<MemoryDeletionAudit>().having((record) => record.reason, 'reason', isNot(contains('same fact'))),
        ),
      );
      await authority.close();
    });
  });

  group('config defaults', () {
    test('DartclawConfig has pruning defaults', () {
      final config = DartclawConfig.load(configPath: '/nonexistent');
      expect(config.memory.pruningEnabled, isTrue);
      expect(config.memory.archiveAfterDays, 90);
      expect(config.memory.pruningSchedule, '0 3 * * *');
    });

    test('DartclawConfig parses pruning overrides from YAML', () {
      final yamlContent = '''
memory:
  pruning:
    enabled: false
    archive_after_days: 30
    schedule: "0 6 * * 1"
''';
      final configFile = File('${tempDir.path}/dartclaw.yaml');
      configFile.writeAsStringSync(yamlContent);

      final config = DartclawConfig.load(configPath: configFile.path);
      expect(config.memory.pruningEnabled, isFalse);
      expect(config.memory.archiveAfterDays, 30);
      expect(config.memory.pruningSchedule, '0 6 * * 1');
    });
  });
}

final class _FailingMemoryIndex implements FullTextIndex {
  @override
  Future<void> upsert(Iterable<SearchDocument> documents, {required String userId, Set<String> retire = const {}}) =>
      throw StateError('injected index failure');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
