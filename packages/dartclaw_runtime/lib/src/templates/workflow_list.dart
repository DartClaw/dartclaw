import 'components.dart';
import 'helpers.dart';
import 'layout.dart';
import 'loader.dart';
import 'sidebar.dart';
import 'topbar.dart';

import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowSummary;

/// One view model per definition. A project's own definition ([WorkflowSummary.projectId]) is labelled with its
/// project from [projectNames] and launches for that project only.
List<Map<String, dynamic>> workflowDefinitionViewModels(
  List<WorkflowSummary> definitions, {
  Map<String, String> projectNames = const {},
}) => definitions.map((definition) {
  final projectId = definition.projectId;
  final key = projectId == null ? definition.name : '${definition.name}-$projectId';
  return {
    'name': definition.name,
    'scoped': projectId != null,
    'projectId': projectId ?? '',
    'projectLabel': projectNames[projectId] ?? projectId ?? '',
    'description': definition.description,
    'stepCount': definition.stepCount,
    'hasLoops': definition.hasLoops,
    'errorId': 'workflow-error-$key',
    'projectSelectId': 'workflow-project-$key',
    'variableInputs': [
      for (final entry in definition.variables.entries)
        {
          'id': 'workflow-var-$key-${entry.key}',
          'inputName': 'var_${entry.key}',
          'name': entry.key,
          'label': titleCase(entry.key),
          'description': entry.value.description,
          'placeholder': entry.value.description,
          'required': entry.value.required,
          'defaultValue': entry.value.defaultValue ?? '',
        },
    ],
  };
}).toList();

/// Renders the Workflows page: the definition browser, each definition with its launch form.
///
/// [definitions] are the view models of [workflowDefinitionViewModels]; [projectOptions] feed each launch form's
/// project picker.
String workflowListPageTemplate({
  required SidebarData sidebarData,
  required List<NavItem> navItems,
  required List<Map<String, dynamic>> definitions,
  required List<Map<String, dynamic>> projectOptions,
  String restartBannerHtml = '',
  String appName = 'DartClaw',
}) {
  final sidebar = buildSidebar(sidebarData: sidebarData, navItems: navItems, appName: appName);
  final topbar = pageTopbarTemplate(title: 'Workflows', restartBannerHtml: restartBannerHtml);

  final body = templateLoader.trellis.render(templateLoader.source('workflow_list'), {
    'sidebar': sidebar,
    'topbar': topbar,
    'definitions': definitions,
    'hasDefinitions': definitions.isNotEmpty,
    'projectOptions': projectOptions,
    'hasProjects': projectOptions.isNotEmpty,
    'emptyDefinitionsHtml': emptyStateTemplate(
      title: 'No workflows available',
      body: 'Add a workflow definition to launch it here.',
    ),
  });

  return layoutTemplate(title: 'Workflows', body: body, appName: appName, scripts: standardShellScripts());
}
