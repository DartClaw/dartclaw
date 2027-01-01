import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide GoogleJwtVerifier, TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/memory/memory_prune_service.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show seedCanonicalMemory;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../helpers/search_index_test_support.dart';

void main() {
  late Directory tempDir;
  late String workspaceDir;
  late KvService kvService;
  late FullTextIndex memoryIndex;

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('memory_prune_test');
    workspaceDir = p.join(tempDir.path, 'workspace');
    Directory(workspaceDir).createSync(recursive: true);

    kvService = KvService(filePath: p.join(tempDir.path, 'kv.json'));
    memoryIndex = await prepareMemoryIndex();
  });

  tearDown(() async {
    await kvService.dispose();
    tempDir.deleteSync(recursive: true);
  });

  group('MemoryPruneService', () {
    test('returns null and records nothing when no pruner is configured', () async {
      expect(await MemoryPruneService(kvService: kvService).prune(), isNull);
      expect(await kvService.get('prune_history'), isNull);
    });

    test('persists result to KV prune_history', () async {
      await seedCanonicalMemory(
        workspaceDir,
        topics: {
          'general': ['Old entry'],
        },
        updated: DateTime.utc(2025),
      );

      final pruner = MemoryPruner(
        corpusService: MemoryCorpusService(workspaceDir: workspaceDir),
        memoryIndex: memoryIndex,
        archiveAfterDays: 90,
      );

      await MemoryPruneService(pruner: pruner, kvService: kvService).prune();

      final raw = await kvService.get('prune_history');
      expect(raw, isNotNull);
      final history = jsonDecode(raw!) as List;
      expect(history, hasLength(1));
      expect(history.first, containsPair('timestamp', isA<String>()));
      expect(history.first, containsPair('entriesArchived', 1));
    });

    test('history trimmed to 10 entries', () async {
      // Pre-populate with 10 existing entries
      final existing = List.generate(
        10,
        (i) => {
          'timestamp': '2026-01-${(i + 1).toString().padLeft(2, '0')}T00:00:00.000Z',
          'entriesArchived': 0,
          'duplicatesRemoved': 0,
          'entriesRemaining': 5,
          'finalSizeBytes': 100,
        },
      );
      await kvService.set('prune_history', jsonEncode(existing));

      await seedCanonicalMemory(
        workspaceDir,
        topics: {
          'general': ['Old entry'],
        },
        updated: DateTime.utc(2025),
      );

      final pruner = MemoryPruner(
        corpusService: MemoryCorpusService(workspaceDir: workspaceDir),
        memoryIndex: memoryIndex,
        archiveAfterDays: 90,
      );

      final before = DateTime.now().toUtc();
      await MemoryPruneService(pruner: pruner, kvService: kvService).prune();
      final after = DateTime.now().toUtc();

      final raw = await kvService.get('prune_history');
      final history = jsonDecode(raw!) as List;
      expect(history, hasLength(10)); // Still 10, not 11
      expect(history.take(9).toList(), equals(existing.skip(1).toList()));
      final timestamp = DateTime.parse(history.last['timestamp'] as String);
      expect(timestamp.isUtc, isTrue);
      expect(timestamp.isBefore(before), isFalse);
      expect(timestamp.isAfter(after), isFalse);
    });

    test('returns zeros for an empty corpus', () async {
      final pruner = MemoryPruner(
        corpusService: MemoryCorpusService(workspaceDir: workspaceDir),
        memoryIndex: memoryIndex,
        archiveAfterDays: 90,
      );

      final result = await MemoryPruneService(pruner: pruner, kvService: kvService).prune();
      expect(result!.entriesArchived, 0);
      expect(result.duplicatesRemoved, 0);
      expect(result.entriesRemaining, 0);
    });
  });
}
