import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' show EvidenceDrop, EvidenceDropMode;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'shell_evidence_feed_fixture.dart';

void main() {
  late Directory temp;
  late Directory repository;
  late ShellEvidenceRecipe recipe;
  late Directory inbox;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('shell-evidence-feed-');
    addTearDown(() => temp.delete(recursive: true));
    recipe = await ShellEvidenceRecipe.load(temp);
    repository = await createEvidenceRepo(temp);
    inbox = Directory(p.join(DartclawConfig.workspaceDirFor(temp.path), 'inbox'));
  });

  test('the documented shell job emits a valid snapshot with full and empty commit messages', () async {
    final declared = ScheduledJob.fromConfig(recipe.config.scheduling.jobs.single);
    expect(declared.shellDefinition!.output, 'repo-log.evidence.jsonl');
    expect(declared.shellDefinition!.outputTarget, ShellJobOutputTarget.inbox);
    expect(recipe.config.knowledge.inbox.enabled, isTrue);

    const title = 'Title with "quotes" and a \\ backslash';
    const message = '$title\n\nA tab\tand café 雪.';
    final full = await commitEvidence(repository, message, at: '2026-11-10T12:34:56+02:00');
    final empty = await commitEvidence(repository, '', at: '2026-11-11T12:34:56+02:00');
    final accent = await commitEvidence(repository, 'A café change', at: '2026-11-12T12:34:56+02:00');
    final encoding = await Process.run('git', [
      'config',
      'i18n.logOutputEncoding',
      'ISO-8859-1',
    ], workingDirectory: repository.path);
    expect(encoding.exitCode, 0, reason: '${encoding.stderr}');

    final job = recipe.compose(repository, temp.path);
    await job.onExecute!();

    final file = File(p.join(inbox.path, 'repo-log.evidence.jsonl'));
    final drop = EvidenceDrop.parse(await file.readAsString());
    expect(drop.source, 'git:dartclaw');
    expect(drop.mode, EvidenceDropMode.snapshot);
    expect(drop.records.map((record) => record.externalId), [accent, empty, full]);
    for (final record in drop.records) {
      expect(record.url, 'https://github.com/DartClaw/dartclaw/commit/${record.externalId}');
      expect(record.author, 'Kim Example');
      expect(record.domains.values, ['eng']);
    }
    expect(drop.records[0].title, 'A café change');
    expect(drop.records[0].body, 'A café change');
    expect(drop.records[0].createdAt, DateTime.utc(2026, 11, 12, 10, 34, 56));
    expect(drop.records[1].title, '');
    expect(drop.records[1].body, '(no commit message)');
    expect(drop.records[1].createdAt, DateTime.utc(2026, 11, 11, 10, 34, 56));
    expect(drop.records.last.title, title);
    expect(drop.records.last.body, message);
    expect(drop.records.last.createdAt, DateTime.utc(2026, 11, 10, 10, 34, 56));
  });

  test('the documented script refuses a non-HTTP URL base before publishing a file', () async {
    await commitEvidence(repository, 'initial commit', at: '2026-11-10T12:34:56+02:00');
    final job = recipe.compose(repository, temp.path, urlBase: 'ftp://example.com/x');

    await expectLater(job.onExecute!(), throwsA(predicate((Object error) => '$error'.contains('exited 2'))));
    expect(inbox.existsSync(), isFalse);
  });
}
