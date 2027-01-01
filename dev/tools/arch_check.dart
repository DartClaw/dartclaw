import 'dart:io';

import 'loc_target.dart';

// Historical rebaseline notes below describe the old slack ratchet. Since
// 2026-09-29, recorded package LOC values are targets; only growth of at least
// 10% above a target fails. Shrinkage does not require a target change.

// Re-baselined 2026-08-22 against the finished 0.25 tree, measured with
// _countDartLoc and no other filter. Each entry is `min(previous ceiling,
// _maxCeilingFor(measured))`: a ceiling never rises, and one that the new band
// no longer permits comes down to what it does.
//
// Eleven of the thirteen are unchanged, because the milestone's `lib/`
// deletions had already landed when these were first recorded and the suite
// reduction that followed touched no `lib/` file. The two that move are the
// two the flat band had left unratcheted:
//   dartclaw         245 -> 60   (measured 45; 245 permitted a shrink to zero)
//   dartclaw_client  669 -> 625  (measured 469)
//
// Subsequent ratchets on 2026-08-23:
//   dartclaw          60 -> 58     (measured 44)
//   dartclaw_runtime  66040 -> 63167 (measured 62767)
//
// Reviewed exception on 2026-08-25:
//   dartclaw_runtime  63167 -> 64225 (measured 63825 after C2 removed 381
//   behavior-preserving lines; the remaining server-rendered web growth was
//   accepted rather than hidden in templates or compressed for the counter)
//
// Subsequent ratchet on 2026-08-25:
//   dartclaw_runtime  64225 -> 64014 (measured 63614)
//   dartclaw_core     25619 -> 25389 (measured 24989) -> 25378 (measured 24978)
//   dartclaw_runtime  64014 -> 63956 (measured 63556)
//
// Reviewed topology rebaseline on 2026-08-26:
//   dartclaw_google_chat 5746 -> 6409 (measured 6009 after absorbing its
//   Space Events and OAuth implementation from dartclaw_runtime)
//   dartclaw_runtime     63956 -> 63614 (measured 63214 after the move)
//   dartclaw_runtime     63614 -> 63603 (measured 63203 after relocating the
//   WhatsApp JID helper to its channel owner)
//
// Subsequent ratchet on 2026-08-27:
//   dartclaw_cli      10852 -> 10847 (measured 10447 after CredentialPreflight
//   moved to dartclaw_runtime, which the runtime's own band already absorbs)
//
// Reviewed necessity, 2026-08-27 (ADR-033; maintainer-accepted):
//   dartclaw_runtime  63603 -> 64058 (measured 63658). The T1 tail's two boot
//   defects and the posture fixes that followed add a net 58 lines to this
//   package. Safe reduction was exhausted first — both new doc blocks trimmed
//   three times, and the `require*` accessors moved out of service_wiring.dart
//   into its result part, which the 1500-line file ceiling forced anyway.
//   Nothing further came out without deleting a fix.
//
// Reviewed margin rebaseline, 2026-09-01 (owner decision, DECISIONS.md § Still
// Current): _locHeadroom 400 -> 1500 and every ceiling re-cut to
// _maxCeilingFor(measured) on the tree that merged 0.24.3. Four packages were
// over their ceiling (core 26240 > 25378, kernel 18420 > 17962, workflow
// 24132 > 24130, cli 11219 > 10847) and the 400 band had a ceiling raise
// every few days; the ratchet keeps its shape, the slack it tolerates is wider.
// Measured: dartclaw 44, acp 2735, bridge 696, cli 11219, client 469,
// core 26240, google_chat 6009, kernel 18420, runtime 63856, signal 1347,
// testing 2988, whatsapp 888, workflow 24132.
//
// Subsequent ratchet on 2026-09-05:
//   dartclaw_core 27740 -> 27705 (measured 26205 after the one-shot HTTP seam
//   moved down to dartclaw_kernel, which the kernel's own band absorbs)
//
// Reviewed necessity, 2026-09-06 (ADR-033):
//   dartclaw_runtime  65356 -> 65700 (measured 65676). The operator approval
//   gate for `schedule_upsert` adds one pending-change store, the seam's
//   park/approve/reject, a page fragment with two routes and their wiring —
//   a net 407 lines over a tree the shell-job kind had already brought to 87
//   lines under the ceiling. The gate is one authority with no duplicated
//   validator, so nothing came out without dropping a required arm.
//
// Reviewed necessity, 2026-09-06 (ADR-033):
//   dartclaw_runtime  65700 -> 67371 (measured 65871; re-cut to
//   _maxCeilingFor(measured) on the finished tree). The channel agent binding
//   adds the bound dispatch branch and its binder (channel_agent_binding.dart),
//   the SOUL stand-in variant on BehaviorFileService, the load-time refusal of
//   an undeclared agent, row-preserving allowlist reads and writes, and the
//   worker-lane reservation for a bound channel turn — a net 171 lines over a
//   tree the approval gate had left 24 lines under the ceiling. The binder
//   consumes the one policy resolver and the one row lookup rather than copying
//   either, and what the story retired (the group id decoded back out of a
//   session key, the hand-rolled config-change row extraction) already came out.
//
// Reviewed necessity, 2026-09-08 (ADR-045):
//   dartclaw_core 27943 -> 29759 (measured 28475). The PostgreSQL implementation
//   adds the bounded pool backend, dispatch classifier and exact schema gate.
// Reviewed necessity, 2026-09-09 (ADR-045):
//   dartclaw_core 29759 -> 29862 (measured 29862, no headroom). Serving ownership
//   adds the private recovery guard and read-only inactive-store probe.
// Reviewed necessity, 2026-09-09 (ADR-045):
//   dartclaw_core 29862 -> 30314 (measured 30314, no headroom). Conversation
//   indexing adds its projection, lifecycle observers and search service.
// Reviewed necessity, 2026-09-09 (ADR-050):
//   dartclaw_core 30314 -> 30428 (measured 30428, no headroom). Persisted chunk
//   ordinals and deterministic canonical Markdown chunking complete the shared
//   lexical identity contract.
// Reviewed necessity, 2026-09-09 (ADR-050):
//   dartclaw_search 682 -> 1456 (measured 1456, no headroom). Providers and authenticated weighted
//   fusion and source-rechecked vector synchronization complete the search-contract surface.
// Search contract correction, 2026-09-09 (ADR-050): removal of the production
// judgment reduces runtime to 67166 and search to 1496. Ratchet their ceilings
// down to _maxCeilingFor; retain shared schema decoding and tool enforcement.
// 2026-09-10: shared endpoint validation reduces search to 1490 lines; ratchet to 1986.
//
// Milestone rebaseline, 2026-09-19 (0.27):
//   dartclaw_core    31254 -> 34710 (measured 33210)
//   dartclaw_runtime 68649 -> 75596 (measured 74096)
//   The milestone's backend scope (FR1-FR9: agent workspaces, scoped workspace
//   memory, effective session context, the submission/queue/steer loop, durable
//   display records, branch recovery, inbox and attention, conversation search
//   and human commands, temporary conversations and export) landed against
//   ceilings last cut before it opened. Both are cut to _maxCeilingFor(measured),
//   so neither banks headroom beyond the band.
// 2026-09-25 (0.27): ratchet core 34710 -> 32367 (measured 30867) after
// PostgreSQL-only storage; rebaseline CLI 12719 -> 14480 (measured 12980) on
// the joined milestone tree. Both ceilings equal _maxCeilingFor(measured).
// Reviewed necessity, 2026-09-26 (ADR-033): runtime 75596 -> 77328
// (measured 75828 after S13 general/project context). The context authority,
// API and projection growth remains after reducing oversized service and test files.
// Package admission, 2026-10-06 (ADR-056 amendment, 0.28): dartclaw_slack 1257
// (measured). The adapter, Web API client, Socket Mode client and envelope
// dispatch are the whole package; later Slack stories raise it with their own
// reviewed-necessity line. The shared thread seam added to core, kernel and
// runtime stays inside their bands.
// Reviewed necessity, 2026-10-06 (0.28 streaming and inbound files): dartclaw_slack 1257 -> 2073 (measured 2073).
// The per-turn feedback strategy (status and streamed reply with its failure fallbacks), the bounded file
// download in the Web API client and the file intake each own behaviour the adapter did not have.
// Threaded notifications, 2026-10-06: dartclaw_slack 2073 -> 2223 (measured 2223). Necessity: the one
// implementation of the thread-notification capability for Slack (the conversation-qualified thread identity,
// Block Kit rendering with escaping, and the two thread sends with participation).
// Reviewed necessity, 2026-10-07 (0.28 Events API): dartclaw_slack 2223 -> 2602 (measured 2602 on the merged
// tree). The signed Events API handler, the health reporter and the events-mode channel are the second
// transport behind the one envelope dispatch; the shared webhook helpers moved into core and shrank runtime
// and Google Chat.
// Reviewed necessity, 2026-10-07 (0.28 run approvals), targets re-measured on the finished tree: core 32367 -> 32588,
// runtime 77328 -> 78856, slack 2602 -> 2832, workflow 25631 -> 26416. Core carries the click port, action IDs and
// the capability edit; workflow the one interaction record and the serialized, typed resolution that replaced two
// unguarded resume and cancel paths; runtime the single admin gate and audit writer (WorkflowRunControl), three
// tools and the subscriber's post edit; slack the block-action handler and the block-bearing edit. Each has one
// owner, and the adapters and tools hold no admin check or resume call of their own.
// Reviewed necessity, 2026-10-07 (0.28 request changes), targets re-measured on the finished tree: core 32588 -> 32652,
// runtime 78856 -> 79050, slack 2832 -> 3077, workflow 26416 -> 26799. Core carries the two new port actions, their
// refusals and the event's round fields; workflow the typed `revise`/`maxRevisions` step keys, the owner's third
// resolution (one derivation of whether it is open, one persisted update), the executor re-entry and the validator
// rules; runtime the control's third action and check, one route, one tool and the subscriber's third action and
// edit; slack the modal and the acknowledgement body both transports send. Each has one owner: adapters and tools
// hold no admin check or owner call of their own.
// Reviewed necessity, 2026-11-26 (Slack history feed): dartclaw_slack 3077 -> 3451 (measured 3451).
// History and replies reuse the Web API client. The feed owns cursor ordering,
// label resolution and bounded append drop publication without a new dependency.
// Reviewed necessity, 2026-12-09 (0.30 reconciliation): dartclaw_runtime 79050 -> 87070 (measured 87070).
// The runtime owns the unified run list and metrics from 0.29 and the knowledge read authority,
// evidence research and labelled Knowledge Hub from 0.30.
// Maintainer-approved 0.33 target after simplification: dartclaw_core 32652 -> 36378 (measured 36378).
// The 463 lines above the 35915-line baseline bind SQL to the writer, validate the restored installation,
// and commit originals, turn links and lexical entries together. ADR-033's 10% margin still applies.
// Maintainer-approved 0.33 channel target after simplification: dartclaw_core 36378 -> 40165 (measured 40165).
// The 346 lines above the 39819-line baseline commit native event identities with their turns, restore held
// originals and fence each native send with its own receipt. ADR-033's 10% margin still applies.
const _libLocCeilings = <String, int>{
  'dartclaw': 58,
  'dartclaw_acp': 3646,
  'dartclaw_bridge': 928,
  'dartclaw_cli': 14480,
  'dartclaw_client': 625,
  'dartclaw_core': 40165,
  'dartclaw_google_chat': 7509,
  'dartclaw_kernel': 21444,
  // Maintainer-approved 0.33 target after simplification: dartclaw_runtime 87070 -> 96300 (measured 96300).
  // The 680 lines above the 95620 baseline let task owners record dispatches, verify file and Git evidence,
  // and settle worker results before channel delivery. ADR-033's 10% margin still applies.
  'dartclaw_runtime': 96300,
  'dartclaw_search': 1979,
  'dartclaw_signal': 1796,
  'dartclaw_slack': 3451,
  'dartclaw_testing': 5026,
  'dartclaw_whatsapp': 1184,
  'dartclaw_workflow': 26799,
};
// Tracks the approved package inventory (ADR-056), including Slack and bridge.
// Update with approved additions; this guards unrecorded packages, not growth.
const _workspacePackageCeiling = 14;

