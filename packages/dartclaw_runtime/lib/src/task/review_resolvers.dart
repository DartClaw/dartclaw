import 'package:dartclaw_core/dartclaw_core.dart' show ReviewResolver, ReviewResolverKind, TurnProvenance;

/// The resolver of a review from the web UI; a web session carries no principal, so it has no id.
const webReviewResolver = ReviewResolver(kind: ReviewResolverKind.admin, surface: 'web');

/// The resolver of an automatic resolution: an `auto-accept` review mode (every workflow child task has it), a
/// `worktree-only` task without a worktree, or `tasks.completion_action: accept`.
const systemReviewResolver = ReviewResolver(kind: ReviewResolverKind.system, surface: 'system');

/// The resolver of an HTTP API review arriving on [surface]: `api`, or `cli` for a request the connected CLI marks.
ReviewResolver apiReviewResolver(String surface) => ReviewResolver(kind: ReviewResolverKind.admin, surface: surface);

/// The resolver of a review by chat sender [senderId] on [channelType].
///
/// The sender is `admin` only when listed in a non-empty [adminSenders]; an empty list admits every sender to the
/// review gate but names none of them the administrator, so each is `channel`.
ReviewResolver channelReviewResolver({
  required String channelType,
  required String senderId,
  required List<String> adminSenders,
}) => ReviewResolver(
  kind: adminSenders.contains(senderId) ? ReviewResolverKind.admin : ReviewResolverKind.channel,
  surface: channelType,
  id: senderId,
);

/// The resolver of a review an MCP tool call makes.
///
/// A call made in a [turn] is the agent's, an admin's own chat turn included, because the agent writes the feedback
/// text: surface is the turn's channel type, else `mcp`, and id the turn's sender, else [authorityId]. A call made
/// outside any turn is the MCP client [authorityId] names.
ReviewResolver toolReviewResolver({required TurnProvenance? turn, required String authorityId}) => turn == null
    ? ReviewResolver(kind: ReviewResolverKind.mcp, surface: 'mcp', id: authorityId)
    : ReviewResolver(
        kind: ReviewResolverKind.agent,
        surface: turn.channelType ?? 'mcp',
        id: turn.senderId ?? authorityId,
      );
