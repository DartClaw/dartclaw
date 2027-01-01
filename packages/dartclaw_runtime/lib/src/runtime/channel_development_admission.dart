import 'package:dartclaw_core/dartclaw_core.dart' show GroupEntry, RunOrigin;

import '../container/security_profile.dart';
import 'channel_agent_binding.dart';

/// ADR-071 admission over the current row. The resolver still owns placement.
final class ChannelDevelopmentAdmission {
  const new(this._currentWorkRow);

  final GroupEntry? Function(RunOrigin origin) _currentWorkRow;

  static const useIsolatedChat =
      'Channel chat requires development: true on its allowlist row or a bound agent using the restricted container profile.';

  static const approvalChoice =
      'Development access lets the contact chat and start work on the host; '
      'without it, or a restricted agent bound to their allowlist row, they cannot chat.';

  static const approvedWithoutDevelopment =
      'This contact cannot chat until their allowlist row has development: true or a bound agent using the '
      'restricted container profile.';

  static const addedRowHint =
      'An entry added here is let in but cannot chat until its row in dartclaw.yaml has development: true or a bound '
      'restricted agent.';

  static bool allowsChat(GroupEntry? row, ChannelAgentBinding? binding) =>
      _granted(row) ||
      (binding?.policy.isContainer == true && binding?.policy.containerProfile == SecurityProfile.restricted.id);

  String? workRefusal(RunOrigin origin) {
    if (origin.surface == RunOrigin.unknown.surface) {
      return 'Work origin is unverified. Start new work from an authorized surface.';
    }
    if (!origin.isChannelOrigin) return null;
    try {
      if (_granted(_currentWorkRow(origin))) return null;
    } on FormatException {
      return 'Stored channel route is invalid. Start new work from an authorized surface.';
    } on ArgumentError {
      return 'Stored channel route is invalid. Start new work from an authorized surface.';
    }
    const requirement =
        'Channel work requires a current development: true grant on its original allowlist row and binding.';
    return origin.workBindingProof == null ? '$requirement Start new work from an authorized surface.' : requirement;
  }

  static bool _granted(GroupEntry? row) => row?.development == true;
}
