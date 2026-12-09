import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' show TaskStatus;
import 'package:dartclaw_runtime/src/templates/loader.dart';
import 'package:dartclaw_runtime/src/templates/sidebar.dart';
import 'package:dartclaw_runtime/src/templates/task_detail.dart';
import 'package:dartclaw_runtime/src/templates/task_status_display.dart';
import 'package:test/test.dart';

import '../test_utils.dart';

/// One presentation table drives task detail. What these tests protect is that a
/// status the server does not recognise is reported as unknown rather than
/// silently presented as a draft — which would offer a Start button for a task
/// nobody can start.
void main() {
  setUpAll(() async => initTemplates(await resolveTemplatesDir()));
  tearDownAll(() => resetTemplates());

  final SidebarData sidebar = (
    main: null,
    dmChannels: <SidebarSession>[],
    groupChannels: <SidebarSession>[],
    activeEntries: <SidebarSession>[],
    archivedEntries: <SidebarSession>[],
    waitingCount: 0,
    showChannels: true,
    tasksEnabled: false,
    activeSessionId: null,
  );
  const navItems = <NavItem>[(label: 'Runs', href: '/runs', active: true, navGroup: 'work', icon: 'tasks')];

  // The full contract, restated here so a change to the map has to be a
  // deliberate change to this table too.
  const expected = <String, (String label, String dot)>{
    'draft': ('Draft', 'idle'),
    'queued': ('Queued', 'attention'),
    'running': ('Running', 'live'),
    'interrupted': ('Interrupted', 'warning'),
    'review': ('Review', 'attention'),
    'accepted': ('Accepted', 'success'),
    'rejected': ('Rejected', 'error'),
    'cancelled': ('Cancelled', 'error'),
    'failed': ('Failed', 'error'),
  };

  test('every TaskStatus resolves to its exact label and dot', () {
    expect(TaskStatus.values.length, expected.length, reason: 'a lifecycle status was added without a presentation');
    for (final status in TaskStatus.values) {
      final row = expected[status.name];
      expect(row, isNotNull, reason: '${status.name} has no entry in the contract table');
      final actual = taskStatusPresentation(status.name);
      expect((actual.label, actual.dot), row, reason: 'presentation drift for ${status.name}');
    }
  });

  test('unknown, null and empty inputs all report Unknown rather than Draft', () {
    for (final input in <Object?>['no-such-status', null, '']) {
      final actual = taskStatusPresentation(input);
      expect((actual.label, actual.dot), ('Unknown', 'idle'), reason: 'input=$input');
      expect(taskStatusKey(input), 'unknown');
    }
  });

  test('every emitted dot suffix resolves to a rule in canon', () async {
    final canon = File(await resolveDesignSystemCss('components.css')).readAsStringSync();
    for (final p in taskStatusPresentations.values) {
      expect(canon, contains('.status-dot--${p.dot}'), reason: 'dot variant ${p.dot} is emitted but undefined');
    }
  });

  test('presentation is chosen in one place, with no wildcard bypass', () async {
    final source = File(await resolveServerPackagePath('lib', 'src', 'templates', 'task_status_display.dart'))
        .readAsStringSync();
    // Nine states plus the explicit unknown entry — no `_ =>` catch-all deciding
    // presentation behind the table's back.
    expect(RegExp(r"^\s+'[a-z]+':", multiLine: true).allMatches(source).length, expected.length + 1);
    expect(source, isNot(contains('_ =>')));
  });

  group('task detail renders the presentation', () {
    Map<String, dynamic> task(Map<String, dynamic> overrides) => {
      'id': 't1',
      'title': 'A task',
      'createdAt': '2026-03-10T10:00:00Z',
      ...overrides,
    };

    test('an accepted task reads Accepted on the detail page', () {
      final detail = taskDetailPageTemplate(
        sidebarData: sidebar,
        navItems: navItems,
        task: task({'status': 'accepted'}),
        artifacts: const [],
      );
      expect(detail, contains('Accepted'));
      expect(detail, contains('status-dot--success'));
    });

    for (final malformed in <(String name, Map<String, dynamic> overrides)>[
      ('null status', {'status': null}),
      ('absent status key', {}),
      ('empty status', {'status': ''}),
      ('unrecognised status', {'status': 'wat'}),
    ]) {
      test('${malformed.$1} shows Unknown on the detail page, never Draft', () {
        final detail = taskDetailPageTemplate(
          sidebarData: sidebar,
          navItems: navItems,
          task: task(malformed.$2),
          artifacts: const [],
        );
        // Draft and Unknown share a dot, so the badge variant is what actually
        // distinguishes "we do not recognise this" from "it is a draft".
        expect(detail, contains('status-badge-unknown'));
        expect(detail, isNot(contains('status-badge-draft')));
        // A draft would offer this control; an unknown status must not.
        expect(detail, isNot(contains('data-task-start')));
      });
    }
  });
}
