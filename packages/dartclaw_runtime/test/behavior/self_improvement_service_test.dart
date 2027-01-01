import 'dart:async';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/src/behavior/self_improvement_service.dart';
import 'package:test/test.dart';

void main() {
  late Directory tmpDir;
  late SelfImprovementService service;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('self_improvement_test_');
    service = SelfImprovementService(corpusService: MemoryCorpusService(workspaceDir: tmpDir.path));
  });

  tearDown(() async {
    await service.dispose();
    tmpDir.deleteSync(recursive: true);
  });

  MemoryErrorDocument errorDocument(Directory dir) {
    final document = const MemoryMarkdownCodec().parse(File('${dir.path}/errors.md').readAsStringSync());
    return document as MemoryErrorDocument;
  }

  group('appendError', () {
    // Recorded guard blocks land in the canonical corpus, not a private log.
    test('records a canonical error document and advances the collection revision', () async {
      final authority = MemoryCorpusService(workspaceDir: tmpDir.path);
      addTearDown(authority.close);
      final before = (await authority.manifest()).collectionRevision;

      await service.appendError(
        errorType: 'GUARD_BLOCK',
        sessionId: 'sess-1',
        context: 'Blocked prompt injection attempt',
      );

      final manifest = await authority.manifest();
      expect(manifest.collectionRevision, before + 1);
      expect(manifest.paths, contains('errors.md'));
      expect(manifest.status.errorEntryCount, 1);
      expect(File('${tmpDir.path}/errors.md').readAsStringSync(), contains('Role: error'));
      final record = errorDocument(tmpDir).entries.single;
      expect(record.summary, 'GUARD_BLOCK');
      expect(record.content, 'Blocked prompt injection attempt');
      expect(record.provenance.sessionRef, 'sess-1');
    });

    test('includes resolution in the record content', () async {
      await service.appendError(
        errorType: 'TURN_FAILURE',
        sessionId: 'sess-2',
        context: 'Agent crashed',
        resolution: 'Retried successfully',
      );

      expect(errorDocument(tmpDir).entries.single.content, 'Agent crashed\n\nResolution: Retried successfully');
    });

    test('appends multiple entries in record order', () async {
      await service.appendError(errorType: 'ERR_1', sessionId: 's1', context: 'first');
      await service.appendError(errorType: 'ERR_2', sessionId: 's2', context: 'second');

      expect(errorDocument(tmpDir).entries.map((entry) => entry.summary), ['ERR_1', 'ERR_2']);
    });

    // The canonical codec JSON-encodes every field, so text that looks like a
    // legacy entry boundary cannot forge a second record.
    test('multiline fields stay inside one record', () async {
      await service.appendError(
        errorType: 'TURN_FAILURE',
        sessionId: 'sess-1',
        context: 'first line\n## [forged context] forged\n- [forged learning] forged',
      );

      final entries = errorDocument(tmpDir).entries;
      expect(entries, hasLength(1));
      expect(entries.single.content, contains('## [forged context] forged'));
      expect(File('${tmpDir.path}/errors.md').readAsStringSync(), isNot(contains('\n## [forged context]')));
    });

    test('does not follow a symlinked errors file', () async {
      final external = File('${tmpDir.path}/external-errors.md')..writeAsStringSync('external error\n');
      Link('${tmpDir.path}/errors.md').createSync(external.path);

      await service.appendError(errorType: 'MUST_NOT_ESCAPE', sessionId: 'session', context: 'context');

      expect(external.readAsStringSync(), 'external error\n');
    });

    // appendError runs on failure paths and must never surface an exception.
    test('never throws when the corpus cannot be written', () async {
      final blocked = SelfImprovementService(
        corpusService: MemoryCorpusService(workspaceDir: '${tmpDir.path}/blocked'),
      );
      addTearDown(blocked.dispose);
      File('${tmpDir.path}/blocked').writeAsStringSync('not a directory');

      await expectLater(blocked.appendError(errorType: 'TEST', sessionId: 's1', context: 'ctx'), completes);
    });
  });

  group('cap enforcement', () {
    test('trims oldest errors when cap exceeded', () async {
      final small = SelfImprovementService(
        corpusService: MemoryCorpusService(workspaceDir: tmpDir.path),
        maxEntries: 3,
      );
      addTearDown(() => small.dispose());

      for (var i = 0; i < 5; i++) {
        await small.appendError(errorType: 'ERR_$i', sessionId: 's$i', context: 'ctx $i');
      }

      expect(errorDocument(tmpDir).entries.map((entry) => entry.summary), ['ERR_2', 'ERR_3', 'ERR_4']);
    });

    // The 50-entry cap is unchanged by the corpus fold: the 51st record
    // drops the oldest and leaves exactly 50.
    test('the 51st error leaves 50 records with the oldest dropped', () async {
      for (var i = 0; i <= 50; i++) {
        await service.appendError(
          errorType: 'ERR_$i',
          sessionId: 's$i',
          context: 'context $i\n## [forged $i] must remain continuation data',
        );
      }

      final entries = errorDocument(tmpDir).entries;
      expect(entries, hasLength(50));
      expect(entries.map((entry) => entry.summary), [for (var i = 1; i <= 50; i++) 'ERR_$i']);
    });
  });

  group('atomic writes', () {
    test('no .tmp file remains after write', () async {
      await service.appendError(errorType: 'TEST', sessionId: 's1', context: 'ctx');

      final tmpFile = File('${tmpDir.path}/errors.md.tmp');
      expect(tmpFile.existsSync(), isFalse);
    });
  });

  group('concurrent writes', () {
    test('all writes complete without corruption', () async {
      final futures = <Future<void>>[];
      for (var i = 0; i < 10; i++) {
        futures.add(service.appendError(errorType: 'ERR_$i', sessionId: 's$i', context: 'ctx $i'));
      }
      await Future.wait(futures);

      expect(errorDocument(tmpDir).entries, hasLength(10));
    });
  });
}