final class _CheckResult {
  final String name;
  final bool passed;
  final String detail;

  const new({required this.name, required this.passed, required this.detail});
}

Future<void> main() async {
  final scriptPath = File.fromUri(Platform.script).resolveSymbolicLinksSync();
  final repoRoot = File(scriptPath).parent.parent.parent.path;
  final results = <_CheckResult>[
    _checkCoreBarrelDoesNotLaunderKernel(repoRoot),
    _checkClaudeProviderOptionOwnership(repoRoot),
    ..._checkLibLocCeilings(repoRoot),
    _checkWorkspacePackageCount(repoRoot),
  ];

  var failures = 0;
  for (final result in results) {
    final status = result.passed ? 'PASS' : 'FAIL';
    stdout.writeln('$status ${result.name}: ${result.detail}');
    if (!result.passed) {
      failures += 1;
    }
  }

  stdout.writeln();
  if (failures == 0) {
    stdout.writeln('PASS summary: ${results.length}/${results.length} checks passed.');
    exitCode = 0;
    return;
  }

  stdout.writeln('FAIL summary: $failures/${results.length} checks failed.');
  exitCode = 1;
}

// Dependency direction itself is governed by the declared tier order in
// dev/config/package_tiers.txt (dev/fitness/test/dependency_direction_test.dart). This
// keeps only the rule that is about a barrel's shape rather than an edge.
_CheckResult _checkCoreBarrelDoesNotLaunderKernel(String repoRoot) {
  // Targeted show-clause re-exports (migration bridges) are fine; an unbounded
  // full-barrel re-export would make every kernel symbol look core-owned.
  final coreBarrel = File('$repoRoot/packages/dartclaw_core/lib/dartclaw_core.dart');
  final launders =
      coreBarrel.existsSync() &&
      RegExp(
        r'''^\s*export\s+['"]package:dartclaw_kernel/dartclaw_kernel\.dart['"]''',
        multiLine: true,
      ).hasMatch(coreBarrel.readAsStringSync());

  return _CheckResult(
    name: 'L1 core barrel does not launder the kernel',
    passed: !launders,
    detail: launders
        ? 'packages/dartclaw_core/lib/dartclaw_core.dart re-exports the whole kernel barrel.'
        : 'dartclaw_core advertises its own surface; kernel symbols are imported from the kernel.',
  );
}

