import 'package:dartclaw_runtime/src/templates/loader.dart';
import 'package:dartclaw_runtime/src/templates/tasks.dart';
import 'package:test/test.dart';

import '../test_utils.dart';

void main() {
  setUpAll(() async => initTemplates(await resolveTemplatesDir()));
  tearDownAll(() => resetTemplates());

  group('taskCreateDialogFragment', () {
    test('the New Task dialog holds the single-task form alone, with Cancel and Create Task', () {
      final html = taskCreateDialogFragment(
        goalOptions: const [
          {'value': 'goal-1', 'label': 'Ship 0.29'},
        ],
        projectOptions: const [],
      );

      expect(html, contains('<h2 class="t-heading">New Task</h2>'));
      expect(html, contains('id="new-task-panel"'));
      expect(RegExp('<form[^>]*>').allMatches(html), hasLength(1));
      expect(html, contains('data-dialog-close="">Cancel</button>'));
      expect(html, contains('form="new-task-panel">Create Task</button>'));
      expect(RegExp('class="dialog-actions"').allMatches(html), hasLength(1));
      expect(html, isNot(contains('role="tablist"')));
      expect(html, isNot(contains('role="tab"')));
      expect(html, isNot(contains('Workflow')));
    });
  });
}
