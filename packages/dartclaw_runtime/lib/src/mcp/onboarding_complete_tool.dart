import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:path/path.dart' as p;

/// MCP tool that marks conversational onboarding complete by clearing ONBOARDING.md.
///
/// The MCP surface is shared, so any agent it is allowed to can call it.
class OnboardingCompleteTool implements McpTool {
  final String workspaceDir;

  new({required this.workspaceDir});

  @override
  String get name => 'onboarding_complete';

  @override
  String get description => 'Mark conversational onboarding complete and remove the ONBOARDING.md sentinel.';

  @override
  Map<String, dynamic> get inputSchema => {
    'type': 'object',
    'properties': <String, dynamic>{},
    'additionalProperties': false,
  };

  @override
  McpToolAccess get access => McpToolAccess.write;

  @override
  Future<ToolResult> call(Map<String, dynamic> args) async {
    final file = File(p.join(workspaceDir, 'ONBOARDING.md'));
    if (!file.existsSync()) {
      return const ToolResult.text('Onboarding is already complete: ONBOARDING.md is absent.');
    }

    try {
      file.deleteSync();
      return const ToolResult.text('Onboarding complete: ONBOARDING.md removed.');
    } on FileSystemException catch (e) {
      return ToolResult.error('Failed to remove ONBOARDING.md: ${e.message}');
    }
  }
}
