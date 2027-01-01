import 'package:dartclaw_core/dartclaw_core.dart' show TaskEvent, TaskEventKind;
import 'package:test/test.dart';

void main() {
  group('TaskEvent', () {
    test('constructs with all fields', () {
      final ts = DateTime.utc(2026, 3, 24, 10, 0, 0);
      final event = TaskEvent(
        id: 'evt-1',
        taskId: 'task-A',
        timestamp: ts,
        kind: TaskEventKind.statusChanged,
        details: {'oldStatus': 'draft', 'newStatus': 'queued', 'trigger': 'system'},
      );
      expect(event.id, 'evt-1');
      expect(event.taskId, 'task-A');
      expect(event.timestamp, ts);
      expect(event.kind, TaskEventKind.statusChanged);
      expect(event.details['oldStatus'], 'draft');
    });

    test('details defaults to empty map', () {
      final event = TaskEvent(
        id: 'evt-2',
        taskId: 'task-B',
        timestamp: DateTime.utc(2026, 3, 24),
        kind: TaskEventKind.tokenUpdate,
      );
      expect(event.details, isEmpty);
    });

    test('toJson() output shape', () {
      final ts = DateTime.utc(2026, 3, 24, 10, 0, 0);
      final event = TaskEvent(
        id: 'evt-3',
        taskId: 'task-C',
        timestamp: ts,
        kind: TaskEventKind.toolCalled,
        details: {'name': 'bash', 'success': true, 'durationMs': 100},
      );
      final json = event.toJson();
      expect(json['id'], 'evt-3');
      expect(json['taskId'], 'task-C');
      expect(json['kind'], 'toolCalled');
      expect(json['timestamp'], ts.toIso8601String());
      expect((json['details'] as Map<String, dynamic>)['name'], 'bash');
    });

    test('fromJson() round-trip', () {
      final ts = DateTime.utc(2026, 3, 24, 11, 30, 0);
      final original = TaskEvent(
        id: 'evt-4',
        taskId: 'task-D',
        timestamp: ts,
        kind: TaskEventKind.pushBack,
        details: {'comment': 'Needs more work'},
      );
      final restored = TaskEvent.fromJson(original.toJson());
      expect(restored.id, original.id);
      expect(restored.taskId, original.taskId);
      expect(restored.timestamp, original.timestamp);
      expect(restored.kind.name, original.kind.name);
      expect(restored.details['comment'], 'Needs more work');
    });

    test('round-trip with all event kinds', () {
      final ts = DateTime.utc(2026, 3, 24);
      final kinds = [
        TaskEventKind.statusChanged,
        TaskEventKind.toolCalled,
        TaskEventKind.artifactCreated,
        TaskEventKind.structuredOutputFinalizerUsed,
        TaskEventKind.structuredOutputFallbackUsed,
        TaskEventKind.structuredOutputValidationFailed,
        TaskEventKind.pushBack,
        TaskEventKind.tokenUpdate,
        TaskEventKind.taskError,
        TaskEventKind.compaction,
      ];
      for (final kind in kinds) {
        final event = TaskEvent(id: 'id', taskId: 'task', timestamp: ts, kind: kind);
        final restored = TaskEvent.fromJson(event.toJson());
        expect(restored.kind.name, kind.name, reason: 'Kind ${kind.name} failed round-trip');
      }
    });

    test('fromJson() refuses an unknown kind', () {
      final json = {'id': 'evt', 'taskId': 'task', 'timestamp': '2026-03-24T10:00:00.000Z', 'kind': 'unknown'};
      expect(() => TaskEvent.fromJson(json), throwsArgumentError);
    });

    test('equality and hashCode', () {
      final ts = DateTime.utc(2026, 3, 24);
      final a = TaskEvent(id: 'evt-5', taskId: 'task-E', timestamp: ts, kind: TaskEventKind.taskError);
      final b = TaskEvent(id: 'evt-5', taskId: 'task-E', timestamp: ts, kind: TaskEventKind.taskError);
      final c = TaskEvent(id: 'evt-6', taskId: 'task-E', timestamp: ts, kind: TaskEventKind.taskError);
      expect(a, equals(b));
      expect(a.hashCode, b.hashCode);
      expect(a, isNot(equals(c)));
    });

    test('fromJson() with missing details key uses empty map', () {
      final json = {
        'id': 'evt-8',
        'taskId': 'task-G',
        'timestamp': '2026-03-24T10:00:00.000Z',
        'kind': 'taskError',
        // no 'details' key
      };
      final event = TaskEvent.fromJson(json);
      expect(event.details, isEmpty);
    });
  });
}
