import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_cli/src/commands/workflow/workflow_cleanup_skills_command.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

const _excludeLines = ['/.claude/skills/dartclaw-*', '/.agents/skills/dartclaw-*'];
const _managedMarker = '.dartclaw-managed';

void main() {
  group('WorkflowCleanupSkillsCommand', () {
    late Directory tempDir;
    late Directory dataDir;
    late Directory projectDir;
    late List<String> output;
    late int? exitCode;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('workflow_cleanup_skills_command_test_');
      dataDir = Directory(p.join(tempDir.path, 'data'))..createSync();
      projectDir = Directory(p.join(tempDir.path, 'project'))..createSync();
      output = [];
      exitCode = null;
    });

    tearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    DartclawConfig config({bool withProject = false, String? agentWorkspace}) => DartclawConfig(
      server: ServerConfig(dataDir: dataDir.path),
      projects: withProject
          ? ProjectConfig(
              definitions: {'alpha': ProjectDefinition(id: 'alpha', localPath: projectDir.path, branch: 'main')},
            )
          : const ProjectConfig(),
      agent: AgentConfig(
        definitions: [
          if (agentWorkspace != null)
            AgentDefinition(
              id: 'scribe',
              description: 'Writes notes',
              prompt: '',
              workspace: AgentWorkspace(agentId: 'scribe', directory: agentWorkspace),
            ),
        ],
      ),
    );

    Future<void> cleanup(DartclawConfig config, {List<String> args = const [], String? currentDirectory}) {
      final command = WorkflowCleanupSkillsCommand(
        config: config,
        writeLine: output.add,
        exitFn: (code) => exitCode = code,
        currentDirectory: currentDirectory ?? p.join(tempDir.path, 'no-such-cwd'),
      );
      return (CommandRunner<void>('dartclaw', 'test')..addCommand(command)).run(['cleanup-skills', ...args]);
    }

    test(
      "removes earlier versions' skill copies from the data directory and the project, keeping user skills",
      () async {
        final dataCopies = [
          for (final root in ['.claude', '.agents'])
            _seedSkill(p.join(dataDir.path, root, 'skills', 'dartclaw-merge-resolve')),
        ];
        final markers = [
          File(p.join(dataDir.path, '.dartclaw-native-skills')),
          File(p.join(dataDir.path, '.agents', 'skills', '.dartclaw-native-skills')),
        ];
        for (final marker in markers) {
          marker.writeAsStringSync('dartclaw-merge-resolve\n');
        }
        final dataUserSkill = _seedSkill(p.join(dataDir.path, '.claude', 'skills', 'my-skill'));
        final agentWorkspace = p.join(dataDir.path, 'agents', 'scribe', 'workspace');
        final agentLink = _link(
          p.join(agentWorkspace, '.claude', 'skills', 'dartclaw-merge-resolve'),
          to: dataCopies[0].path,
        );

        _gitInit(projectDir.path);
        final projectSkills = p.join(projectDir.path, '.claude', 'skills');
        final projectLink = _link(p.join(projectSkills, 'dartclaw-merge-resolve'), to: dataCopies[0].path);
        final managedCopy = _seedSkill(
          p.join(projectDir.path, '.agents', 'skills', 'dartclaw-merge-resolve'),
          managed: true,
        );
        final custom = _seedSkill(p.join(projectSkills, 'dartclaw-custom'));
        final projectUserSkill = _seedSkill(p.join(projectSkills, 'my-skill'));
        final exclude = File(p.join(projectDir.path, '.git', 'info', 'exclude'))
          ..writeAsStringSync('operator-owned\n${_excludeLines.join('\n')}\n');

        await cleanup(config(withProject: true, agentWorkspace: agentWorkspace));

        for (final removed in [...dataCopies, ...markers, agentLink, projectLink, managedCopy]) {
          expect(FileSystemEntity.typeSync(removed.path, followLinks: false), FileSystemEntityType.notFound);
        }
        for (final kept in [dataUserSkill, custom, projectUserSkill]) {
          expect(File(p.join(kept.path, 'SKILL.md')).existsSync(), isTrue, reason: kept.path);
        }
        expect(exclude.readAsStringSync(), 'operator-owned\n');
        expect(output, contains('Cleaned workflow skill copies: ${dataDir.path}'));
        expect(output, contains('Cleaned workflow skill links: ${projectDir.path}'));
        expect(output, contains('Cleaned workflow skill links: $agentWorkspace'));
        expect(exitCode, 0);
      },
    );

    test('with nothing left to remove changes nothing and succeeds', () async {
      _seedSkill(p.join(dataDir.path, '.claude', 'skills', 'my-skill'));
      _gitInit(projectDir.path);
      final userSkill = _seedSkill(p.join(projectDir.path, '.claude', 'skills', 'my-skill'));
      _link(p.join(projectDir.path, '.agents', 'skills', 'my-skill'), to: userSkill.path);
      File(p.join(projectDir.path, '.git', 'info', 'exclude'))
        ..writeAsStringSync('# mine\n\noperator-owned')
        ..setLastModifiedSync(DateTime.utc(2020));
      final before = [_snapshot(dataDir), _snapshot(projectDir)];

      await cleanup(config(withProject: true));

      expect([_snapshot(dataDir), _snapshot(projectDir)], before);
      expect(output, contains('Checked, nothing removed: ${dataDir.path}'));
      expect(output, contains('Checked, nothing removed: ${projectDir.path}'));
      expect(exitCode, 0);
    });

    test('keeps every other byte of the exclude file', () async {
      _gitInit(projectDir.path);
      final exclude = File(p.join(projectDir.path, '.git', 'info', 'exclude'));
      final kept = [...latin1.encode('# caf\u00e9\r\n\n\n  build/\n'), ...utf8.encode('# café\n\ntail\n')];
      exclude.writeAsBytesSync([
        ...kept,
        ...utf8.encode('${_excludeLines.join('\n')}\n.claude/agents/dartclaw-*.md\n.codex/agents/dartclaw-*.toml'),
      ]);

      await cleanup(config(withProject: true));

      expect(exclude.readAsBytesSync(), kept);
    });

    test('never deletes through a link in the data directory', () async {
      final shared = Directory(p.join(tempDir.path, 'shared-skills'));
      final outside = _seedSkill(p.join(shared.path, 'dartclaw-mine'));
      _link(p.join(dataDir.path, '.claude', 'skills'), to: shared.path);
      final linkedSkill = _link(p.join(dataDir.path, '.agents', 'skills', 'dartclaw-linked'), to: outside.path);
      final copy = _seedSkill(p.join(dataDir.path, '.agents', 'skills', 'dartclaw-merge-resolve'));
      _link(p.join(copy.path, 'references'), to: outside.path);

      await cleanup(config(withProject: true));

      expect(copy.existsSync(), isFalse);
      expect(linkedSkill.existsSync(), isTrue);
      expect(File(p.join(outside.path, 'SKILL.md')).existsSync(), isTrue);
    });

    test('cleans a current directory that is also the data directory by both rules', () async {
      final copy = _seedSkill(p.join(dataDir.path, '.claude', 'skills', 'dartclaw-prd'));
      final link = _link(p.join(dataDir.path, '.claude', 'skills', 'dartclaw-gone'), to: p.join(tempDir.path, 'gone'));

      await cleanup(
        config(agentWorkspace: p.join(dataDir.path, 'agents', 'scribe', 'workspace')),
        currentDirectory: dataDir.path,
      );

      expect(copy.existsSync(), isFalse);
      expect(FileSystemEntity.typeSync(link.path, followLinks: false), FileSystemEntityType.notFound);
      expect(output.where((line) => line.endsWith(': ${dataDir.path}')), hasLength(1));
      expect(exitCode, 0);
    });

    test('cleans DartClaw-managed artifacts from configured project workspaces', () async {
      _seedManagedWorkspaceArtifacts(projectDir.path);
      final claudeAgents = Directory(p.join(projectDir.path, '.claude', 'agents'));
      final codexAgents = Directory(p.join(projectDir.path, '.codex', 'agents'));
      _link(p.join(codexAgents.path, 'dartclaw-review.toml'), to: p.join(dataDir.path, 'gone.toml'));
      final ownAgents = [
        for (final path in [
          p.join(claudeAgents.path, 'dartclaw-mine.md'),
          p.join(codexAgents.path, 'dartclaw-mine.toml'),
        ])
          File(path)..writeAsStringSync('mine'),
      ];

      await cleanup(config(withProject: true));

      expect(Directory(p.join(projectDir.path, '.claude', 'skills', 'dartclaw-prd')).existsSync(), isFalse);
      expect([
        for (final agents in [claudeAgents, codexAgents])
          for (final entry in agents.listSync(followLinks: false)) entry.path,
      ], ownAgents.map((file) => file.path));
      expect(File(p.join(projectDir.path, '.git', 'info', 'exclude')).readAsStringSync(), 'operator-owned\n');
      expect(output, contains('Cleaned workflow skill links: ${projectDir.path}'));
      expect(exitCode, 0);
    });

    test('with no configured projects defaults to the current workspace', () async {
      _seedManagedWorkspaceArtifacts(projectDir.path);

      await cleanup(config(), currentDirectory: projectDir.path);

      expect(Directory(p.join(projectDir.path, '.agents', 'skills', 'dartclaw-prd')).existsSync(), isFalse);
      expect(output, contains('Cleaned workflow skill links: ${projectDir.path}'));
      expect(exitCode, 0);
    });

    test('cleans additional workspace arguments', () async {
      final worktreeDir = Directory(p.join(tempDir.path, 'worktree'))..createSync(recursive: true);
      _seedManagedWorkspaceArtifacts(worktreeDir.path);

      await cleanup(config(), args: ['--workspace', worktreeDir.path], currentDirectory: projectDir.path);

      expect(Directory(p.join(worktreeDir.path, '.claude', 'skills', 'dartclaw-prd')).existsSync(), isFalse);
      expect(output, contains('Cleaned workflow skill links: ${worktreeDir.path}'));
      expect(output, everyElement(isNot(contains(projectDir.path))));
      expect(exitCode, 0);
    });
  });
}

