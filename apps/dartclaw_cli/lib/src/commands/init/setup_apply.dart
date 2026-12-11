import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' show secureWriteFileSync;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show ConfigMeta, ConfigWriter;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:path/path.dart' as p;
import 'package:yaml_edit/yaml_edit.dart';

import 'setup_state.dart';

/// Applies a resolved [SetupState] to disk:
/// 1. Writes dartclaw.yaml (creates if absent, non-destructive update if present)
/// 2. Scaffolds workspace directories and default behavior files
/// 3. Seeds ONBOARDING.md sentinel
///
/// All mutations happen atomically at the end (atomic config write via tmp+rename).
/// If [state] is null, no writes are made (dry-run).
class SetupApply {
  /// Leading comment block for a freshly written `dartclaw init --workflow`
  /// config. `YamlEditor` preserves it above the emitted keys.
  static const _workflowConfigBanner =
      '# DartClaw — standalone workflow config (written by `dartclaw init --workflow`).\n'
      '# Minimal subset of the full DartClaw config: no HTTP server, channels, or\n'
      '# container. Runs workflows in-process, no server required:\n'
      '#   dartclaw workflow run --standalone <name>\n'
      '# Drop custom workflow YAMLs in ./.dartclaw/workflows/custom/ to run them by name.\n';

  // Commit the config, project checks, and any custom workflow YAMLs; ignore runtime state
  // (execution checkpoints, sessions, logs, worktrees) and materialized built-in workflows.
  // built-in/ is regenerated on every run and runs/ holds per-run execution
  // state, so both stay ignored even though the surrounding workflows/ tree is
  // allowlisted.
  static const _workflowGitignore =
      '*\n'
      '!.gitignore\n'
      '!dartclaw.yaml\n'
      '!checks/\n'
      '!checks/**\n'
      '!workflows/\n'
      '!workflows/**\n'
      'workflows/**/.DS_Store\n'
      'workflows/built-in/\n'
      'workflows/runs/\n';

  static const canonicalUserSections = [
    'Identity',
    'Goals',
    'Current Challenges',
    'Preferences',
    'Proactivity Level',
    'Not Relevant',
  ];

