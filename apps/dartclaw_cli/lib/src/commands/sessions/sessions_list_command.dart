import '../connected_command_support.dart';

class SessionsListCommand extends ConnectedCommand {
  new({super.config, super.apiClient, super.writeLine, super.exitFn}) {
    argParser
      ..addOption('type', help: 'Filter by session type')
      ..addFlag('json', negatable: false, help: 'Output as JSON');
  }

  @override
  String get name => 'list';

  @override
  String get description => 'List sessions';

  @override
  Future<void> run() => runConnected((apiClient) async {
    final sessions = await apiClient.getList(
      '/api/sessions',
      queryParameters: {'type': argResults!['type'] as String?},
    );
    if (argResults!['json'] as bool) {
      writePrettyJson(writeLine, sessions);
      return;
    }
    if (sessions.isEmpty) {
      writeLine('No sessions found.');
      return;
    }
    final idWidth = idColumnWidth(sessions.map((session) => (session as Map)['id']), 14);
    writeLine('  ${'ID'.padRight(idWidth)}  ${'TYPE'.padRight(10)}  ${'PROVIDER'.padRight(10)}  UPDATED');
    for (final raw in sessions) {
      final session = Map<String, dynamic>.from(raw as Map);
      final id = (session['id']?.toString() ?? '').padRight(idWidth);
      final type = (session['type']?.toString() ?? '').padRight(10);
      final provider = (session['provider']?.toString() ?? '—').padRight(10);
      writeLine('  $id  $type  $provider  ${formatDateTime(session['updatedAt'])}');
    }
  });
}