_CheckResult _checkClaudeProviderOptionOwnership(String repoRoot) {
  final violations = <String>[];
  final allowed = {
    'packages/dartclaw_kernel/lib/src/claude_provider_options.dart',
    'packages/dartclaw_kernel/lib/src/config_parser.dart',
  };

  for (final root in ['apps', 'packages']) {
    final dir = Directory('$repoRoot/$root');
    if (!dir.existsSync()) {
      continue;
    }

    for (final file in dir.listSync(recursive: true)) {
      if (file is! File || !file.path.endsWith('.dart')) {
        continue;
      }

      final relativePath = _relativePath(file.path, repoRoot);
      if (allowed.contains(relativePath) || relativePath.contains('/test/')) {
        continue;
      }

      final content = file.readAsStringSync();
      if (RegExp(r'''\[['"]inherit_user_settings['"]\]''').hasMatch(content)) {
        violations.add(relativePath);
      }
    }
  }

  return _CheckResult(
    name: 'L1 Claude provider option ownership',
    passed: violations.isEmpty,
    detail: violations.isEmpty
        ? 'Production inherit_user_settings lookups are centralized in dartclaw_kernel.'
        : 'Found raw inherit_user_settings lookup(s) outside dartclaw_kernel policy helper: ${violations.join(', ')}',
  );
}