  /// Applies [state] to disk. Idempotent on re-runs.
  ///
  /// Returns a list of files created or updated.
  ///
  /// [databaseCredential] names the stored runtime connection `init` just
  /// provisioned; it replaces any `database.url` reference.
  static Future<List<String>> apply(SetupState state, {String? databaseCredential}) async {
    final created = <String>[];

    final instanceDir = Directory(state.instanceDir);

    // --- Config file ---
    final configPath = state.configPath;
    final configFile = File(configPath);
    final configExists = configFile.existsSync();

    final String configContent;
    // Header for a freshly created file. Prepended to the serialized YAML rather
    // than seeded into YamlEditor, because the first key-creating edit rewrites
    // the (otherwise comment-only) root and would drop a leading comment.
    final String headerForNewFile;
    if (configExists) {
      // Non-destructive update: load current YAML, apply only our keys.
      configContent = configFile.readAsStringSync();
      headerForNewFile = '';
    } else {
      configContent = '';
      headerForNewFile =
          '# yaml-language-server: \$schema=${ConfigMeta.jsonSchemaUrl(dartclawVersion)}\n'
          '${state.workflowTrack ? _workflowConfigBanner : '# DartClaw configuration\n'}';
      created.add(configPath);
    }

    // Edits go through the kernel's one path-edit seam, but not through
    // `ConfigWriter.updateFields`: that refuses an absent file and always
    // leaves a `.bak`, while init creates the file and leaves no backup.
    final editor = YamlEditor(configContent);
    if (state.workflowTrack) {
      _remove(editor, ['name']);
      _remove(editor, ['port']);
      _remove(editor, ['host']);
      _remove(editor, ['gateway']);
    } else {
      _set(editor, ['name'], state.instanceName);
      _set(editor, ['port'], state.port);
      _set(editor, ['host'], 'localhost');
      _set(editor, ['gateway', 'auth_mode'], state.gatewayAuthMode);
    }
    _set(editor, ['data_dir'], state.workflowTrack ? '.' : state.instanceDir);
    if (databaseCredential != null) {
      _remove(editor, ['database', 'url']);
      _set(editor, ['database', 'credential'], databaseCredential);
    } else if (!configExists && !state.workflowTrack) {
      _set(editor, ['database', 'url'], r'${DARTCLAW_DATABASE_URL}');
    }
    if (!configExists && !state.workflowTrack) {
      _set(editor, ['search', 'backend'], 'lexical');
    }
    _set(editor, ['agent', 'provider'], state.provider);
    if (state.model != null && state.model!.trim().isNotEmpty) {
      _set(editor, ['agent', 'model'], state.model!.trim());
    } else {
      _remove(editor, ['agent', 'model']);
    }
    _set(editor, ['governance', 'turn_limits', 'stall_timeout'], '300s');
    _set(editor, ['governance', 'turn_limits', 'stall_action'], 'cancel');
    _set(editor, ['governance', 'turn_limits', 'turn_timeout'], '1800s');
    final guardProvider = state.contentGuardProvider;
    final implicitExecutable = guardProvider?.implicitExecutable;
    if (guardProvider != null && implicitExecutable != null) {
      // Only the primary agent provider can satisfy a guard reference without an entry.
      _set(editor, ['providers', guardProvider.id, 'executable'], implicitExecutable);
    }
    for (final providerId in const ['claude', 'codex']) {
      final selected = state.providers.contains(providerId);
      if (!selected) {
        // An alias can inherit its family's authentication setting and credential.
        if (providerId == guardProvider?.id || providerId == guardProvider?.family) continue;
        _remove(editor, ['providers', providerId]);
        _remove(editor, ['credentials', _credentialNameFor(providerId)]);
        continue;
      }

      final guardedFamily = providerId == guardProvider?.family ? guardProvider : null;
      if (guardProvider?.retainedExecutables.contains(providerId) != true) {
        _set(editor, ['providers', providerId, 'executable'], defaultProviderExecutable(providerId));
      }

      final authUpdate = guardedFamily?.authUpdate ?? GuardProviderAuthUpdate.methodAndCredential;
      final authMethod = state.providerAuthMethods[providerId];
      if (authUpdate != GuardProviderAuthUpdate.preserve) {
        if (authMethod != null && authMethod.isNotEmpty) {
          _set(editor, ['providers', providerId, 'auth_method'], authMethod);
        } else {
          _remove(editor, ['providers', providerId, 'auth_method']);
        }
      }

      final model = state.providerModels[providerId];
      if (model != null && model.isNotEmpty) {
        _set(editor, ['providers', providerId, 'model'], model);
      } else {
        _remove(editor, ['providers', providerId, 'model']);
      }

      if (authUpdate != GuardProviderAuthUpdate.methodAndCredential) continue;
      if (authMethod == 'env') {
        final envVar = providerId == 'codex' ? 'CODEX_API_KEY' : 'ANTHROPIC_API_KEY';
        _set(editor, ['credentials', _credentialNameFor(providerId), 'api_key'], '\${$envVar}');
      } else {
        _remove(editor, ['credentials', _credentialNameFor(providerId)]);
      }
    }

    if (state.manageAdvancedSettings) {
      if (state.whatsappEnabled) {
        _set(editor, ['channels', 'whatsapp', 'enabled'], true);
        if (state.gowaExecutable != null && state.gowaExecutable!.isNotEmpty) {
          _set(editor, ['channels', 'whatsapp', 'gowa_executable'], state.gowaExecutable!);
        } else {
          _remove(editor, ['channels', 'whatsapp', 'gowa_executable']);
        }
        if (state.gowaPort != null) {
          _set(editor, ['channels', 'whatsapp', 'gowa_port'], state.gowaPort!);
        } else {
          _remove(editor, ['channels', 'whatsapp', 'gowa_port']);
        }
      } else {
        _remove(editor, ['channels', 'whatsapp']);
      }

      if (state.signalEnabled) {
        _set(editor, ['channels', 'signal', 'enabled'], true);
        if (state.signalPhoneNumber != null && state.signalPhoneNumber!.isNotEmpty) {
          _set(editor, ['channels', 'signal', 'phone_number'], state.signalPhoneNumber!);
        } else {
          _remove(editor, ['channels', 'signal', 'phone_number']);
        }
        if (state.signalExecutable != null && state.signalExecutable!.isNotEmpty) {
          _set(editor, ['channels', 'signal', 'executable'], state.signalExecutable!);
        } else {
          _remove(editor, ['channels', 'signal', 'executable']);
        }
      } else {
        _remove(editor, ['channels', 'signal']);
      }

      if (state.googleChatEnabled) {
        _set(editor, ['channels', 'google_chat', 'enabled'], true);
        if (state.googleChatServiceAccount != null && state.googleChatServiceAccount!.isNotEmpty) {
          _set(editor, ['channels', 'google_chat', 'service_account'], state.googleChatServiceAccount!);
        } else {
          _remove(editor, ['channels', 'google_chat', 'service_account']);
        }
        if (state.googleChatAudienceType != null && state.googleChatAudienceType!.isNotEmpty) {
          _set(editor, ['channels', 'google_chat', 'audience', 'type'], state.googleChatAudienceType!);
        } else {
          _remove(editor, ['channels', 'google_chat', 'audience', 'type']);
        }
        if (state.googleChatAudience != null && state.googleChatAudience!.isNotEmpty) {
          _set(editor, ['channels', 'google_chat', 'audience', 'value'], state.googleChatAudience!);
        } else {
          _remove(editor, ['channels', 'google_chat', 'audience', 'value']);
        }
      } else {
        _remove(editor, ['channels', 'google_chat']);
      }

      switch (state.containerEnabled) {
        case true:
          _set(editor, ['container', 'enabled'], true);
          if (state.containerImage != null && state.containerImage!.isNotEmpty) {
            _set(editor, ['container', 'image'], state.containerImage!);
          } else {
            _remove(editor, ['container', 'image']);
          }
        case false:
          _set(editor, ['container', 'enabled'], false);
          _remove(editor, ['container', 'image']);
        // Never asked, so the existing section stands: removing it would
        // switch an operator's `enabled: true` off, as an absent section is `false`.
        case null:
      }
    }
    if (state.contentGuardEnabled case final enabled?) {
      _set(editor, ['guards', 'content', 'enabled'], enabled);
    }
    if (state.contentGuardModel case final model?) {
      _set(editor, ['guards', 'content', 'model'], model);
    }

    // Atomic write: tmp file + rename
    // New files are normalized to block style; existing files keep the surgical
    // editor output so user content and comments survive untouched.
    final body = configExists ? editor.toString() : _blockStyle(editor);
    final prospectiveConfig = '$headerForNewFile$body';
    final parsedConfig = loadDartclawConfig(
      configPath: configPath,
      fileReader: (path) => path == configPath ? prospectiveConfig : null,
      env: Platform.environment,
      resolveStoredCredentials: false,
    );
    for (final definition in parsedConfig.agent.definitions) {
      definition.requireWorkspaceAvailable();
    }
    final workspaceService = WorkspaceService(dataDir: state.instanceDir);
    final managedWorkspaces = [for (final definition in parsedConfig.agent.definitions) ?definition.workspace];
    workspaceService.validateManagedAgents(managedWorkspaces);

    instanceDir.createSync(recursive: true);
    configFile.parent.createSync(recursive: true);
    secureWriteFileSync(configFile, prospectiveConfig);

    if (configExists) {
      created.add('$configPath (updated)');
    }

    if (state.workflowTrack) {
      final gitignore = File(p.join(configFile.parent.path, '.gitignore'));
      if (!gitignore.existsSync()) {
        gitignore.writeAsStringSync(_workflowGitignore);
        created.add(gitignore.path);
      }
      return created;
    }

    await workspaceService.prepareManagedAgents(managedWorkspaces);

    // --- Workspace scaffold ---
    final workspaceDir = p.join(state.instanceDir, 'workspace');
    Directory(workspaceDir).createSync(recursive: true);
    Directory(p.join(state.instanceDir, 'sessions')).createSync(recursive: true);
    Directory(p.join(state.instanceDir, 'logs')).createSync(recursive: true);

    final existingBehaviorFiles = [
      'SOUL.md',
      'USER.md',
    ].map((name) => File(p.join(workspaceDir, name))).any((file) => file.existsSync());

    for (final entry in {
      'SOUL.md': WorkspaceService.defaultSoulMd,
      'AGENTS.md': WorkspaceService.defaultAgentsMd,
      'USER.md': WorkspaceService.defaultUserMd,
      'TOOLS.md': WorkspaceService.defaultToolsMd,
      p.join('wiki', 'README.md'): WorkspaceService.defaultWikiReadmeMd,
    }.entries) {
      final file = File(p.join(workspaceDir, entry.key));
      if (!file.existsSync()) {
        file.parent.createSync(recursive: true);
        file.writeAsStringSync(entry.value);
        created.add(file.path);
      }
    }

    final soulFile = File(p.join(workspaceDir, 'SOUL.md'));
    final soul = soulFile.readAsStringSync();
    final upgradedSoul = _upgradeLegacySoul(soul);
    if (upgradedSoul != soul) {
      soulFile.writeAsStringSync(upgradedSoul);
      created.add('${soulFile.path} (updated)');
    }

    // --- ONBOARDING.md sentinel ---
    final onboardingPath = p.join(workspaceDir, 'ONBOARDING.md');
    final onboardingFile = File(onboardingPath);
    if (!onboardingFile.existsSync()) {
      onboardingFile.writeAsStringSync(_buildOnboarding(state, draftMode: existingBehaviorFiles));
      created.add(onboardingPath);
    } else if (existingBehaviorFiles) {
      final onboarding = onboardingFile.readAsStringSync();
      final upgradedOnboarding = _upgradeGeneratedDirectOnboarding(onboarding);
      if (upgradedOnboarding != onboarding) {
        onboardingFile.writeAsStringSync(upgradedOnboarding);
        created.add('$onboardingPath (updated)');
      }
    }

    return created;
  }

