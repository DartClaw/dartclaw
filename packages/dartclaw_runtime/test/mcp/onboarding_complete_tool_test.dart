import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/src/mcp/onboarding_complete_tool.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory tempDir;
  late OnboardingCompleteTool tool;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('onboarding_complete_tool_test_');
    tool = OnboardingCompleteTool(workspaceDir: tempDir.path);
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  test('removes active ONBOARDING.md', () async {
    final sentinel = File(p.join(tempDir.path, 'ONBOARDING.md'))..writeAsStringSync('onboarding');

    final result = await tool.call({});

    expect(result, isA<ToolResultText>());
    expect((result as ToolResultText).content, contains('Onboarding complete'));
    expect(sentinel.existsSync(), isFalse);
  });

  test('returns descriptive no-op when ONBOARDING.md is absent', () async {
    final result = await tool.call({});

    expect(result, isA<ToolResultText>());
    expect((result as ToolResultText).content, contains('already complete'));
    expect(Directory(tempDir.path).listSync(), isEmpty);
  });
}
