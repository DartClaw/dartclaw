import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/src/task/task_event_recorder.dart';
import 'package:dartclaw_runtime/src/task/task_service.dart';

Future<void> main(List<String> args) async {
  final backend = await PostgresBackend.open(dsn: args.single, poolSize: 1);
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
