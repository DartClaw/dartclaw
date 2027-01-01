import '../connected_command_support.dart';

class ProjectsListCommand extends ConnectedCommand {
  new({super.config, super.apiClient, super.writeLine, super.exitFn}) {
    argParser.addFlag('json', negatable: false, help: 'Output as JSON');
  }

  @override
  String get name => 'list';

  @override
  String get description => 'List projects';

  @override
  Future<void> run() => runConnected((apiClient) async {
    final projects = await apiClient.getList('/api/projects');
    if (argResults!['json'] as bool) {
      writePrettyJson(writeLine, projects);
      return;
    }
    if (projects.isEmpty) {
      writeLine('No projects found.');
      return;
    }
    final idWidth = idColumnWidth(projects.map((project) => (project as Map)['id']), 16);
    writeLine(
      '  ${'ID'.padRight(idWidth)}  ${'NAME'.padRight(18)}  ${'REMOTE'.padRight(28)}  ${'BRANCH'.padRight(12)}  STATUS',
    );
    for (final raw in projects) {
      final project = Map<String, dynamic>.from(raw as Map);
      final id = (project['id']?.toString() ?? '').padRight(idWidth);
      final name = truncate(project['name']?.toString() ?? '', 18).padRight(18);
      final remote = truncate(project['remoteUrl']?.toString() ?? '', 28).padRight(28);
      final branch = (project['defaultBranch']?.toString() ?? '').padRight(12);
      final status = project['status']?.toString() ?? 'unknown';
      writeLine('  $id  $name  $remote  $branch  $status');
    }
  });
}
