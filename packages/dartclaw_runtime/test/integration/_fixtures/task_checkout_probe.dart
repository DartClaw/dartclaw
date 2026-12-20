import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/src/task/task_event_recorder.dart';
import 'package:dartclaw_runtime/src/task/task_service.dart';

Future<void> main(List<String> args) async {
  final uri = Uri.parse(Platform.environment['DARTCLAW_TEST_POSTGRES_URL']!);
  final backend = await PostgresBackend.open(
    dsn: uri.replace(queryParameters: {...uri.queryParameters, 'sslmode': 'disable'}).toString(),
    namespace: args.single,
    poolSize: 1,
  );
  final tasks = TaskService(
    DatabaseTaskRepository(backend),
    agentExecutionRepository: DatabaseAgentExecutionRepository(backend),
    executionTransactor: DatabaseExecutionRepositoryTransactor(backend),
    eventRecorder: TaskEventRecorder(eventService: TaskEventService(backend)),
  );
  await tasks.create(id: 'orphan', title: 'checked out', description: 'uncertain', autoStart: true);
  await tasks.transition('orphan', TaskStatus.running);
  stdout.writeln('checked out');
  await stdin.first;
}
