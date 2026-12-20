import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart'
    show AllowlistKind, AllowlistRowRef, ChannelDmRoute, GroupEntry, SessionService, TurnProvenance;

import '../behavior/behavior_file_service.dart';
import '../container/security_profile.dart';
import '../execution_policy_resolver.dart';
import '../turn_manager.dart';
import 'harness_wiring.dart';
import 'provider_resolution.dart';

/// Resolves the route evidence a shared or per-contact DM key cannot supply.
ChannelDmRoute? collapsedDmRoute(String sessionKey, AllowlistRowRef? row, String? recipientId) {
  if (row == null || row.kind != AllowlistKind.dm || recipientId == null || recipientId.isEmpty) return null;
  final key = SessionKey.parse(sessionKey);
  return key.scope == 'dm' && key.channelRoute?.channelType == null ? (row: row, recipientId: recipientId) : null;
}

Future<Session> getOrCreateChannelSession(
  SessionService sessions,
  String sessionKey,
  ChannelAgentBinding? binding, {
  required ChannelDmRoute? dmRoute,
}) => dmRoute == null
    ? sessions.getOrCreateByKey(
        sessionKey,
        type: SessionType.channel,
        provider: binding?.providerId,
        securityProfile: binding?.policy.containerProfile,
        executionMode: binding?.policy.mode,
        workspace: binding?.definition.workspace,
      )
    : sessions.getOrCreateCollapsedDm(
        sessionKey,
        route: dmRoute,
        provider: binding?.providerId,
        securityProfile: binding?.policy.containerProfile,
        executionMode: binding?.policy.mode,
        workspace: binding?.definition.workspace,
      );

/// What a channel conversation bound to a logical agent runs as.
final class ChannelAgentBinding {
  const new({required this.definition, required this.providerId, required this.policy, required this.behavior});

  final AgentDefinition definition;

  /// The agent's provider, normalized; the deployment default when it names none.
  final String providerId;

  /// The execution policy the session is pinned with.
  final ExecutionPolicy policy;

  /// The behavior composed from this agent's pinned workspace. An absent
  /// workspace reads no owner files; an explicit prompt is appended after the
  /// workspace files, and is the whole persona under the restricted profile.
  final BehaviorFileService behavior;

  PromptScope get promptScope =>
      policy.containerProfile == SecurityProfile.restricted.id ? PromptScope.restricted : PromptScope.task;

  Future<String> startTurn(
    TurnManager turns,
    String sessionId,
    List<Map<String, dynamic>> messages, {
    required String source,
    required TurnProvenance provenance,
    String? model,
    String? effort,
    TurnOrigin? origin,
  }) async {
    final turnId = await reserveTurn(
      turns,
      sessionId,
      provenance: provenance,
      model: model,
      effort: effort,
      origin: origin,
    );
    return executeReservedTurn(turns, sessionId, turnId, messages, source: source, agentName: definition.id);
  }

  Future<String> reserveTurn(
    TurnManager turns,
    String sessionId, {
    required TurnProvenance provenance,
    String? model,
    String? effort,
    TurnOrigin? origin,
  }) => turns.reserveTurn(
    sessionId,
    agentName: definition.id,
    model: model ?? _nonBlank(definition.model),
    effort: effort ?? _nonBlank(definition.effort),
    isHumanInput: true,
    behaviorOverride: behavior,
    promptScope: promptScope,
    origin: origin,
    provenance: provenance,
  );
}

/// Resolves an allowlist row's `agent` to its [ChannelAgentBinding] through the
/// one [ExecutionPolicyResolver], mirroring the logical-agent dispatch.
final class ChannelAgentBinder {
  new({
    required Map<String, AgentDefinition> agents,
    required ExecutionPolicyResolver policyResolver,
    required String defaultProviderId,
    required BehaviorFileService behavior,
    BehaviorFileService Function(String agentId, PromptScope scope)? behaviorSnapshot,
  }) : _agents = agents,
       _policyResolver = policyResolver,
       _defaultProviderId = defaultProviderId,
       _behavior = behavior,
       _behaviorSnapshot = behaviorSnapshot;

  /// The binder over [harness]'s one policy resolver, agent definitions,
  /// default provider and primary behaviour service.
  factory forHarness(HarnessWiring harness) => ChannelAgentBinder(
    agents: harness.agentMap,
    policyResolver: harness.policyResolver,
    defaultProviderId: harness.defaultProviderId,
    behavior: harness.behavior,
    behaviorSnapshot: harness.agentWorkerBehavior,
  );

  final Map<String, AgentDefinition> _agents;
  final ExecutionPolicyResolver _policyResolver;
  final String _defaultProviderId;
  final BehaviorFileService _behavior;
  final BehaviorFileService Function(String agentId, PromptScope scope)? _behaviorSnapshot;

  /// Identifies the effective channel execution binding without persisting a workspace path in work origins.
  String workBindingProof(ChannelAgentBinding? binding) {
    final provider = binding?.providerId ?? _defaultProviderId;
    final policy = binding?.policy ?? _policyResolver.resolveForPrimary(providerId: provider);
    final workspace = binding?.definition.workspace;
    return sha256
        .convert(
          utf8.encode(
            jsonEncode([
              'channel-work-binding-v1',
              binding?.definition.id ?? 'main',
              provider,
              policy.mode.name,
              policy.containerProfile,
              workspace?.agentId,
              binding == null ? _behavior.workspaceDir : workspace?.directory,
            ]),
          ),
        )
        .toString();
  }

  /// The binding for [row], or null for a plain row or one without `agent`.
  ///
  /// Throws [StateError] for an undeclared agent; config load refuses such a
  /// row, so reaching this is a wiring defect, never a routing fallback.
  ChannelAgentBinding? bind(GroupEntry? row) {
    final name = row?.agent;
    if (name == null) return null;
    final definition = _agents[name] ?? (throw StateError('Allowlist row "${row!.id}" binds undeclared agent "$name"'));
    definition.requireWorkspaceAvailable();
    final providerId = logicalAgentProviderId(definition, _defaultProviderId);
    final policy = _policyResolver.resolveForAgent(definition, providerId: providerId);
    final scope = policy.containerProfile == SecurityProfile.restricted.id ? PromptScope.restricted : PromptScope.task;
    final behavior = _behaviorSnapshot?.call(definition.id, scope) ?? _behavior.forAgentDefinition(definition);
    return ChannelAgentBinding(definition: definition, providerId: providerId, policy: policy, behavior: behavior);
  }
}

String? _nonBlank(String? value) {
  final trimmed = value?.trim();
  return trimmed == null || trimmed.isEmpty ? null : trimmed;
}
