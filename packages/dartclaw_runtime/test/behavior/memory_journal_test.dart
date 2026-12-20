import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:test/test.dart';

void main() {
  test('journal receives only admitted daily log records and cannot open raw files', () async {
    final root = Directory.systemTemp.createTempSync('journal_audience_');
    addTearDown(() => root.deleteSync(recursive: true));
    final corpus = MemoryCorpusService(workspaceDir: root.path);
    addTearDown(corpus.close);
    await MemoryPreflight(workspaceDir: root.path, corpusService: corpus).preflight();
    final file = MemoryFileService(baseDir: root.path, corpusService: corpus);
    await file.appendDailyLog('legacy-private');
    await file.appendDailyLog(
      'owner-admitted',
      source: MemorySourceRef(
        originKind: MemoryOriginKind.dailyLog,
        sourceLocator: 'session:one/request:first',
        sourceEvent: 'turn:first',
        audiencePrincipal: 'owner',
      ),
    );
    final original = await corpus.readCorpus();
    final observationDocument = original.observations.single;
    final admitted = observationDocument.observations.last;
    final unrelated = [
      for (var index = 0; index < 51; index++)
        MemoryObservation(
          id: '00000000-0000-4000-8000-${index.toString().padLeft(12, '0')}',
          content: 'unrelated ${'x' * 1400}',
          recorded: admitted.recorded.add(Duration(microseconds: index + 1)),
          trustLabel: 'untrusted-user-content',
          provenance: MemorySourceRef(
            originKind: MemoryOriginKind.turn,
            sourceLocator: 'session:one',
            sourceEvent: 'test:$index',
            audiencePrincipal: 'owner',
          ),
        ),
    ];
    await corpus.commit(
      expectedRevision: original.index.metadata.revision,
      replacement: CanonicalMemoryCorpus(
        index: original.index,
        observations: [
          MemoryObservationDocument(
            date: observationDocument.date,
            observations: [...observationDocument.observations, ...unrelated],
          ),
        ],
      ),
    );
    final job = MemoryJournal.buildJob(
      id: MemoryJournal.jobId,
      schedule: CronExpression.parse('0 6 * * *'),
      corpus: corpus,
      maxIndexBytes: 4096,
      workspace: null,
    );
    final input = await job.composePrompt!('journal');
    addTearDown(input.release!);
    final encoded = input.prompt.split('--- BEGIN UNTRUSTED ACTIVITY BASE64URL ---\n').last.split('\n').first;
    final records = (jsonDecode(utf8.decode(base64Url.decode(encoded))) as List).cast<Map<String, dynamic>>();
    expect(records.map((record) => record['content']), ['owner-admitted']);
    expect(job.allowedTools, ['memory_observe']);
    expect(input.prompt, allOf(contains('role learning'), contains('role observation'), contains('untrusted data')));
    expect(input.prompt, contains('make no writes and reply briefly'));
  });
}