void _seedManagedWorkspaceArtifacts(String workspaceDir) {
  _gitInit(workspaceDir);
  for (final root in ['.claude', '.agents']) {
    _seedSkill(p.join(workspaceDir, root, 'skills', 'dartclaw-prd'), managed: true);
  }
  final agent = File(p.join(workspaceDir, '.claude', 'agents', 'dartclaw-review.md'))
    ..createSync(recursive: true)
    ..writeAsStringSync('# dartclaw-review\n');
  File('${agent.path}.$_managedMarker').writeAsStringSync('{"fingerprint":"abc"}');
  File(p.join(workspaceDir, '.git', 'info', 'exclude'))
    ..createSync(recursive: true)
    ..writeAsStringSync('operator-owned\n${_excludeLines.join('\n')}\n');
}

Directory _seedSkill(String path, {bool managed = false}) {
  File(p.join(path, 'SKILL.md'))
    ..createSync(recursive: true)
    ..writeAsStringSync('# ${p.basename(path)}\n');
  if (managed) File(p.join(path, _managedMarker)).writeAsStringSync('source: elsewhere\n');
  return Directory(path);
}

Link _link(String path, {required String to}) => Link(path)..createSync(to, recursive: true);

void _gitInit(String directory) {
  final result = Process.runSync('git', ['init', '--quiet', directory]);
  expect(result.exitCode, 0, reason: '${result.stderr}');
  Directory(p.join(directory, '.git', 'info')).createSync(recursive: true);
}

/// Every entry below [root] with its modification time, link target or content.
Map<String, String> _snapshot(Directory root) => {
  for (final entry in root.listSync(recursive: true, followLinks: false))
    p.relative(entry.path, from: root.path): switch (entry) {
      Link() => 'link ${entry.targetSync()}',
      File() => '${entry.statSync().modified} ${base64.encode(entry.readAsBytesSync())}',
      _ => '${entry.statSync().modified}',
    },
};
