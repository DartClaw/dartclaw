import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

import '../workflow/_support/workflow_test_paths.dart';

void main() {
  final skillDir = p.join(pluginSkillsDir(), 'workflow');
  final skill = File(p.join(skillDir, 'SKILL.md')).readAsStringSync();
  // Whitespace-normalized, so a reflowed paragraph does not break a match.
  final prose = skill.replaceAll(RegExp(r'\s+'), ' ');

  test('workflow skill files are valid for Claude Code and Codex', () {
    final frontmatter = loadYaml(skill.split('---\n')[1]) as YamlMap;
    expect(frontmatter['description'], isA<String>().having((text) => text.trim(), 'text', isNotEmpty));
    expect(frontmatter['name'], isNot(startsWith('dartclaw-')));
    expect(frontmatter, isNot(contains('disable-model-invocation')), reason: 'a plain request routes to the skill');

    final openai = loadYaml(File(p.join(skillDir, 'agents', 'openai.yaml')).readAsStringSync()) as YamlMap;
    final interface = openai['interface'] as YamlMap;
    for (final key in ['display_name', 'short_description', 'default_prompt']) {
      expect(interface[key], isA<String>().having((text) => text.trim(), 'text', isNotEmpty), reason: key);
    }
    expect((openai['policy'] as YamlMap)['allow_implicit_invocation'], isTrue);
  });

  test('workflow skill offers every shipped starting point', () {
    final shipped = {
      for (final file in Directory(startingPointsDir()).listSync().whereType<File>())
        if (p.extension(file.path) == '.yaml') '../../workflows/${p.basename(file.path)}',
    };
    final linked = {for (final match in RegExp(r'\]\((\.[^)]+)\)').allMatches(skill)) match.group(1)!};

    expect(shipped, isNotEmpty);
    expect(linked, containsAll(shipped));
    for (final link in linked) {
      expect(File(p.normalize(p.join(skillDir, link))).existsSync(), isTrue, reason: link);
    }
  });

  test('workflow skill carries no schema copy', () {
    final files = Directory(skillDir).listSync(recursive: true).whereType<File>();
    expect(files.map((file) => p.extension(file.path)), isNot(contains('.json')));
    for (final file in files.where((file) => const {'.md', '.yaml'}.contains(p.extension(file.path)))) {
      final content = file.readAsStringSync();
      expect(content, isNot(contains(r'$defs')), reason: file.path);
      expect(content, isNot(contains('json-schema.org')), reason: file.path);
    }
    expect(skill, contains('dartclaw workflow schema'));
  });

  test('workflow skill states where it writes and what it offers', () {
    expect(prose, contains('| `.dartclaw/dartclaw.yaml` has `data_dir: .`'));
    expect(skill, contains('`.dartclaw/workflows/custom/<name>.yaml`'));
    expect(prose, contains('| No `.dartclaw/dartclaw.yaml` | `<checkout>/workflows/<name>.yaml`'));
    expect(prose, contains('With `--auto`, write nothing and say why.'));
    expect(prose, contains('Never overwrite an existing file unless this is an update or the user named that file.'));
    expect(prose, contains('If neither is on `PATH`, write nothing and stop'));
    expect(prose, contains('A name to start from that is none of the sources: write nothing, name the real ones'));
    expect(skill, contains('`dartclaw workflow show implement-plan --standalone`'));
    expect(skill, contains('`dartclaw workflow list --standalone`'));
    expect(prose, contains('For source `project:<id>`, print it with `--project <id>` added to `show`'));
    expect(skill, contains('`code-review`'));
    expect(skill, contains('`propose-improvements`'));
    expect(prose, contains("replaces the built-in for this project's runs, and no longer follows the built-in"));
    expect(skill, contains('With `--auto`, ask nothing'));
    expect(skill, contains('dartclaw workflow run --standalone <name> --var <NAME>=<value>'));
  });

  test('workflow skill validates honestly and runs nothing', () {
    expect(prose, contains('**Never start, resume or retry a workflow run**'));
    expect(prose, contains('Run them all from the checkout root'));
    expect(prose, contains('**three runs at most** in total, then stop'));
    expect(prose, contains("**Not usable**: report the last run's errors verbatim"));
    expect(prose, contains('**Usable** means the last run exited 0.'));
    expect(prose, contains('Report its output verbatim and write nothing.'));
    expect(prose, contains('the change as a unified diff in a code block'));
    expect(prose, contains('Rewrite a `dartclaw-<skill>` reference to one of them as `dartclaw:<skill>`.'));
    expect(prose, contains('Every `type: bash` step you wrote or changed'));
    expect(prose, contains('its full `script` in a code block and any `workdir`'));
    expect(prose, contains('also those copied unchanged from a starting point or the built-in'));
    expect(prose, contains("they run on the host with the user's permissions"));
    expect(prose, contains('The skills the definition references.'));
  });
}