  /// Re-emits a freshly built document in block style.
  ///
  /// The incremental `_set` path creates empty parent maps, which `YamlEditor`
  /// renders in flow style (`{a: {b: 1}}`). Assigning the fully built map at the
  /// root in one shot renders block style instead. Only safe for new files —
  /// it discards comments, so existing files keep the surgical editor output.
  static String _blockStyle(YamlEditor built) {
    final root = built.parseAt([]).value;
    if (root is! Map || root.isEmpty) return built.toString();
    final block = YamlEditor('');
    ConfigWriter.applyEdit(block, const [], root);
    return block.toString();
  }

  static void _set(YamlEditor editor, List<String> path, Object value) => ConfigWriter.applyEdit(editor, path, value);

  static void _remove(YamlEditor editor, List<String> path) => ConfigWriter.applyEdit(editor, path, null);

  /// Re-seeds ONBOARDING.md for a personalization rerun without touching curated behavior files.
  static Future<List<String>> personalize(SetupState state) async {
    final workspaceDir = p.join(state.instanceDir, 'workspace');
    Directory(workspaceDir).createSync(recursive: true);

    final onboardingPath = p.join(workspaceDir, 'ONBOARDING.md');
    File(onboardingPath).writeAsStringSync(_buildOnboarding(state, draftMode: true));
    return [onboardingPath];
  }

