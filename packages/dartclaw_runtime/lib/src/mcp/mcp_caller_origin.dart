import 'package:dartclaw_core/dartclaw_core.dart' show RunOrigin, TurnProvenance;

/// Where an MCP tool started a task or run: the calling [turn]'s surface and channel fields, or
/// `mcp` for a caller running no turn (an external client on the gateway token or a named client).
///
/// Read from the host's record of the calling turn alone, never from a tool argument. [starter] is the principal a
/// run records; a task records none, its starter being its `createdBy`.
RunOrigin mcpCallerOrigin(TurnProvenance? turn, {String? starter}) => turn == null
    ? RunOrigin(surface: 'mcp', starter: starter)
    : RunOrigin(
        surface: turn.surface,
        channelType: turn.channelType,
        recipientId: turn.recipientId,
        threadId: turn.threadId,
        sessionKey: turn.sessionKey,
        senderId: turn.initiatingSenderId ?? turn.senderId,
        starter: starter,
        admittingRow: turn.admittingRow,
        requestId: turn.requestId,
        workBindingProof: turn.workBindingProof,
      );
