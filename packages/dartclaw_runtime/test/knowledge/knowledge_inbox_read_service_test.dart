import 'dart:io';

import 'package:dartclaw_runtime/src/knowledge/knowledge_inbox_read_service.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  test('no inbox folder lists or resolves raw evidence drops', () async {
    final workspace = Directory.systemTemp.createTempSync('knowledge_inbox_read_');
    addTearDown(() => workspace.deleteSync(recursive: true));
    final service = KnowledgeInboxReadService(workspaceDir: workspace.path);
    for (final folder in ['inbox', 'processed', 'quarantine', 'skipped']) {
      Directory(p.join(workspace.path, folder)).createSync();
      for (final name in ['x.evidence.jsonl', 'other.EVIDENCE.JSONL']) {
        final locator = p.join(folder, name);
        File(p.join(workspace.path, locator)).writeAsStringSync('unfiltered evidence');
        expect(KnowledgeInboxReadService.supportsLocator(locator), isFalse, reason: locator);
        expect(await service.exists(locator), isFalse, reason: locator);
        expect(await service.read(locator), isNull, reason: locator);
      }
    }
    final notes = p.join('inbox', 'notes.md');
    File(p.join(workspace.path, notes)).writeAsStringSync('regular inbox source');

    expect(await service.read(notes), 'regular inbox source');
    expect((await service.list()).map((item) => item.locator), [notes]);
  });
}
