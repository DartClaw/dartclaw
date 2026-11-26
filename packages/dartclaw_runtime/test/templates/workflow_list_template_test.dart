import 'package:dartclaw_runtime/src/templates/loader.dart';
import 'package:dartclaw_runtime/src/templates/sidebar.dart';
import 'package:dartclaw_runtime/src/templates/workflow_list.dart';
import 'package:test/test.dart';

import '../test_utils.dart';

final SidebarData _emptySidebar = (
  main: null,
  dmChannels: <SidebarSession>[],
  groupChannels: <SidebarSession>[],
  activeEntries: <SidebarSession>[],
  archivedEntries: <SidebarSession>[],
  waitingCount: 0,
  showChannels: false,
  tasksEnabled: false,
  activeSessionId: null,
);

Map<String, dynamic> _makeDefinition({
  String name = 'implement-story',
  String description = 'Full feature pipeline',
  int stepCount = 6,
  bool hasLoops = false,
  List<Map<String, dynamic>> variableHints = const [
    {'name': 'FEATURE', 'description': 'Feature to implement', 'required': true},
    {'name': 'PROJECT', 'description': 'Target project', 'required': false},
  ],
}) {
  return {
    'name': name,
    'description': description,
    'stepCount': stepCount,
    'hasLoops': hasLoops,
    'errorId': 'workflow-error-$name',
    'projectSelectId': 'workflow-project-$name',
    'variableHints': variableHints,
    'variableInputs': [
      for (final hint in variableHints)
        {
          'id': 'workflow-var-$name-${hint['name']}',
          'inputName': 'var_${hint['name']}',
          'label': hint['name'],
          'placeholder': hint['description'],
          'required': hint['required'],
          'defaultValue': '',
        },
    ],
  };
}

String _render({List<Map<String, dynamic>> definitions = const [], String appName = 'DartClaw'}) {
  return workflowListPageTemplate(
    sidebarData: _emptySidebar,
    navItems: const [],
    definitions: definitions,
    projectOptions: const [],
    appName: appName,
  );
}

void main() {
  setUpAll(() async => initTemplates(await resolveTemplatesDir()));
  tearDownAll(() => resetTemplates());

  group('workflowListPageTemplate', () {
    test('renders without error with empty data', () {
      final html = _render();
      expect(html, contains('workflow-list-page'));
      expect(html, contains('class="content-area print-in"'));
      expect(html, contains('class="content-inner content-inner--wide workflow-list-page"'));
      expect(html, isNot(contains('page-content')));
      expect(html, isNot(contains('page-inner')));
    });

    test('the page title carries the configured app name', () {
      expect(_render(appName: 'Acme'), contains('<title>Workflows - Acme</title>'));
    });

    test('S08 the page is the definition browser alone: every definition keeps its launch form, no run list', () {
      final html = _render(
        definitions: [
          _makeDefinition(name: 'implement-story'),
          _makeDefinition(name: 'code-review'),
        ],
      );

      expect(RegExp('class="workflow-definition-card card"').allMatches(html), hasLength(2));
      expect(RegExp('data-workflow-launch-form').allMatches(html), hasLength(2));
      expect(html, isNot(contains('run-card')));
      expect(RegExp(r'<section[^>]*id="([^"]*)"').allMatches(html).map((m) => m.group(1)), [
        'workflow-definitions',
      ], reason: 'the definitions section alone');
      expect(html, isNot(contains('class="tabs"')));
      expect(html, isNot(contains('workflow-definition-filter')));
    });

    test('workflow launch actions use the orchestration button tier', () {
      final html = _render(definitions: [_makeDefinition()]);

      expect(html, contains('<summary class="btn btn-secondary btn-sm btn-full">Run</summary>'));
      expect(html, contains('<button type="submit" class="btn btn-secondary btn-sm">Launch</button>'));
      expect(html, isNot(contains('onclick=')));
    });

    test('definition browser uses the shared empty state when no definitions exist', () {
      final html = _render(definitions: []);
      expect(html, contains('workflow-definitions-section'));
      expect(html, contains('No workflows available'));
    });

    test('definition browser shown when definitions present', () {
      final html = _render(definitions: [_makeDefinition()]);
      expect(html, contains('workflow-definitions-section'));
      expect(html, contains('class="workflow-definition-card card"'));
      expect(html, contains('data-icon="workflow"'));
      expect(html, contains('<h3 class="workflow-definition-name t-heading">implement-story</h3>'));
      expect(html, contains('implement-story'));
    });

    test('definition cards include launch forms', () {
      final html = _render(definitions: [_makeDefinition()]);
      expect(html, contains('data-workflow-launch-form'));
      expect(html, contains('Run'));
      expect(html, contains('var_FEATURE'));
      expect(html, isNot(contains('onclick=')));
    });

    test('launch forms expose required variables without blocking server validation', () {
      final html = _render(definitions: [_makeDefinition()]);
      final requiredVariableInput = RegExp(r'<input[^>]*name="var_FEATURE"[^>]*>').firstMatch(html)?.group(0);

      expect(requiredVariableInput, isNotNull);
      expect(requiredVariableInput, contains('aria-required="true"'));
      expect(requiredVariableInput, isNot(contains(' required')));
      expect(html, contains('id="workflow-error-implement-story"'));
    });

    test('renders definition description', () {
      final html = _render(definitions: [_makeDefinition(description: 'Full feature pipeline')]);
      expect(html, contains('Full feature pipeline'));
    });

    test('renders definition step count', () {
      final html = _render(definitions: [_makeDefinition(stepCount: 6)]);
      expect(html, contains('6 steps'));
    });

    test('loop badge shown for definitions with loops', () {
      final html = _render(definitions: [_makeDefinition(hasLoops: true)]);
      expect(html, contains('workflow-loop-badge'));
    });

    test('loop badge not shown for definitions without loops', () {
      final html = _render(definitions: [_makeDefinition(hasLoops: false)]);
      expect(html, isNot(contains('workflow-loop-badge')));
    });

    test('variable chips rendered for definition variables', () {
      final html = _render(
        definitions: [
          _makeDefinition(
            variableHints: [
              {'name': 'FEATURE', 'description': 'Feature to implement', 'required': true},
              {'name': 'PROJECT', 'description': 'Target project', 'required': false},
            ],
          ),
        ],
      );
      expect(html, contains('workflow-var-chip'));
      expect(html, contains('class="chip workflow-var-chip"'));
      expect(html, contains('FEATURE'));
      expect(html, contains('PROJECT'));
    });

    test('variable chip title shows description hint', () {
      final html = _render(
        definitions: [
          _makeDefinition(
            variableHints: [
              {'name': 'FEATURE', 'description': 'Feature description to implement', 'required': true},
            ],
          ),
        ],
      );
      expect(html, contains('Feature description to implement'));
    });
  });
}
