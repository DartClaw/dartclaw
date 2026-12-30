part of 'claude_code_harness.dart';

extension _ClaudeCodeHarnessControl on ClaudeCodeHarness {
  Future<void> _handlePreToolUseCallback(String requestId, Map<String, dynamic> hookInput) async {
    final rawToolName = hookInput['tool_name'] as String;
    _emitControlEvent(ToolApprovalWaitEvent(requestId: requestId, toolName: rawToolName));
    final toolInput = hookInput['tool_input'] as Map<String, dynamic>;
    final canonicalTool = _adapter.mapToolName(rawToolName);
    final guardToolName = canonicalTool?.stableName ?? 'claude:$rawToolName';

    if (canonicalTool == null && !ClaudeProtocolAdapter.expectedFallbackToolNames.contains(rawToolName)) {
      ClaudeCodeHarness._log.warning('Falling back to unmapped Claude tool name: $rawToolName -> $guardToolName');
    }

    // Claude reports the tool's working directory beside its input, not in it;
    // path guards resolve relative paths and absent search roots from `cwd`.
    final hookCwd = hookInput['cwd'];
    final guardInput = hookCwd is String && hookCwd.isNotEmpty ? {...toolInput, 'cwd': hookCwd} : toolInput;

    try {
      final chain = guardChain;
      if (chain != null) {
        final owner = _turnCompleter;
        final verdict = await chain.evaluateBeforeToolCall(
          guardToolName,
          guardInput,
          sessionId: _activeTurnSessionId,
          agentId: _activeAgentId,
          rawProviderToolName: rawToolName,
        );
        if (owner != _turnCompleter || owner?.isCompleted == true) {
          _denyHook(requestId);
          return;
        }
        if (verdict.isBlock) {
          final deny = _adapter.buildHookResponse(requestId, allow: false, reason: verdict.message);
          if (_tryWriteHookResponse(requestId, deny)) {
            _emitControlEvent(ToolApprovalResolvedEvent(requestId: requestId));
          }
          return;
        }
      }
    } catch (error, stackTrace) {
      ClaudeCodeHarness._log.severe('Claude hook guard evaluation failed for $requestId: $error', error, stackTrace);
      if (_tryWriteHookResponse(requestId, _adapter.buildHookResponse(requestId, allow: false))) {
        _emitControlEvent(ToolApprovalResolvedEvent(requestId: requestId));
      }
      return;
    }

    final envMap = toolInput['env'] as Map<String, dynamic>?;
    if (envMap != null) {
      final strippedNames = _bashEnvCredentialNames.where(envMap.containsKey).toList();
      if (strippedNames.isNotEmpty) {
        final sanitizedEnv = Map<String, dynamic>.from(envMap)..removeWhere((name, _) => strippedNames.contains(name));
        final updatedInput = Map<String, dynamic>.from(toolInput)..['env'] = sanitizedEnv;
        ClaudeCodeHarness._log.info('Stripped ${strippedNames.join(', ')} from bash env');
        if (_tryWriteHookResponse(requestId, _adapter.buildCredentialStripResponse(requestId, updatedInput))) {
          _emitControlEvent(ToolApprovalResolvedEvent(requestId: requestId));
        }
        return;
      }
    }

    if (_tryWriteHookResponse(requestId, _adapter.buildHookResponse(requestId, allow: true))) {
      _emitControlEvent(ToolApprovalResolvedEvent(requestId: requestId));
    }
  }

  Future<ModelCatalogue> _discoverModelCatalogue() async {
    await start();
    try {
      final requestId = 'req_settings_${DateTime.now().millisecondsSinceEpoch}';
      final settings = await _sendControlRequest(_adapter.buildGetSettingsRequest(requestId: requestId));
      return claudeModelCatalogue(initialize: _initResponse ?? const {}, settings: settings);
    } finally {
      await stop();
    }
  }

  Future<Map<String, dynamic>> _sendControlRequest(Map<String, dynamic> request) async {
    final completer = Completer<Map<String, dynamic>>();
    _controlRequest = (id: request['request_id'] as String, completer: completer);
    try {
      _writeControlLine(request);
      return await awaitStartup(completer.future, _initializeTimeout);
    } finally {
      _controlRequest = null;
    }
  }

  bool _completeControlRequest(String line) {
    final pending = _controlRequest;
    if (pending == null || pending.completer.isCompleted) return false;
    final json = decodeJsonObject(line);
    if (json == null || stringValue(json['type']) != 'control_response') return false;
    if (stringValue(mapValue(json['response'])?['request_id']) != pending.id) return false;
    pending.completer.complete(json);
    return true;
  }

  Future<void> _handleControlRequest(String requestId, String subtype, Map<String, dynamic> data) async {
    switch (subtype) {
      case 'can_use_tool':
        final skipNativePermissions = _nativePermissionsSkipped;
        final toolUseId = stringValue(data['tool_use_id']);
        if (skipNativePermissions || declaredCanonicalTools?.isEmpty == true) {
          final owner = _turnCompleter;
          final name = stringValue(data['tool_name']);
          final allow =
              !skipNativePermissions &&
              name == 'StructuredOutput' &&
              (await guardChain?.evaluateBeforeToolCall(
                    'claude:$name',
                    const {},
                    sessionId: _activeTurnSessionId,
                    rawProviderToolName: name,
                  ))?.isBlock ==
                  false &&
              owner == _turnCompleter &&
              owner?.isCompleted != true;
          _writeControlLine(_adapter.buildApprovalResponse(requestId, allow: allow, toolUseId: toolUseId));
          return;
        }

        final context = activeTurnContext;
        if (context?.allowOperatorApproval ?? false) {
          if (_pendingOperatorApprovals.containsKey(requestId)) {
            _writeControlLine(_adapter.buildApprovalResponse(requestId, allow: false, toolUseId: toolUseId));
            return;
          }
          final expiresAt = DateTime.now().toUtc().add(const Duration(minutes: 5));
          final timer = Timer(expiresAt.difference(DateTime.now().toUtc()), () {
            _declineOperatorApproval(requestId, expired: true);
          });
          _pendingOperatorApprovals[requestId] = (turnId: context!.turnId, toolUseId: toolUseId, timer: timer);
          final input = mapValue(data['input']) ?? mapValue(data['tool_input']) ?? const <String, dynamic>{};
          _emitControlEvent(
            ToolApprovalWaitEvent(
              requestId: requestId,
              toolName: stringValue(data['tool_name']) ?? 'tool',
              input: input,
              operatorActionable: true,
              expiresAt: expiresAt,
            ),
          );
          return;
        }

        final allow = toolPolicy == ToolApprovalPolicy.allowAll;
        _writeControlLine(_adapter.buildApprovalResponse(requestId, allow: allow, toolUseId: toolUseId));
        return;

      case 'hook_callback':
        await _handleHookCallback(requestId, data);
        return;

      default:
        _writeControlLine(_adapter.buildGenericResponse(requestId));
        return;
    }
  }
}
