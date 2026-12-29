import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

/// Provider-native skills found in one workspace, by name.
final class WorkspaceSkillInventory {
  final Map<String, String> skillDescriptions;

  /// Reads provider-native skill metadata rooted in one configured workspace.
  new fromWorkspace(String workspaceDir) : skillDescriptions = _discoverSkills(workspaceDir);
}

Map<String, String> _discoverSkills(String workspaceDir) {
  final descriptions = <String, String>{};
  for (final root in [p.join(workspaceDir, '.claude', 'skills'), p.join(workspaceDir, '.agents', 'skills')]) {
    final dir = Directory(root);
    if (!dir.existsSync()) continue;
    for (final entry in dir.listSync(followLinks: false)) {
      if (FileSystemEntity.typeSync(entry.path, followLinks: true) != FileSystemEntityType.directory) continue;
      final name = p.basename(entry.path);
      if (!_isSafeSkillName(name)) continue;
      final skillFile = File(p.join(entry.path, 'SKILL.md'));
      if (!skillFile.existsSync()) continue;
      descriptions.putIfAbsent(name, () => _skillDescription(skillFile, name));
    }
  }
  return Map.unmodifiable(Map.fromEntries(descriptions.entries.toList()..sort((a, b) => a.key.compareTo(b.key))));
}

bool _isSafeSkillName(String name) => RegExp(r'^[A-Za-z0-9][A-Za-z0-9._:-]*$').hasMatch(name);

String _skillDescription(File file, String name) {
  try {
    final source = file.readAsStringSync();
    if (!source.startsWith('---\n')) return name;
    final end = source.indexOf('\n---', 4);
    if (end < 0) return name;
    final frontmatter = loadYaml(source.substring(4, end));
    if (frontmatter is YamlMap) {
      final description = frontmatter['description'];
      if (description is String && description.trim().isNotEmpty) return description.trim();
    }
  } on Object {
    // Invalid metadata leaves the skill discoverable under its stable name.
  }
  return name;
}