  /// Applies accepted USER.md.draft and SOUL.md.draft files.
  static Future<List<String>> applyDrafts(SetupState state, {required bool confirmSoulReplace}) async {
    final workspaceDir = p.join(state.instanceDir, 'workspace');
    final applied = <String>[];

    final soulPath = p.join(workspaceDir, 'SOUL.md');
    final soulDraftPath = '$soulPath.draft';
    final soulDraft = File(soulDraftPath);

    final userPath = p.join(workspaceDir, 'USER.md');
    final userDraftPath = '$userPath.draft';
    final userDraft = File(userDraftPath);
    if (userDraft.existsSync()) {
      final userFile = File(userPath);
      final existing = userFile.existsSync() ? userFile.readAsStringSync() : WorkspaceService.defaultUserMd;
      final draft = userDraft.readAsStringSync();
      userFile.writeAsStringSync(_mergeUserSections(existing, draft));
      userDraft.deleteSync();
      applied.add(userPath);
    }

    if (soulDraft.existsSync() && confirmSoulReplace) {
      File(soulPath).writeAsStringSync(soulDraft.readAsStringSync());
      soulDraft.deleteSync();
      applied.add(soulPath);
    }

    return applied;
  }

  static String _mergeUserSections(String existing, String draft) {
    var merged = existing;
    for (final section in canonicalUserSections) {
      final draftSection = _extractSection(draft, section);
      if (draftSection == null || draftSection.trim().isEmpty) continue;
      merged = _replaceOrAppendSection(merged, section, draftSection.trimRight());
    }
    return merged.endsWith('\n') ? merged : '$merged\n';
  }

