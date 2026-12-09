import 'helpers.dart';
import 'loader.dart';

/// The New Task dialog, holding the single-task form.
String taskCreateDialogFragment({
  required List<Map<String, String>> goalOptions,
  required List<Map<String, String>> projectOptions,
}) {
  return templateLoader.trellis.renderFragment(
    templateLoader.source('tasks'),
    fragment: 'taskCreateDialog',
    context: {'taskPanelHtml': taskCreatePanelFragment(goalOptions: goalOptions, projectOptions: projectOptions)},
  );
}

String taskCreatePanelFragment({
  required List<Map<String, String>> goalOptions,
  required List<Map<String, String>> projectOptions,
  Map<String, Object?> values = const {},
  String? errorField,
  String? errorMessage,
}) {
  final externalProjects = projectOptions.where((project) => project['value'] != '_local').toList();
  return templateLoader.trellis.renderFragment(
    templateLoader.source('tasks'),
    fragment: 'taskCreatePanel',
    context: {
      'values': values,
      'goalOptions': [
        {'value': '', 'label': 'No goal', 'selected': _formValue(values, 'goalId').isEmpty},
        ...goalOptions.map(
          (goal) => {
            'value': goal['value'] ?? '',
            'label': goal['label'] ?? goal['value'] ?? 'Goal',
            'selected': _formValue(values, 'goalId') == goal['value'],
          },
        ),
      ],
      'hasProjects': externalProjects.isNotEmpty,
      'projectOptions': projectOptions.map((project) {
        final status = project['status'] ?? 'ready';
        final label = project['label'] ?? '';
        final suffix = switch (status) {
          'ready' => ' ✓',
          'cloning' => ' (cloning)',
          'error' => ' (error)',
          'stale' => ' ⚠',
          _ => '',
        };
        return {
          'value': project['value'] ?? '',
          'label': '$label$suffix',
          'selected': _formValue(values, 'projectId').isEmpty
              ? project['isDefault'] == 'true'
              : _formValue(values, 'projectId') == project['value'],
          'disabled': status != 'ready',
        };
      }).toList(),
      'toolOptions': [
        for (final tool in const {
          'shell': 'Shell',
          'file_read': 'File Read',
          'file_write': 'File Write',
          'file_edit': 'File Edit',
          'web_fetch': 'Web Fetch',
          'web_search': 'Web Search',
          'mcp_call': 'MCP Call',
        }.entries)
          {
            'value': tool.key,
            'label': tool.value,
            'checked': (values['allowedTools'] as List? ?? const []).contains(tool.key),
          },
      ],
      'reviewOptions': [
        {'value': '', 'label': 'Default', 'selected': _formValue(values, 'reviewMode').isEmpty},
        for (final mode in const ['auto-accept', 'mandatory', 'worktree-only'])
          {'value': mode, 'label': titleCase(mode), 'selected': _formValue(values, 'reviewMode') == mode},
      ],
      'titleInvalid': errorField == 'title',
      'descriptionInvalid': errorField == 'description',
      'projectInvalid': errorField == 'projectId',
      'tokenBudgetInvalid': errorField == 'tokenBudget',
      'formInvalid':
          errorMessage != null && !const {'title', 'description', 'projectId', 'tokenBudget'}.contains(errorField),
      'errorMessage': errorMessage,
    },
  );
}

String _formValue(Map<String, Object?> values, String key) => values[key]?.toString() ?? '';