List<_CheckResult> _checkLibLocCeilings(String repoRoot) {
  final results = <_CheckResult>[];
  final measured = <String>{};
  for (final member in _workspaceMembers(repoRoot)) {
    final libDir = Directory('${member.path}${Platform.pathSeparator}lib');
    if (!libDir.existsSync()) continue;
    measured.add(member.name);
    final target = _libLocCeilings[member.name];
    if (target == null) {
      results.add(
        _CheckResult(
          name: 'L2 ${member.name} LOC target',
          passed: false,
          detail: 'No target recorded for ${member.name}; add one to _libLocCeilings in dev/tools/arch_check.dart.',
        ),
      );
      continue;
    }
    final loc = _countDartLoc(libDir);
    final path = '${_relativePath(member.path, repoRoot)}/lib';
    if (locExceedsTarget(loc, target)) {
      results.add(
        _CheckResult(
          name: 'L2 ${member.name} LOC target',
          passed: false,
          detail: '$loc lines in $path reaches at least 110% of the $target-line target.',
        ),
      );
    } else {
      results.add(
        _CheckResult(
          name: 'L2 ${member.name} LOC target',
          passed: true,
          detail: '$loc lines in $path (target $target; fails at 110%).',
        ),
      );
    }
  }

  final orphaned = _libLocCeilings.keys.where((name) => !measured.contains(name)).toList()..sort();
  if (orphaned.isNotEmpty) {
    results.add(
      _CheckResult(
        name: 'L2 LOC target coverage',
        passed: false,
        detail: 'Recorded targets for packages with no lib/: ${orphaned.join(', ')}.',
      ),
    );
  }
  return results;
}