  static String? _extractSection(String content, String section) {
    final ranges = _sectionRanges(content);
    final range = ranges[section];
    if (range == null) return null;
    return content.substring(range.start, range.end).trim();
  }

  static String _replaceOrAppendSection(String content, String section, String body) {
    final replacement = '## $section\n\n$body\n';
    final ranges = _sectionRanges(content);
    final range = ranges[section];
    if (range != null) {
      // Preserve user-added content that trails the section body but has no heading to act as a boundary.
      // Sub-heading boundaries are already handled: _sectionRanges stops at the next heading, so content
      // from range.end onwards is automatically preserved by replaceRange. The gap only occurs when the
      // section is the last ## heading (range.end == content.length) and trailing content is plain text.
      final userTail = _trailingUserContent(content, range);
      return content.replaceRange(range.headingStart, range.end, '$replacement$userTail');
    }
    final separator = content.trimRight().isEmpty ? '' : '\n\n';
    return '${content.trimRight()}$separator$replacement';
  }

  // Returns any trailing plain-text content within a section range that should be preserved when
  // replacing the section body. Only applies to the last ## section (range.end == content.length),
  // since for earlier sections the next heading already bounds the replacement range. Trailing content
  // is detected as non-blank paragraphs appearing after the section's first body paragraph.
  static String _trailingUserContent(String content, ({int headingStart, int start, int end}) range) {
    if (range.end < content.length) return '';
    final sectionBody = content.substring(range.start, range.end);
    final trimmed = sectionBody.trimLeft();
    if (trimmed.isEmpty) return '';
    // Find the end of the first paragraph (first \n\n after actual content begins).
    final contentStart = sectionBody.length - trimmed.length;
    final firstParaBreak = sectionBody.indexOf('\n\n', contentStart);
    if (firstParaBreak < 0) return '';
    final tail = sectionBody.substring(firstParaBreak).trimLeft();
    // Only preserve if tail is non-empty plain text (not another heading — those are handled separately).
    if (tail.isEmpty || RegExp(r'^#{1,6}\s').hasMatch(tail)) return '';
    return '\n$tail';
  }

  static Map<String, ({int headingStart, int start, int end})> _sectionRanges(String content) {
    final headings = RegExp(r'^(#{1,6})\s+(.+?)\s*$', multiLine: true).allMatches(content).toList(growable: false);
    final ranges = <String, ({int headingStart, int start, int end})>{};
    for (var i = 0; i < headings.length; i++) {
      final match = headings[i];
      if (match.group(1) != '##') continue;
      final title = match.group(2);
      if (title == null) continue;
      ranges[title] = (
        headingStart: match.start,
        start: match.end,
        end: i + 1 < headings.length ? headings[i + 1].start : content.length,
      );
    }
    return ranges;
  }

  static String _credentialNameFor(String providerId) {
    return switch (providerId) {
      'codex' => 'openai',
      _ => 'anthropic',
    };
  }

  static String _upgradeLegacySoul(String soul) => soul.replaceFirst(
    'During first-run onboarding you may write this file directly; during\n'
        'reruns, propose changes in SOUL.md.draft and wait for the user to apply them.',
    'When ONBOARDING.md is active, follow its Draft mode for SOUL.md updates. Otherwise, propose changes in\n'
        'SOUL.md.draft and wait for the user to apply them.',
  );

  static const _draftModeInstruction =
      '- Draft mode: write USER.md.draft and SOUL.md.draft instead of overwriting curated files';
  static const _draftStepSixInstruction =
      '6. Read existing USER.md and SOUL.md first, then write USER.md.draft and SOUL.md.draft for review.';
  static const _legacyDirectStepSixInstructions = [
    '6. On first run, write USER.md and SOUL.md directly. On reruns, read existing USER.md\n'
        '   and SOUL.md first, then write USER.md.draft and SOUL.md.draft for review.',
    '6. If Draft mode is enabled, read USER.md and SOUL.md first, then write USER.md.draft\n'
        '   and SOUL.md.draft for review. Otherwise, write USER.md and SOUL.md directly.',
    '6. Write USER.md and SOUL.md directly.',
  ];

