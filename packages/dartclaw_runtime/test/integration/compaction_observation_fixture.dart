import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show Session;
import 'package:dartclaw_runtime/src/memory_handlers.dart';
import 'package:dartclaw_runtime/src/turn_manager.dart' show TurnContext;
import 'package:dartclaw_runtime/src/turn_runner.dart' show CompactionCaptureStatus, CompactionObservationWriter;
import 'package:logging/logging.dart';
import 'package:test/test.dart';

import '../helpers/search_index_test_support.dart';

export 'package:dartclaw_runtime/src/turn_runner.dart' show CompactionCaptureStatus;

typedef ContextCapture = ({String sessionId, String contextId, String trigger, CompactionCaptureStatus status});

/// Collects each context capture outcome the turn runner logs until the test ends.
List<ContextCapture> recordContextCaptures() {
  final pattern = RegExp(r'^Context capture: session=(.*), context=(.*), trigger=(.*), status=(.*)$');
  final captures = <ContextCapture>[];
  final subscription = Logger.root.onRecord.where((record) => record.loggerName == 'TurnRunner').listen((record) {
    final match = pattern.firstMatch(record.message);
    if (match == null) return;
    captures.add((
      sessionId: match[1]!,
      contextId: match[2]!,
      trigger: match[3]!,
      status: CompactionCaptureStatus.values.byName(match[4]!),
    ));
  });
  addTearDown(subscription.cancel);
  return captures;
}

Future<({MemoryCorpusService corpus, CompactionObservationWriter writer})> createCaptureWriter({
  CompactionCaptureStatus? Function(bool Function() stillAllowed)? failpoint,
  Future<void> Function()? beforeWrite,
}) async {
  final workspace = Directory.systemTemp.createTempSync('dartclaw_capture_writer_');
  final index = await prepareMemoryIndex();
  var injectedWrite = beforeWrite;
  final corpus = MemoryCorpusService(
    workspaceDir: workspace.path,
    transitionHook: (_, _) {
      final write = injectedWrite;
      injectedWrite = null;
      return write?.call();
    },
  );
  final memoryFile = MemoryFileService(corpusService: corpus);
  final handlers = createMemoryHandlers(
    memoryIndex: index,
    memoryFile: memoryFile,
    searchBackend: LexicalSearchBackend(index: index),
  );
  addTearDown(() async {
    await corpus.close();
    await workspace.delete(recursive: true);
  });
  Future<CompactionCaptureStatus> writer(
    Session session,
    TurnContext? _,
    String text,
    String sourceEvent,
    bool Function() stillAllowed,
  ) async {
    final injected = failpoint?.call(stillAllowed);
    if (injected != null) return injected;
    if (!stillAllowed()) return CompactionCaptureStatus.skipped;
    final saved = await handlers.recordObservation(
      text,
      MemoryCaptureContext(
        sourceLocator: 'session:${session.id}',
        sourceEvent: sourceEvent,
        originKind: MemoryOriginKind.turn,
        sessionRef: session.id,
        audiencePrincipal: 'owner',
      ),
      stillAllowed,
    );
    return saved ? CompactionCaptureStatus.saved : CompactionCaptureStatus.skipped;
  }

  return (corpus: corpus, writer: writer);
}
