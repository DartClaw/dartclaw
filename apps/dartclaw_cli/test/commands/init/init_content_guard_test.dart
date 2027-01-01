import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_cli/src/commands/init/init_command.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'init_test_support.dart';

void main() {
  for (final (flag, value) in [('--content-guard-model', 'guard-model'), ('--no-content-guard', null)]) {
    test('workflow-only init persists $flag for Codex', () async {
      final directory = Directory.systemTemp.createTempSync('init_workflow_guard_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final runner = CommandRunner<void>('dartclaw-workflow', 'test')
        ..addCommand(
          InitCommand(
            workflowOnly: true,
            environment: manualInitDatabaseEnvironment,
            provisionDatabase: failIfInitProvisionsDatabase,
            hasTerminal: () => false,
            setupChecks: passingInitChecks(),
            loadConfig: missingInitConfig,
            writeLine: (_) {},
          ),
        );

      await runner.run([
        'init',
        '--non-interactive',
        '--provider',
        'codex',
        '--auth-codex',
        'oauth',
        '--model-codex',
        'agent-model',
        '--instance-dir',
        directory.path,
        flag,
        ?value,
      ]);

      final config = DartclawConfig.load(configPath: p.join(directory.path, 'dartclaw.yaml'));
      expect(config.agent.model, 'agent-model');
      expect(config.security.contentGuardEnabled, value != null);
      expect(config.security.contentGuardModel, value);
    });
  }

  for (final (implicit, workflow, alias) in [
    (false, false, false),
    (true, false, false),
    (false, true, false),
    (true, true, false),
    (false, false, true),
  ]) {
    final description = alias
        ? 'family-alias'
        : implicit
        ? 'formerly implicit'
        : 'separately configured';
    final track = workflow ? 'workflow' : 'server';
    test('$track init with Claude preserves a $description Codex guard provider and credential', () async {
      final directory = Directory.systemTemp.createTempSync('init_separate_guard_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final path = p.join(directory.path, 'dartclaw.yaml');
      final providerId = alias ? 'classifier' : 'codex';
      final aliasEntry = alias ? '  classifier:\n    executable: /opt/guard/codex\n' : '';
      final providers = implicit
          ? ''
          : '''
providers:
  codex:
    executable: /opt/bin/codex
    auth: api_key
$aliasEntry''';
      File(path).writeAsStringSync('''
agent:
  provider: ${implicit ? 'codex' : 'claude'}
${providers}credentials:
  openai:
    api_key: guard-fixture-key
guards:
  content:
    enabled: true
    provider: $providerId
    model: guard-model
''');
      DartclawConfig readConfig() => DartclawConfig.load(configPath: path, env: {'HOME': directory.path});
      final runner = CommandRunner<void>('dartclaw', 'test')
        ..addCommand(
          InitCommand(
            environment: manualInitDatabaseEnvironment,
            provisionDatabase: failIfInitProvisionsDatabase,
            hasTerminal: () => false,
            setupChecks: passingInitChecks(),
            loadConfig: (configPath) => configPath == path ? readConfig() : missingInitConfig(configPath),
            writeLine: (_) {},
          ),
        );

      await runner.run([
        'init',
        if (workflow) '--workflow',
        '--non-interactive',
        '--provider',
        'claude',
        '--auth-claude',
        'oauth',
        '--model-claude',
        'sonnet',
        '--instance-dir',
        directory.path,
      ]);

      final config = readConfig();
      expect(config.agent.provider, 'claude');
      expect(config.security.contentGuardProvider, providerId);
      expect(config.providers['codex']?.executable, implicit ? 'codex' : '/opt/bin/codex');
      if (alias) {
        expect(config.providers[providerId]?.executable, '/opt/guard/codex');
        expect(config.providers['codex']?.auth, ProviderAuth.apiKey);
      }
      expect(config.credentials['openai']?.apiKey, 'guard-fixture-key');
    });
  }

  for (final (originalAuth, requestedAuth, expectedKey, description, subscriptionAlias) in [
    ('env', null, 'guard-fixture-key', 'retains existing auth', false),
    ('env', 'oauth', 'guard-fixture-key', 'keeps the required key after an OAuth choice', false),
    ('oauth', 'env', 'environment-fixture-key', 'switches the key source on an explicit env choice', false),
    ('env', 'env', 'environment-fixture-key', 'replaces a literal key with the explicitly requested env key', false),
    (null, 'env', 'environment-fixture-key', 'replaces a literal key when env auth was inferred', false),
    ('oauth', 'env', 'environment-fixture-key', 'switches the key source with a subscription guard alias', true),
  ]) {
    test('server init with Codex selected as secondary keeps the guard executable and $description', () async {
      final directory = Directory.systemTemp.createTempSync('init_selected_guard_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final path = p.join(directory.path, 'dartclaw.yaml');
      final guardProvider = subscriptionAlias ? 'classifier' : 'codex';
      final aliasEntry = subscriptionAlias
          ? '  classifier:\n    executable: /opt/guard/codex\n    auth: subscription\n'
          : '';
      final authEntry = originalAuth == null ? '' : '    auth_method: $originalAuth\n';
      File(path).writeAsStringSync('''
agent:
  provider: codex
  model: codex-agent-model
providers:
  codex:
    executable: /opt/bin/codex
    auth: api_key
$authEntry${aliasEntry}credentials:
  openai:
    api_key: guard-fixture-key
guards:
  content:
    enabled: true
    provider: $guardProvider
    model: guard-model
''');
      DartclawConfig readConfig() => DartclawConfig.load(
        configPath: path,
        env: {'HOME': directory.path, 'CODEX_API_KEY': 'environment-fixture-key'},
      );
      final runner = CommandRunner<void>('dartclaw', 'test')
        ..argParser.addOption('config')
        ..addCommand(
          InitCommand(
            environment: manualInitDatabaseEnvironment,
            provisionDatabase: failIfInitProvisionsDatabase,
            hasTerminal: () => false,
            setupChecks: passingInitChecks(),
            loadConfig: (configPath) => configPath == path ? readConfig() : missingInitConfig(configPath),
            writeLine: (_) {},
          ),
        );

      await runner.run([
        '--config',
        path,
        'init',
        '--non-interactive',
        '--provider',
        'claude,codex',
        '--primary-provider',
        'claude',
        '--auth-claude',
        'oauth',
        '--model-claude',
        'sonnet',
        if (requestedAuth != null) ...['--auth-codex', requestedAuth],
        '--instance-dir',
        directory.path,
      ]);

      final config = readConfig();
      final codex = config.providers['codex'];
      expect(config.agent.provider, 'claude');
      expect(config.security.contentGuardProvider, guardProvider);
      expect(config.security.contentGuardModel, 'guard-model');
      if (subscriptionAlias) {
        expect(config.providers[guardProvider]?.executable, '/opt/guard/codex');
        expect(config.providers[guardProvider]?.auth, ProviderAuth.subscription);
      }
      expect(codex?.options['model'], 'codex-agent-model');
      expect(
        (codex?.executable, codex?.auth, codex?.options['auth_method'], config.credentials['openai']?.apiKey),
        ('/opt/bin/codex', ProviderAuth.apiKey, requestedAuth ?? originalAuth, expectedKey),
      );
    });
  }

  test('quick server init can disable the content guard while retaining channel settings', () async {
    final directory = Directory.systemTemp.createTempSync('init_guard_optout_');
    addTearDown(() => directory.deleteSync(recursive: true));
    final path = p.join(directory.path, 'dartclaw.yaml');
    File(path).writeAsStringSync('''
agent:
  provider: claude
channels:
  signal:
    enabled: false
    phone_number: "+10000000000"
guards:
  content:
    enabled: true
''');
    DartclawConfig readConfig() => DartclawConfig.load(configPath: path, env: {'HOME': directory.path});
    final runner = CommandRunner<void>('dartclaw', 'test')
      ..argParser.addOption('config')
      ..addCommand(
        InitCommand(
          environment: manualInitDatabaseEnvironment,
          provisionDatabase: failIfInitProvisionsDatabase,
          hasTerminal: () => false,
          setupChecks: passingInitChecks(),
          loadConfig: (configPath) => configPath == path ? readConfig() : missingInitConfig(configPath),
          writeLine: (_) {},
        ),
      );

    await runner.run([
      '--config',
      path,
      'init',
      '--non-interactive',
      '--provider',
      'claude',
      '--auth-claude',
      'oauth',
      '--model-claude',
      'sonnet',
      '--instance-dir',
      directory.path,
      '--no-content-guard',
    ]);

    final config = readConfig();
    expect(config.security.contentGuardEnabled, isFalse);
    expect(config.channels.channelConfigs['signal']?['phone_number'], '+10000000000');
  });

  for (final (defined, description) in [
    (true, 'preserves the guard executable when its family differs from its ID'),
    (false, 'writes the default executable when the selected guard provider has no entry'),
  ]) {
    test('standalone init $description', () async {
      final directory = Directory.systemTemp.createTempSync('init_guard_family_override_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final path = p.join(directory.path, 'dartclaw.yaml');
      final providerConfig = defined
          ? '''
providers:
  codex:
    family: claude
    executable: /opt/guard/claude
    auth: api_key
credentials:
  anthropic:
    api_key: guard-fixture-key
'''
          : '';
      File(path).writeAsStringSync('''
agent:
  provider: ${defined ? 'codex' : 'claude'}
${providerConfig}guards:
  content:
    provider: codex
    model: guard-model
''');
      DartclawConfig readConfig() => DartclawConfig.load(configPath: path, env: {'HOME': directory.path});
      final runner = CommandRunner<void>('dartclaw-workflow', 'test')
        ..argParser.addOption('config')
        ..addCommand(
          InitCommand(
            workflowOnly: true,
            environment: manualInitDatabaseEnvironment,
            provisionDatabase: failIfInitProvisionsDatabase,
            hasTerminal: () => false,
            setupChecks: passingInitChecks(),
            loadConfig: (configPath) => configPath == path ? readConfig() : missingInitConfig(configPath),
            writeLine: (_) {},
          ),
        );

      await runner.run([
        '--config',
        path,
        'init',
        '--non-interactive',
        '--provider',
        'codex',
        '--auth-codex',
        'oauth',
        '--model-codex',
        'agent-model',
        '--instance-dir',
        directory.path,
      ]);

      final config = readConfig();
      final codex = config.providers['codex'];
      expect(config.security.contentGuardProvider, 'codex');
      expect((
        codex?.executable,
        codex?.options['family'],
        codex?.auth,
      ), defined ? ('/opt/guard/claude', 'claude', ProviderAuth.apiKey) : ('codex', null, null));
      if (defined) expect(config.credentials['anthropic']?.apiKey, 'guard-fixture-key');
    });
  }
}
