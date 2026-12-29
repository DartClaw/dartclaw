import 'dart:io';

import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowAssetSourceResolver;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory tempDir;

  setUp(() => tempDir = Directory.systemTemp.createTempSync('workflow_asset_source_resolver_test_'));
  tearDown(() => tempDir.deleteSync(recursive: true));

  test('built-in workflow directory follows supplied, discovered and prefer-source precedence', () {
    final checkout = p.join(tempDir.path, 'checkout');
    final discovered = p.join(checkout, 'packages', 'dartclaw_workflow', 'lib', 'src', 'workflow', 'definitions');
    final supplied = p.join(tempDir.path, 'supplied');
    final nested = p.join(checkout, 'apps', 'cli');
    for (final path in [discovered, supplied, nested]) {
      Directory(path).createSync(recursive: true);
    }

    String? resolve({String? suppliedDir, bool discover = true, bool prefer = false, List<String>? roots}) =>
        WorkflowAssetSourceResolver.resolveBuiltInWorkflowSourceDir(
          suppliedDir: suppliedDir,
          discoverSourceTree: discover,
          preferSourceTree: prefer,
          candidateRootsForTesting: roots ?? [nested],
        );

    expect(resolve(suppliedDir: supplied), supplied);
    expect(resolve(suppliedDir: supplied, prefer: true), discovered);
    expect(resolve(), discovered);

    expect(resolve(suppliedDir: supplied, discover: false, prefer: true), supplied);
    expect(resolve(discover: false), isNull);

    expect(resolve(suppliedDir: supplied, prefer: true, roots: const []), supplied);
    expect(resolve(roots: const []), isNull);
    expect(resolve(suppliedDir: p.join(tempDir.path, 'missing'), discover: false), isNull);
  });
}
