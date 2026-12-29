import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart' show runGit;
import 'package:path/path.dart' as p;

// The layout DartClaw 0.31 and earlier wrote, kept only so `workflow cleanup-skills` can remove it. It goes when that
// command goes.
const _namePrefix = 'dartclaw-';
final _claudeSkills = p.join('.claude', 'skills');
final _agentsSkills = p.join('.agents', 'skills');
const _dataDirMarker = '.dartclaw-native-skills';
const _managedMarker = '.dartclaw-managed';
const _excludeLines = {
  '/.claude/skills/dartclaw-*',
  '/.agents/skills/dartclaw-*',
  // The oldest releases wrote these forms, and linked agent definitions too.
  '.claude/skills/dartclaw-*',
  '.agents/skills/dartclaw-*',
  '.claude/agents/dartclaw-*.md',
  '.codex/agents/dartclaw-*.toml',
};
final _agentDefinitions = {p.join('.claude', 'agents'): '.md', p.join('.codex', 'agents'): '.toml'};

/// Removes the skill copies and their marker from [dataDir], and returns whether there were any.
///
/// The copies carry no ownership marker, so the name alone decides.
bool removeDataDirSkills(String dataDir) {
  final realDataDir = Directory(dataDir).resolveSymbolicLinksSync();
  final leftovers = <FileSystemEntity>[File(p.join(realDataDir, _dataDirMarker))];
  for (final skillRoot in [_claudeSkills, _agentsSkills]) {
    final root = Directory(p.join(realDataDir, skillRoot));
    // A linked root holds skills outside the data directory, where the name does not prove a copy is DartClaw's.
    if (!root.existsSync() || !p.equals(root.resolveSymbolicLinksSync(), root.path)) continue;
    leftovers.addAll(
      root.listSync(followLinks: false).whereType<Directory>().where((e) => p.basename(e.path).startsWith(_namePrefix)),
    );
    // Every known release wrote the marker to the data directory itself; one found here is as stale.
    if (skillRoot == _agentsSkills) leftovers.add(File(p.join(root.path, _dataDirMarker)));
  }

  var removed = false;
  for (final leftover in leftovers.where((e) => e.existsSync())) {
    leftover.deleteSync(recursive: leftover is Directory);
    removed = true;
  }
  return removed;
}

/// Removes the skill and agent links, the managed copies and the git exclude lines from [workspaceDir], and returns
/// whether there were any.
Future<bool> removeWorkspaceSkills(String workspaceDir) async {
  var removed = false;
  for (final skillRoot in [_claudeSkills, _agentsSkills]) {
    if (_removeManagedEntries(Directory(p.join(workspaceDir, skillRoot)))) removed = true;
  }
  for (final MapEntry(key: root, value: extension) in _agentDefinitions.entries) {
    if (_removeManagedEntries(Directory(p.join(workspaceDir, root)), extension: extension)) removed = true;
  }
  if (await _removeExcludeLines(workspaceDir)) removed = true;
  return removed;
}

/// Removes every `dartclaw-*` link in [root], and the `dartclaw-*` copies that carry the ownership marker.
bool _removeManagedEntries(Directory root, {String extension = ''}) {
  if (!root.existsSync()) return false;
  var removed = false;
  for (final entry in root.listSync(followLinks: false)) {
    final name = p.basename(entry.path);
    if (!name.startsWith(_namePrefix) || !name.endsWith(extension)) continue;
    final marker = File(entry is Directory ? p.join(entry.path, _managedMarker) : '${entry.path}.$_managedMarker');
    if (entry is! Link && !marker.existsSync()) continue;
    entry.deleteSync(recursive: entry is Directory);
    if (marker.existsSync()) marker.deleteSync();
    removed = true;
  }
  return removed;
}

Future<bool> _removeExcludeLines(String workspaceDir) async {
  final result = await runGit(['rev-parse', '--git-common-dir'], workingDirectory: workspaceDir);
  if (result.exitCode != 0) return false;
  final exclude = File(p.join(workspaceDir, (result.stdout as String).trim(), 'info', 'exclude'));
  if (!exclude.existsSync()) return false;
  // latin1 maps every byte to one character and back, so the other lines survive whatever their encoding.
  final lines = exclude.readAsStringSync(encoding: latin1).split(RegExp(r'(?<=\n)'));
  final kept = lines.where((line) => !_excludeLines.contains(line.replaceFirst('\n', ''))).toList();
  if (kept.length == lines.length) return false;
  exclude.writeAsStringSync(kept.join(), encoding: latin1);
  return true;
}
