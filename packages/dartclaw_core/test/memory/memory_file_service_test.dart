import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_core/src/memory/memory_corpus_service.dart' show MemoryCorpusRecoveryRequired;
import 'package:test/test.dart';

void main() {
  late Directory tempDir;
  late MemoryFileService service;

  String today() => DateTime.now().toUtc().toIso8601String().substring(0, 10);

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('memory_file_test');
    service = MemoryFileService(corpusService: MemoryCorpusService(workspaceDir: tempDir.path));
  });

  tearDown(() async {
    await service.corpusService.close();
    tempDir.deleteSync(recursive: true);
  });

  group('appendDailyLog', () {
    test('creates daily log file', () async {
      await service.appendDailyLog('## 14:30 — Test Session\n**User**: Hello');
      final dateStr = today();
      final logFile = File('${tempDir.path}/memory/$dateStr.md');
      expect(logFile.existsSync(), isTrue);
      expect(logFile.readAsStringSync(), contains('Test Session'));
    });

    test('appends to existing daily log', () async {
      await service.appendDailyLog('Entry 1');
      await service.appendDailyLog('Entry 2');
      final dateStr = today();
      final logFile = File('${tempDir.path}/memory/$dateStr.md');
      final content = logFile.readAsStringSync();
      expect(content, contains('Entry 1'));
      expect(content, contains('Entry 2'));
    });

    test('bounds one oversized record with an explicit marker', () async {
      await service.appendDailyLog('## 14:30 — Large\n${'é' * MemoryFileService.maxDailyLogEntryBytes}');

      final document = const MemoryMarkdownCodec().parse(
        File('${tempDir.path}/memory/${today()}.md').readAsStringSync(),
      ) as MemoryObservationDocument;
      final observation = document.observations.single;

      expect(utf8.encode(observation.content).length, lessThanOrEqualTo(MemoryFileService.maxDailyLogEntryBytes));
      expect(observation.content, contains('[Daily log record truncated at 512 KiB]'));
      expect(observation.isTruncated, isTrue);
    });

    test('rejects partition overflow without deleting prior records', () async {
      final dateStr = today();
      final entry = 'x' * MemoryFileService.maxDailyLogEntryBytes;
      final file = File('${tempDir.path}/memory/$dateStr.md');
      for (var index = 0; index < 15; index++) {
        await service.appendDailyLog(entry);
      }
      final before = file.readAsBytesSync();

      await expectLater(
        service.appendDailyLog(entry),
        throwsA(
          isA<MemoryResourceLimitException>()
              .having((error) => error.role, 'role', MemoryRole.observation)
              .having((error) => error.locator, 'locator', 'memory/$dateStr.md')
              .having((error) => error.currentBytes, 'currentBytes', before.length)
              .having(
                (error) => error.observedBytes,
                'observedBytes',
                greaterThan(MemoryFileService.maxDailyLogFileBytes),
              ),
        ),
      );

      expect(file.readAsBytesSync(), before);
    });

    test('rejects a pre-existing oversized partition without rewriting it', () async {
      final file = File('${tempDir.path}/memory/${today()}.md')..createSync(recursive: true);
      file.writeAsStringSync('x' * (MemoryFileService.maxDailyLogFileBytes + 1));
      final before = file.readAsBytesSync();

      await expectLater(service.appendDailyLog('newest record'), throwsA(isA<Exception>()));

      expect(file.readAsBytesSync(), before);
    });

    test('rejects a symlinked memory directory without changing its target', () async {
      final externalDir = Directory('${tempDir.path}/external-logs')..createSync();
      final marker = File('${externalDir.path}/marker')..writeAsStringSync('unchanged');
      Link('${tempDir.path}/memory').createSync(externalDir.path);

      await expectLater(service.appendDailyLog('must not escape'), throwsA(isA<MemoryCorpusRecoveryRequired>()));

      expect(marker.readAsStringSync(), 'unchanged');
      expect(externalDir.listSync(), hasLength(1));
    }, skip: Platform.isWindows);

    test('replaces a symlinked daily log without changing its target', () async {
      final memoryDir = Directory('${tempDir.path}/memory')..createSync();
      final dateStr = today();
      final external = File('${tempDir.path}/external-daily.md')..writeAsStringSync('external content');
      Link('${memoryDir.path}/$dateStr.md').createSync(external.path);

      await service.appendDailyLog('must not escape');

      expect(external.readAsStringSync(), 'external content');
    }, skip: Platform.isWindows);
  });

  group('stripMarkdown', () {
    test('strips headings', () {
      expect(MemoryFileService.stripMarkdown('## Title'), 'Title');
    });

    test('strips bold and italic', () {
      expect(MemoryFileService.stripMarkdown('**bold** and *italic*'), 'bold and italic');
    });

    test('strips links keeping text', () {
      expect(MemoryFileService.stripMarkdown('[click](http://x.com)'), 'click');
    });

    test('strips blockquotes', () {
      expect(MemoryFileService.stripMarkdown('> quoted text'), 'quoted text');
    });

    test('strips backticks', () {
      expect(MemoryFileService.stripMarkdown('`code` here'), 'code here');
    });
  });

  group('splitParagraphs', () {
    test('returns single chunk for short text', () {
      expect(MemoryFileService.splitParagraphs('Short text'), ['Short text']);
    });

    test('splits at paragraph boundaries', () {
      final text = '${'a' * 300}\n\n${'b' * 300}';
      final chunks = MemoryFileService.splitParagraphs(text);
      expect(chunks.length, 2);
      expect(chunks[0], 'a' * 300);
      expect(chunks[1], 'b' * 300);
    });

    test('splits at line boundaries when paragraph too long', () {
      final text = List.generate(20, (i) => 'line $i ' * 10).join('\n');
      final chunks = MemoryFileService.splitParagraphs(text, maxChars: 100);
      expect(chunks.length, greaterThan(1));
      for (final chunk in chunks) {
        expect(chunk.length, lessThanOrEqualTo(200)); // allow some overflow from line joining
      }
    });

    test('retains supplementary characters when the 500-unit boundary crosses a surrogate pair', () {
      final prefix = 'a' * 499;
      final source = '$prefix😀release';
      final chunks = MemoryFileService.splitParagraphs(source);

      expect(chunks, [prefix, '😀release']);
      expect(chunks.map((chunk) => utf8.decode(utf8.encode(chunk))).join(), source);
    });

    test('keeps a supplementary character whole with a one-unit chunk limit', () {
      expect(MemoryFileService.splitParagraphs('a😀b', maxChars: 1), ['a', '😀', 'b']);
    });

    test('handles text with no natural break points', () {
      final text = 'x' * 1200;
      final chunks = MemoryFileService.splitParagraphs(text);
      expect(chunks.length, greaterThan(1));
    });
  });

  test('bounded regular-file selection is stable and retains exact omission evidence', () async {
    final root = Directory('${tempDir.path}/tree')..createSync();
    final nested = Directory('${root.path}/nested')..createSync();
    for (final name in ['z.md', 'b.md', 'a.md']) {
      File('${name == 'b.md' ? nested.path : root.path}/$name').writeAsStringSync(name);
    }
    Link('${root.path}/linked.md').createSync('${root.path}/a.md');

    final scan = await MemoryFileService.listRegularFilesBounded(root, limit: 2);

    expect(scan.files.map((file) => file.path.substring(root.path.length + 1).replaceAll('\\', '/')), [
      'a.md',
      'nested/b.md',
    ]);
    expect(scan.complete, isTrue);
    expect(scan.firstOmitted?.path, '${root.path}/z.md');
    expect(scan.omittedCount, 1);
  });

  test('bounded regular-file selection is independent of creation order', () async {
    Future<List<String>> select(String directoryName, List<String> creationOrder) async {
      final root = Directory('${tempDir.path}/$directoryName')..createSync();
      for (final name in creationOrder) {
        File('${root.path}/$name').writeAsStringSync(name);
      }
      final scan = await MemoryFileService.listRegularFilesBounded(root, limit: 2);
      expect(scan.complete, isTrue);
      return scan.files.map((file) => file.path.substring(root.path.length + 1)).toList();
    }

    expect(await select('forward', ['a.md', 'm.md', 'z.md']), ['a.md', 'm.md']);
    expect(await select('reverse', ['z.md', 'm.md', 'a.md']), ['a.md', 'm.md']);
  });

  test('bounded regular-file selection reports the exact known omission count', () async {
    final root = Directory('${tempDir.path}/known-omissions')..createSync();
    for (var index = 0; index < MemoryResourceLimits.recursiveFiles + 1001; index++) {
      File('${root.path}/${index.toString().padLeft(4, '0')}.md').writeAsStringSync('x');
    }

    final scan = await MemoryFileService.listRegularFilesBounded(root);

    expect(scan.complete, isTrue);
    expect(scan.files, hasLength(MemoryResourceLimits.recursiveFiles));
    expect(scan.omittedCount, 1001);
  });

  test('bounded regular-file selection returns no arbitrary prefix when traversal exhausts', () async {
    final root = Directory('${tempDir.path}/wide')..createSync();
    for (var index = 0; index < MemoryResourceLimits.recursiveFiles * 2 + 2; index++) {
      File('${root.path}/${index.toString().padLeft(4, '0')}.md').writeAsStringSync('x');
    }

    final scan = await MemoryFileService.listRegularFilesBounded(root);

    expect(scan.complete, isFalse);
    expect(scan.files, isEmpty);
    expect(scan.firstOmitted, isNull);
    expect(scan.omittedCount, 0);
  });
}
