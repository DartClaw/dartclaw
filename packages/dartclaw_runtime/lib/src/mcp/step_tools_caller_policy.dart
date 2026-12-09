import 'package:dartclaw_core/dartclaw_core.dart' show CanonicalTool;
import 'package:logging/logging.dart';

import 'mcp_server.dart' show McpCallerPolicy;

/// What a host worker leased for a step with a declared `allowedTools` may reach on `/mcp`: the DartClaw tools that
/// list names, on every provider.
///
/// A tool is admitted when its canonical name, `mcp_call` for a tool with no canonical entry, is in the list: the
/// decision the worker's `TaskToolFilterGuard` makes for the same call. Codex runs that guard only inside its
/// approval handler, so without this policy a Codex step would list and run every DartClaw tool. A worker that also
/// serves a logical agent passes [also] too, so a tool must clear both.
final class StepToolsCallerPolicy implements McpCallerPolicy {
  /// Creates the policy over [allowedTools], naming each own tool's canonical through [canonicals].
  new(Iterable<String> allowedTools, this._canonicals, {McpCallerPolicy? also})
    : _allowed = allowedTools.toSet(),
      _also = also;

  static final _log = Logger('StepToolsCallerPolicy');

  final Set<String> _allowed;
  final Map<String, CanonicalTool> _canonicals;
  final McpCallerPolicy? _also;

  bool _listed(String toolName) => _allowed.contains((_canonicals[toolName] ?? CanonicalTool.mcpCall).stableName);

  @override
  bool allows(String toolName) => _listed(toolName) && (_also?.allows(toolName) ?? true);

  @override
  void onDenied(String toolName) {
    if (!_listed(toolName)) {
      _log.warning('A workflow step called DartClaw MCP tool "$toolName" outside its allowed tools');
      return;
    }
    _also?.onDenied(toolName);
  }
}