// Generated Dart is not source: the embedded-asset libraries are base64 payloads
// whose line count tracks asset bytes (~19K lines at the 0.25 close), so counting
// them would report asset churn as a code delta.
int _countDartLoc(Directory directory) {
  var loc = 0;
  for (final file in directory.listSync(recursive: true)) {
    final normalizedPath = file.path.replaceAll('\\', '/');
    if (file is! File || !normalizedPath.endsWith('.dart') || normalizedPath.contains('/lib/src/generated/')) {
      continue;
    }
    loc += file.readAsLinesSync().length;
  }
  return loc;
}

_CheckResult _checkWorkspacePackageCount(String repoRoot) {
  final packageCount = _packageMembers(repoRoot).length;
  return _CheckResult(
    name: 'L2 workspace package count',
    passed: packageCount <= _workspacePackageCeiling,
    detail: '$packageCount packages under packages/ (threshold <= $_workspacePackageCeiling).',
  );
}

List<_WorkspaceMember> _workspaceMembers(String repoRoot) {
  return [
    ..._packageMembers(repoRoot),
    ...Directory('$repoRoot/apps')
        .listSync()
        .whereType<Directory>()
        .map((dir) => _WorkspaceMember(name: _basename(dir.path), path: dir.path)),
  ];
}

List<_WorkspaceMember> _packageMembers(String repoRoot) {
  return Directory('$repoRoot/packages')
      .listSync()
      .whereType<Directory>()
      .map((dir) => _WorkspaceMember(name: _basename(dir.path), path: dir.path))
      .toList()
    ..sort((a, b) => a.name.compareTo(b.name));
}

String _basename(String path) {
  final normalized = path.replaceAll('\\', '/');
  return normalized.split('/').where((segment) => segment.isNotEmpty).last;
}

String _relativePath(String path, String repoRoot) {
  final normalizedPath = path.replaceAll('\\', '/');
  final normalizedRoot = repoRoot.replaceAll('\\', '/');
  if (normalizedPath.startsWith('$normalizedRoot/')) {
    return normalizedPath.substring(normalizedRoot.length + 1);
  }
  return normalizedPath;
}

final class _WorkspaceMember {
  final String name;
  final String path;

  const new({required this.name, required this.path});
}