  static String _upgradeGeneratedDirectOnboarding(String onboarding) {
    if (!onboarding.startsWith('# DartClaw Onboarding\n<!--') ||
        !onboarding.contains("This file is a sentinel for DartClaw's conversational bootstrapping")) {
      return onboarding;
    }

    const generatedEnd = '10. When onboarding is complete, call onboarding_complete.\n';
    final generatedEndIndex = onboarding.indexOf(generatedEnd);
    if (generatedEndIndex < 0) return onboarding;
    final customContentStart = generatedEndIndex + generatedEnd.length;
    final generated = onboarding.substring(0, customContentStart);
    final custom = onboarding.substring(customContentStart);

    var upgraded = generated
        .replaceFirst('- Rerun: false', '- Rerun: true')
        .replaceFirst('- Draft mode: first-run files may be updated directly', _draftModeInstruction);
    for (final legacyInstruction in _legacyDirectStepSixInstructions) {
      upgraded = upgraded.replaceFirst(legacyInstruction, _draftStepSixInstruction);
    }
    return '$upgraded$custom';
  }

  static String _buildOnboarding(SetupState state, {bool draftMode = false}) {
    final buffer = StringBuffer();
    buffer.writeln('# DartClaw Onboarding');
    buffer.writeln('<!--');
    buffer.writeln('  This file is a sentinel for DartClaw\'s conversational bootstrapping (0.17+).');
    buffer.writeln('  When you start a conversation, the agent will use this file to introduce');
    buffer.writeln('  itself and collaboratively set up your behavior files (SOUL.md, USER.md).');
    buffer.writeln('  This file will be deleted when onboarding completes.');
    buffer.writeln('  Do not edit manually — to re-trigger, run: dartclaw init --personalize');
    buffer.writeln('-->');
    buffer.writeln();
    buffer.writeln('## Setup Context');
    buffer.writeln('- Instance name: ${state.instanceName}');
    buffer.writeln('- Provider: ${state.provider}');
    buffer.writeln('- Port: ${state.port}');
    if (draftMode) {
      buffer.writeln('- Rerun: true');
      buffer.writeln(_draftModeInstruction);
    } else {
      buffer.writeln('- Rerun: false');
      buffer.writeln('- Draft mode: first-run files may be updated directly');
    }
    buffer.writeln();
    buffer.writeln('## Instructions for the Agent');
    buffer.writeln();
    buffer.writeln('When you see this file in your workspace, you are running in a newly');
    buffer.writeln('set-up DartClaw instance. On the user\'s first message:');
    buffer.writeln();
    buffer.writeln('1. Greet the user warmly and acknowledge this is a fresh setup.');
    buffer.writeln('2. If the user has a task, address it first, then offer to do onboarding.');
    buffer.writeln('3. Ask only for information the user is willing to provide. Do not invent missing personal data.');
    buffer.writeln('4. Populate USER.md using exactly these sections:');
    buffer.writeln('   Identity, Goals, Current Challenges, Preferences, Proactivity Level, Not Relevant.');
    buffer.writeln('5. Collaboratively decide on durable behavior and proactivity guidance for SOUL.md.');
    if (draftMode) {
      buffer.writeln(_draftStepSixInstruction);
    } else {
      buffer.writeln('6. Write USER.md and SOUL.md directly.');
    }
    buffer.writeln('7. USER.md.draft should only update answered sections; leave unsupplied sections as');
    buffer.writeln('   placeholders or preserve prior content.');
    buffer.writeln('8. If the user says "skip" or "later", acknowledge the deferral and explain the rerun path:');
    buffer.writeln('   dartclaw init --personalize.');
    buffer.writeln('9. Drafts can be applied with dartclaw init --apply-drafts.');
    buffer.writeln('10. When onboarding is complete, call onboarding_complete.');
    return buffer.toString();
  }
}
