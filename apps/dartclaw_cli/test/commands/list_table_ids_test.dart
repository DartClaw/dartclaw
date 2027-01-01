import 'package:args/command_runner.dart';
import 'package:dartclaw_cli/src/commands/workflow/api_workflow_connection.dart';
import 'package:dartclaw_cli/src/commands/feedback/feedback_list_command.dart';
import 'package:dartclaw_cli/src/commands/jobs/jobs_list_command.dart';
import 'package:dartclaw_cli/src/commands/projects/projects_list_command.dart';
import 'package:dartclaw_cli/src/commands/sessions/sessions_list_command.dart';
import 'package:dartclaw_cli/src/commands/tasks/tasks_list_command.dart';
import 'package:dartclaw_cli/src/commands/traces/traces_list_command.dart';
import 'package:dartclaw_cli/src/commands/workflow/workflow_runs_command.dart';
import 'package:dartclaw_client/dartclaw_client.dart';
import 'package:test/test.dart';

import '../helpers/fake_api_transport.dart';

void main() {
  const id = '3f2b8c1e-5d7a-4e9b-8c3d-1a2b3c4d5e6f';
  const secondId = '9a8b7c6d-5e4f-4a3b-9c2d-1e0f9a8b7c6d';

  // The show commands and the filters look an ID up exactly, so a cut one is unusable.
  for (final (name, build, body, header, ids)
      in <(String, Command<void> Function(DartclawApiClient, void Function(String)), Object, String, List<String>)>[
        (
          'tasks',
          (client, write) => TasksListCommand(apiClient: client, writeLine: write),
          [
            {'id': id, 'title': 'T', 'status': 'draft'},
            {'id': 'short', 'title': 'T', 'status': 'draft'},
          ],
          'TITLE',
          [id],
        ),
        (
          'sessions',
          (client, write) => SessionsListCommand(apiClient: client, writeLine: write),
          [
            {'id': id, 'type': 'user', 'updatedAt': '2026-01-01T12:00:00Z'},
            {'id': 'short', 'type': 'user', 'updatedAt': '2026-01-01T12:00:00Z'},
          ],
          'TYPE',
          [id],
        ),
        (
          'workflow runs',
          (client, write) => WorkflowRunsCommand(
            connection: ApiWorkflowConnection(apiClient: client),
            writeLine: write,
          ),
          [
            {'id': id, 'definitionName': 'code-review', 'status': 'running'},
            {'id': 'short', 'definitionName': 'code-review', 'status': 'running'},
          ],
          'DEFINITION',
          [id],
        ),
        (
          'traces',
          (client, write) => TracesListCommand(apiClient: client, writeLine: write),
          {
            'traces': [
              {'id': id, 'sessionId': secondId, 'provider': 'claude'},
              {'id': 'short', 'sessionId': 'short', 'provider': 'claude'},
            ],
          },
          'PROVIDER',
          [id, secondId],
        ),
        (
          'feedback',
          (client, write) => FeedbackListCommand(apiClient: client, writeLine: write),
          {
            'feedback': [
              {
                'taskId': id,
                'runId': secondId,
                'stepId': 'review-the-final-plan',
                'projectId': 'a-long-project',
                'text': 'body',
              },
              {'taskId': null, 'runId': null, 'stepId': null, 'projectId': null, 'text': 'body'},
            ],
          },
          'TEXT',
          [id, secondId, 'review-the-final-plan', 'a-long-project'],
        ),
        (
          'jobs',
          (client, write) => JobsListCommand(apiClient: client, writeLine: write),
          [
            {'id': 'a-job-name-longer-than-twenty', 'schedule': '0 8 * * *'},
            {'id': 'short', 'schedule': '0 8 * * *'},
          ],
          'SCHEDULE',
          ['a-job-name-longer-than-twenty'],
        ),
        (
          'projects',
          (client, write) => ProjectsListCommand(apiClient: client, writeLine: write),
          [
            {'id': 'a-project-id-longer-than-sixteen', 'name': 'P', 'status': 'ready'},
            {'id': 'short', 'name': 'P', 'status': 'ready'},
          ],
          'NAME',
          ['a-project-id-longer-than-sixteen'],
        ),
      ]) {
    test('$name list prints whole IDs in aligned columns', () async {
      final output = <String>[];
      final client = DartclawApiClient(
        baseUri: Uri.parse('http://localhost:3333'),
        transport: FakeApiTransport(sendResponses: [jsonResponse(200, body)]),
      );
      final command = build(client, output.add);
      await (CommandRunner<void>('dartclaw', 'test')..addCommand(command)).run([command.name]);

      final [headerLine, longRow, shortRow] = output;
      for (final id in ids) {
        expect(longRow.split(RegExp(r'\s+')), contains(id));
      }
      final column = headerLine.indexOf(header);
      for (final row in [longRow, shortRow]) {
        expect(row.substring(column - 2, column), '  ');
        expect(row[column], isNot(' '));
      }
    });
  }
}
