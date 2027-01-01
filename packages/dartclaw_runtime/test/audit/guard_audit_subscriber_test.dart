import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/src/audit/guard_audit_subscriber.dart';
import 'package:logging/logging.dart';
import 'package:test/test.dart';

void main() {
  group('GuardAuditSubscriber', () {
    test('subscriber receives GuardBlockEvent and calls logVerdict', () async {
      final eventBus = EventBus();
      final logger = GuardAuditLogger();
      final subscriber = GuardAuditSubscriber(logger);
      subscriber.subscribe(eventBus);

      final records = <LogRecord>[];
      Logger('GuardAudit').onRecord.listen(records.add);

      eventBus.fire(
        GuardBlockEvent(
          guardName: 'TestGuard',
          guardCategory: 'test',
          verdict: 'block',
          verdictMessage: 'blocked!',
          hookPoint: 'beforeToolCall',
          rawProviderToolName: 'Bash',
          sessionId: 'sess-1',
          timestamp: DateTime.utc(2026, 1, 1),
        ),
      );

      await Future<void>.delayed(Duration.zero);

      expect(records, hasLength(1));
      expect(records.first.level, Level.WARNING);
      expect(records.first.message, contains('verdict=block'));
      expect(records.first.message, contains('TestGuard'));

      await subscriber.cancel();
      await eventBus.dispose();
    });

    group('failed authentication', () {
      late Directory tmpDir;
      late EventBus eventBus;
      late GuardAuditLogger logger;
      late List<LogRecord> records;
      final start = DateTime.utc(2026, 1, 2);

      setUp(() {
        tmpDir = Directory.systemTemp.createTempSync('guard_audit_failed_auth_');
        eventBus = EventBus();
        logger = GuardAuditLogger(dataDir: tmpDir.path);
        final subscriber = GuardAuditSubscriber(logger)..subscribe(eventBus);
        records = [];
        final logs = Logger('GuardAudit').onRecord.listen(records.add);
        addTearDown(() async {
          await logs.cancel();
          await subscriber.cancel();
          await eventBus.dispose();
          tmpDir.deleteSync(recursive: true);
        });
      });

      void fail({String source = 'login', String? remoteKey = '203.0.113.9', bool limited = false, DateTime? at}) =>
          eventBus.fire(
            FailedAuthEvent(
              source: source,
              path: '/path-from-the-caller',
              reason: 'invalid_login_token',
              remoteKey: remoteKey,
              limited: limited,
              timestamp: at ?? start,
            ),
          );

      Future<List<Map<String, dynamic>>> entries() async {
        await pumpEventQueue();
        await logger.flush();
        final file = File('${tmpDir.path}/audit-2026-01-02.ndjson');
        if (!file.existsSync()) return const [];
        return file.readAsLinesSync().map(jsonDecode).cast<Map<String, dynamic>>().toList();
      }

      test('leaves one audit entry and one warning without the request path', () async {
        fail();

        expect((await entries()).single, {
          'timestamp': start.toIso8601String(),
          'guard': 'FailedAuth',
          'hook': 'login',
          'verdict': 'block',
          'reason': 'invalid_login_token',
          'peerId': '203.0.113.9',
        });
        expect(records.single.level, Level.WARNING);
        expect(records.single.message, allOf(contains('FailedAuth'), contains('invalid_login_token')));
        expect(records.single.message, isNot(contains('path-from-the-caller')));
      });

      test('an address past its rate limit adds nothing', () async {
        fail(limited: true);

        expect(await entries(), isEmpty);
        expect(records, isEmpty);
      });

      test('one surface is bounded per minute across addresses, and never silences another', () async {
        for (var i = 0; i < 500; i++) {
          fail(source: 'webhook', remoteKey: 'address-$i');
        }
        fail();
        expect((await entries()).map((entry) => entry['hook']), [for (var i = 0; i < 20; i++) 'webhook', 'login']);
        expect(records, hasLength(21));

        fail(source: 'webhook', at: start.add(const Duration(seconds: 61)));
        expect(await entries(), hasLength(22));
      });

      test('a forwarded address the caller made long is cut', () async {
        fail(remoteKey: 'x' * 10000);

        expect((await entries()).single['peerId'], hasLength(64));
      });
    });

    test('subscriber persists raw, canonical, and logical-agent tool identity', () async {
      final tmpDir = Directory.systemTemp.createTempSync('guard_audit_subscriber_');
      addTearDown(() {
        if (tmpDir.existsSync()) {
          tmpDir.deleteSync(recursive: true);
        }
      });

      final eventBus = EventBus();
      final logger = GuardAuditLogger(dataDir: tmpDir.path);
      final subscriber = GuardAuditSubscriber(logger);
      subscriber.subscribe(eventBus);

      final timestamp = DateTime.utc(2026, 1, 2);
      eventBus.fire(
        GuardBlockEvent(
          guardName: 'ToolPolicyGuard',
          guardCategory: 'policy',
          verdict: 'block',
          verdictMessage: 'blocked!',
          hookPoint: 'beforeToolCall',
          rawProviderToolName: 'Bash',
          toolName: 'shell',
          agentId: 'search',
          sessionId: 'sess-2',
          timestamp: timestamp,
        ),
      );

      await Future<void>.delayed(Duration.zero);
      await logger.cleanOldFiles(0);

      final auditFile = File('${tmpDir.path}/audit-${timestamp.toIso8601String().substring(0, 10)}.ndjson');
      final entry = jsonDecode(auditFile.readAsLinesSync().single) as Map<String, dynamic>;
      expect(entry['rawProviderToolName'], 'Bash');
      expect(entry['tool'], 'shell');
      expect(entry['agentId'], 'search');
      expect(entry['sessionId'], 'sess-2');

      await subscriber.cancel();
      await eventBus.dispose();
    });

    test('subscriber records the evaluated shell command', () async {
      final tmpDir = Directory.systemTemp.createTempSync('guard_audit_subscriber_command_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));

      final eventBus = EventBus();
      final logger = GuardAuditLogger(dataDir: tmpDir.path);
      final subscriber = GuardAuditSubscriber(logger)..subscribe(eventBus);

      final timestamp = DateTime.utc(2026, 12, 10);
      eventBus.fire(
        GuardBlockEvent(
          guardName: 'command',
          guardCategory: 'command',
          verdict: 'block',
          verdictMessage: 'Command blocked: interpreter escape',
          hookPoint: 'beforeToolCall',
          toolName: 'shell',
          command: "perl -e 'print 1'",
          timestamp: timestamp,
        ),
      );

      await Future<void>.delayed(Duration.zero);
      await logger.flush();

      final auditFile = File('${tmpDir.path}/audit-2026-12-10.ndjson');
      final entry = jsonDecode(auditFile.readAsLinesSync().single) as Map<String, dynamic>;
      expect(entry['command'], "perl -e 'print 1'");

      await subscriber.cancel();
      await eventBus.dispose();
    });

    test('ToolPermissionDeniedEvent on EventBus triggers logPermissionDenied', () async {
      final eventBus = EventBus();
      final logger = GuardAuditLogger();
      final subscriber = GuardAuditSubscriber(logger);
      subscriber.subscribe(eventBus);

      final records = <LogRecord>[];
      Logger('GuardAudit').onRecord.listen(records.add);

      eventBus.fire(
        ToolPermissionDeniedEvent(
          toolName: 'Bash',
          reason: 'Command blocked',
          sessionId: 'sess-42',
          timestamp: DateTime.utc(2026, 4, 9),
        ),
      );

      await Future<void>.delayed(Duration.zero);

      expect(records, hasLength(1));
      expect(records.first.level, Level.WARNING);
      expect(records.first.message, contains('Bash'));

      await subscriber.cancel();
      await eventBus.dispose();
    });

    test('ToolPermissionDeniedEvent writes NDJSON entry with correct fields', () async {
      final tmpDir = Directory.systemTemp.createTempSync('perm_denied_subscriber_');
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      final eventBus = EventBus();
      final logger = GuardAuditLogger(dataDir: tmpDir.path);
      final subscriber = GuardAuditSubscriber(logger);
      subscriber.subscribe(eventBus);

      final timestamp = DateTime.utc(2026, 4, 9, 8, 0, 0);
      eventBus.fire(
        ToolPermissionDeniedEvent(
          toolName: 'Write',
          reason: 'File write blocked',
          sessionId: 'sess-10',
          timestamp: timestamp,
        ),
      );

      await Future<void>.delayed(Duration.zero);
      await logger.cleanOldFiles(0);

      final auditFile = File('${tmpDir.path}/audit-${timestamp.toIso8601String().substring(0, 10)}.ndjson');
      final entry = jsonDecode(auditFile.readAsLinesSync().single) as Map<String, dynamic>;

      expect(entry['guard'], 'PermissionDenied');
      expect(entry['verdict'], 'denied');
      expect(entry['rawProviderToolName'], 'Write');
      expect(entry['reason'], 'File write blocked');
      expect(entry['sessionId'], 'sess-10');

      await subscriber.cancel();
      await eventBus.dispose();
    });

    test('subscriber handles warn verdicts', () async {
      final eventBus = EventBus();
      final logger = GuardAuditLogger();
      final subscriber = GuardAuditSubscriber(logger);
      subscriber.subscribe(eventBus);

      final records = <LogRecord>[];
      Logger('GuardAudit').onRecord.listen(records.add);

      eventBus.fire(
        GuardBlockEvent(
          guardName: 'WarnGuard',
          guardCategory: 'security',
          verdict: 'warn',
          verdictMessage: 'careful',
          hookPoint: 'messageReceived',
          timestamp: DateTime.utc(2026, 1, 1),
        ),
      );

      await Future<void>.delayed(Duration.zero);

      expect(records, hasLength(1));
      expect(records.first.level, Level.WARNING);
      expect(records.first.message, contains('verdict=warn'));

      await subscriber.cancel();
      await eventBus.dispose();
    });
  });
}
