part of 'harness_wiring.dart';

extension _HarnessWiringMemory on HarnessWiring {
  Future<Map<String, dynamic>> _callScopedMemory(
    String toolName,
    Map<String, dynamic> arguments,
    McpCallerContext caller,
  ) async {
    final access = _memoryAccessFor(toolName);
    final memory = await memoryContextFor(caller, access: access);
    final authority = _knowledgeReadAuthority;
    if (memory == null) {
      await authority?.auditPrivateMemoryRefusal(caller, tool: toolName);
      final reader = caller.turn?.admittingRow?.id ?? caller.authorityId;
      throw StateError('Private memory is refused for reader $reader');
    }
    final handlers =
        _workspaceMemoryHandlers[memory.principal] ??
        (throw StateError('Memory workspace is unavailable: ${memory.principal}'));
    if (access == MemoryAccess.read) {
      if (authority == null) throw StateError('Knowledge read authority is unavailable');
      final context = (userId: memory.principal, caller: caller, authority: authority);
      return switch (toolName) {
        'memory_search' => handlers.search(arguments, context),
        'memory_read' => handlers.read(arguments, context),
        _ => throw StateError('Unsupported memory tool: $toolName'),
      };
    }
    final jobId = caller.turn?.jobId;
    // Only the job built for this very workspace marks its entries, never another id that shares the prefix.
    final originKind = switch (jobId) {
      final id? when id == workspaceMemoryJobId(MemoryJournal.jobId, memory.workspace) => MemoryOriginKind.journal,
      final id? when id == workspaceMemoryJobId(memoryCurationJobId, memory.workspace) => MemoryOriginKind.curation,
      _ => MemoryOriginKind.turn,
    };
    final context = MemoryCaptureContext(
      userId: memory.principal,
      audiencePrincipal: memory.principal,
      originKind: originKind,
      sourceLocator: originKind != MemoryOriginKind.turn
          ? jobId!
          : caller.taskId != null
          ? 'task:${caller.taskId}'
          : caller.sessionId == null
          ? 'authority:${caller.authorityId}'
          : 'session:${caller.sessionId}',
      caller: caller.agentId ?? (originKind == MemoryOriginKind.turn ? 'mcp-bridge:$toolName' : 'cron:$jobId'),
      sessionRef: caller.sessionId,
      sourceEvent: caller.sourceEvent,
    );
    return switch (toolName) {
      'memory_apply' => handlers.apply(arguments, context),
      'memory_observe' => handlers.observe(arguments, context),
      _ => throw StateError('Unsupported memory tool: $toolName'),
    };
  }

  MemoryAccess _memoryAccessFor(String toolName) =>
      toolName == 'memory_apply' || toolName == 'memory_observe' ? MemoryAccess.write : MemoryAccess.read;

  Future<CompactionCaptureStatus> _writeCompactionObservation(
    Session session,
    TurnContext? turn,
    String text,
    String sourceEvent,
    bool Function() stillAllowed,
  ) async {
    if (!_storage.personalMemoryEnabled) return CompactionCaptureStatus.unavailable;
    final agentName = turn?.agentName;
    final WorkspaceMemoryContext memory;
    try {
      memory = await _storage.memoryContextForCaller(
        sessionId: session.id,
        agentId: agentName,
        callerKind: turn?.provenance?.jobId != null ? MemoryCallerKind.scheduled : MemoryCallerKind.ordinary,
        access: MemoryAccess.write,
      );
    } on MemoryAccessRefused {
      return CompactionCaptureStatus.skipped;
    }
    final memoryHandlers = _workspaceMemoryHandlers[memory.principal];
    if (!stillAllowed()) return CompactionCaptureStatus.skipped;
    if (memoryHandlers == null) return CompactionCaptureStatus.unavailable;
    final saved = await memoryHandlers.recordObservation(
      text,
      MemoryCaptureContext(
        userId: memory.principal,
        audiencePrincipal: memory.principal,
        originKind: MemoryOriginKind.turn,
        sourceLocator: 'session:${session.id}',
        sourceEvent: sourceEvent,
        caller: agentName == null || agentName == 'main' ? 'context:capture' : agentName,
        sessionRef: session.id,
      ),
      stillAllowed,
    );
    return saved ? CompactionCaptureStatus.saved : CompactionCaptureStatus.skipped;
  }
}
