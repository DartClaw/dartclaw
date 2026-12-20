import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show Session;
import 'package:dartclaw_runtime/src/memory_handlers.dart';
import 'package:dartclaw_runtime/src/turn_manager.dart' show TurnContext;
import 'package:dartclaw_runtime/src/turn_runner.dart' show CompactionObservationWriter;
import 'package:test/test.dart';

import '../helpers/search_index_test_support.dart';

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
  final memoryFile = MemoryFileService(baseDir: workspace.path, corpusService: corpus);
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
