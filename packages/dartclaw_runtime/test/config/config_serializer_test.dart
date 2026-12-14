import 'dart:convert';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide GoogleJwtVerifier, TurnManager, TurnRunner;
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:test/test.dart';

void main() {
  const serializer = ConfigSerializer();

  setUpAll(ensureGitHubWebhookConfigRegistered);

  group('ConfigSerializer.toJson', () {
    test('default config produces correct nested camelCase JSON', () {
      final config = const DartclawConfig.defaults();
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true, gitSyncPushEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);

      expect(json['port'], 3333);
      expect(json['host'], 'localhost');
      expect(json['dataDir'], '~/.dartclaw');
      expect(json['baseUrl'], isNull);
      expect(json.containsKey('workerTimeout'), isFalse);
      expect(json['memoryMaxBytes'], 32 * 1024);

      final memory = json['memory'] as Map<String, dynamic>;
      expect(memory['maxBytes'], 32 * 1024);
      expect(memory['pruning'], {'enabled': true, 'archiveAfterDays': 90, 'schedule': '0 3 * * *'});
      expect(memory['journal'], {'enabled': false, 'schedule': '0 22 * * *'});
      expect(memory['curation'], {'enabled': false, 'schedule': '0 3 * * *'});

      expect(json['search'], {
        'backend': 'lexical',
        'embedding': {
          'provider': 'local',
          'model': 'embeddinggemma-300M-Q8_0.gguf',
          'endpoint': null,
          'credential': null,
        },
      });

      // Nested sections
      final agent = json['agent'] as Map<String, dynamic>;
      expect(agent['provider'], 'claude');
      expect(agent['model'], isNull);
      expect(agent['maxTurns'], isNull);
      expect(agent['effort'], isNull);

      expect(json.containsKey('advisor'), isFalse);

      final auth = json['auth'] as Map<String, dynamic>;
      expect(auth['cookieSecure'], false);
      expect(auth['trustedProxies'], isEmpty);

      final concurrency = json['concurrency'] as Map<String, dynamic>;
      expect(concurrency['maxParallelTurns'], 3);

      final guardAudit = json['guardAudit'] as Map<String, dynamic>;
      expect(guardAudit['maxRetentionDays'], 30);
      expect(guardAudit.containsKey('maxEntries'), isFalse);

      final tasks = json['tasks'] as Map<String, dynamic>;
      expect(tasks['artifactRetentionDays'], 0);
      expect(tasks['worktree'], {'baseRef': 'main', 'staleTimeoutHours': 24, 'mergeStrategy': 'squash'});

      final sessions = json['sessions'] as Map<String, dynamic>;
      expect(sessions['resetHour'], 4);
      expect(sessions['idleTimeoutMinutes'], 0);
      expect(sessions['model'], isNull);
      expect(sessions['effort'], isNull);

      final logging = json['logging'] as Map<String, dynamic>;
      expect(logging['level'], 'INFO');
      expect(logging['format'], 'human');

      final governance = json['governance'] as Map<String, dynamic>;
      expect(governance['queueStrategy'], 'fifo');
      expect((governance['crowdCoding'] as Map<String, dynamic>)['model'], isNull);

      final workflow = json['workflow'] as Map<String, dynamic>;
      expect(workflow['workspaceDir'], isNull);
      expect(workflow['approvals'], 'manual');
      expect(workflow['defaults'], {
        'workflow': {'provider': 'claude', 'model': null},
        'planner': {'provider': null, 'model': null},
        'executor': {'provider': null, 'model': null},
        'reviewer': {'provider': null, 'model': 'claude-opus-5'},
      });
    });

    test('inbox domain defaults serialize normalized labels and preserve explicitly empty lists', () {
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true, gitSyncPushEnabled: true);
      final cases = <(String, List<String>?)>[
        ('domains: [Eng, eng, sales]', ['eng', 'sales']),
        ('domains: []', []),
        ('enabled: true', null),
      ];
      for (final (fields, labels) in cases) {
        const path = 'dartclaw.yaml';
        final config = DartclawConfig.load(
          configPath: path,
          fileReader: (file) => file == path ? 'knowledge:\n  inbox:\n    $fields\n' : null,
        );

        final json = serializer.toJson(config, runtime: runtime);
        final knowledge = json['knowledge'] as Map<String, dynamic>;
        final inbox = knowledge['inbox'] as Map<String, dynamic>;

        expect(inbox.containsKey('domains'), labels != null, reason: fields);
        expect(inbox['domains'], labels, reason: fields);
      }
    });

    test('security.bashStep is serialized with defaults', () {
      final config = const DartclawConfig.defaults();
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true, gitSyncPushEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      final security = json['security'] as Map<String, dynamic>;
      final bashStep = security['bashStep'] as Map<String, dynamic>;
      expect(bashStep['envAllowlist'], containsAll(['PATH', 'HOME', 'LANG']));
      expect(bashStep['extraStripPatterns'], isEmpty);
    });

    test('security.bashStep reflects configured overrides', () {
      final config = const DartclawConfig(
        security: SecurityConfig(
          bashStep: SecurityBashStepConfig(
            envAllowlist: ['PATH', 'HOME', 'CUSTOM_ALLOWED'],
            extraStripPatterns: ['CUSTOM_FLAG'],
          ),
        ),
      );
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true, gitSyncPushEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      final bashStep = (json['security'] as Map<String, dynamic>)['bashStep'] as Map<String, dynamic>;
      expect(bashStep['envAllowlist'], ['PATH', 'HOME', 'CUSTOM_ALLOWED']);
      expect(bashStep['extraStripPatterns'], ['CUSTOM_FLAG']);
    });

    test('retired andthen section is not serialized', () {
      final config = const DartclawConfig.defaults();
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true, gitSyncPushEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      expect(json.containsKey('andthen'), isFalse);
      expect(ConfigMeta.fields.keys.where((key) => key.startsWith('andthen.')), isEmpty);
    });

    test('gateway.token masked as "***" when non-null', () {
      final config = const DartclawConfig(gateway: GatewayConfig(token: 'super-secret-token'));
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      final gateway = json['gateway'] as Map<String, dynamic>;
      expect(gateway['token'], '***');
      expect(gateway['authMode'], 'token');
      expect(gateway['hsts'], false);
    });

    test('HTTP embedding config serializes only the credential reference', () {
      final config = DartclawConfig(
        search: SearchConfig(
          backend: 'hybrid',
          embedding: EmbeddingConfig(
            provider: EmbeddingProviderKind.http,
            model: 'remote-model',
            endpoint: Uri.parse('https://example.com/v1/embeddings'),
            credential: 'remote-key',
          ),
        ),
        credentials: const CredentialsConfig(entries: {'remote-key': CredentialEntry(apiKey: 'top-secret-api-key')}),
      );

      final json = serializer.toJson(config, runtime: RuntimeConfig(heartbeatEnabled: false, gitSyncEnabled: false));
      expect(json['search'], {
        'backend': 'hybrid',
        'embedding': {
          'provider': 'http',
          'model': 'remote-model',
          'endpoint': 'https://example.com/v1/embeddings',
          'credential': 'remote-key',
        },
      });
      expect(jsonEncode(json), isNot(contains('top-secret-api-key')));
    });

    test('directly constructed unsafe embedding endpoints are not serialized', () {
      final config = DartclawConfig(
        search: SearchConfig(
          backend: 'hybrid',
          embedding: EmbeddingConfig(
            provider: EmbeddingProviderKind.http,
            model: 'remote-model',
            endpoint: Uri.parse('https://alice:uri-secret@example.com/v1/embeddings?key=query-secret'),
          ),
        ),
      );

      final json = serializer.toJson(config, runtime: RuntimeConfig(heartbeatEnabled: false, gitSyncEnabled: false));
      final encoded = jsonEncode(json);
      expect(((json['search'] as Map<String, dynamic>)['embedding'] as Map<String, dynamic>)['endpoint'], isNull);
      expect(encoded, isNot(contains('uri-secret')));
      expect(encoded, isNot(contains('query-secret')));
    });

    test('directly constructed credentialed public HTTP config is not serialized as usable', () {
      final config = DartclawConfig(
        search: SearchConfig(
          backend: 'hybrid',
          embedding: EmbeddingConfig(
            provider: EmbeddingProviderKind.http,
            model: 'remote-model',
            endpoint: Uri.parse('http://embeddings.example/v1/embeddings'),
            credential: 'remote-key',
          ),
        ),
      );

      final json = serializer.toJson(config, runtime: RuntimeConfig(heartbeatEnabled: false, gitSyncEnabled: false));
      final embedding = (json['search'] as Map<String, dynamic>)['embedding'] as Map<String, dynamic>;
      expect(embedding['endpoint'], isNull);
      expect(embedding['credential'], isNull);
    });

    test('workflow defaults serialize configured role overrides', () {
      final config = const DartclawConfig(
        workflow: WorkflowConfig(
          workspaceDir: '/tmp/workflow-space',
          approvals: WorkflowApprovalPolicy.auto,
          defaults: WorkflowRoleDefaultsConfig(
            workflow: WorkflowRoleModelConfig(provider: 'codex', model: 'gpt-5'),
            planner: WorkflowRoleModelConfig(model: 'gpt-5-thinking'),
            executor: WorkflowRoleModelConfig(provider: 'claude'),
            reviewer: WorkflowRoleModelConfig(provider: 'codex', model: 'gpt-5.4'),
          ),
        ),
      );
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true, gitSyncPushEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      expect(json['workflow'], {
        'workspaceDir': '/tmp/workflow-space',
        'approvals': 'auto',
        'defaults': {
          'workflow': {'provider': 'codex', 'model': 'gpt-5'},
          'planner': {'provider': null, 'model': 'gpt-5-thinking'},
          'executor': {'provider': 'claude', 'model': null},
          'reviewer': {'provider': 'codex', 'model': 'gpt-5.4'},
        },
      });
    });

    test('workflow chat notifications serialize only when configured, with yaml event names', () {
      final runtime = RuntimeConfig(heartbeatEnabled: false, gitSyncEnabled: false);
      final unconfigured = serializer.toJson(const DartclawConfig(), runtime: runtime);
      expect(unconfigured['workflow'], isNot(contains('chatNotifications')));

      final config = const DartclawConfig(
        workflow: WorkflowConfig(
          chatNotifications: WorkflowChatNotificationsConfig(
            channel: ChannelType.slack,
            recipient: 'C0123ABC',
            events: {WorkflowChatNotificationEvent.awaitingApproval, WorkflowChatNotificationEvent.stepCompleted},
          ),
        ),
      );

      final json = serializer.toJson(config, runtime: runtime);
      expect((json['workflow'] as Map<String, dynamic>)['chatNotifications'], {
        'channel': 'slack',
        'recipient': 'C0123ABC',
        'events': ['awaiting_approval', 'step_completed'],
      });
    });

    test('gateway.hsts is serialized', () {
      final config = const DartclawConfig(gateway: GatewayConfig(hsts: true));
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      final gateway = json['gateway'] as Map<String, dynamic>;
      expect(gateway['hsts'], true);
    });

    test('github extension config is serialized when present', () {
      final config = DartclawConfig(
        extensions: {
          'github': const GitHubWebhookConfig(
            enabled: true,
            webhookSecret: 'secret',
            webhookPath: '/hooks/github',
            triggers: [
              GitHubWorkflowTrigger(
                event: 'pull_request',
                actions: ['opened'],
                labels: ['needs-review'],
                workflow: 'code-review',
              ),
            ],
          ),
        },
      );
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true, gitSyncPushEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      final github = json['github'] as Map<String, dynamic>;
      expect(github['enabled'], isTrue);
      expect(github['webhookSecret'], '***');
      expect(github['webhookPath'], '/hooks/github');
      expect((github['triggers'] as List).single, {
        'event': 'pull_request',
        'actions': ['opened'],
        'labels': ['needs-review'],
        'workflow': 'code-review',
      });
    });

    test('auth cookie settings and retention config serialize custom values', () {
      final config = const DartclawConfig(
        auth: AuthConfig(cookieSecure: true, trustedProxies: ['192.168.1.100']),
        security: SecurityConfig(guardAuditMaxRetentionDays: 14),
        tasks: TaskConfig(
          artifactRetentionDays: 90,
          worktreeBaseRef: 'develop',
          worktreeStaleTimeoutHours: 72,
          worktreeMergeStrategy: 'merge',
        ),
      );
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      expect((json['auth'] as Map<String, dynamic>)['cookieSecure'], true);
      expect((json['auth'] as Map<String, dynamic>)['trustedProxies'], ['192.168.1.100']);
      expect((json['guardAudit'] as Map<String, dynamic>)['maxRetentionDays'], 14);
      expect((json['guardAudit'] as Map<String, dynamic>).containsKey('maxEntries'), isFalse);
      expect((json['tasks'] as Map<String, dynamic>)['artifactRetentionDays'], 90);
      expect((json['tasks'] as Map<String, dynamic>)['worktree'], {
        'baseRef': 'develop',
        'staleTimeoutHours': 72,
        'mergeStrategy': 'merge',
      });
    });

    test('gateway.token is null when config has null token', () {
      final config = const DartclawConfig.defaults();
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      final gateway = json['gateway'] as Map<String, dynamic>;
      expect(gateway['token'], isNull);
    });

    test('database URL is masked while safe connection settings remain visible', () {
      const databaseUrl = 'postgresql://runtime:ConfigSurfacePasswordX9@database.internal/dartclaw';
      final config = const DartclawConfig(database: DatabaseConfig(url: databaseUrl, poolSize: 7));
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      final encoded = jsonEncode(json);

      expect(json['database'], {'url': '***', 'credential': null, 'poolSize': 7, 'ftsLanguage': 'english'});
      expect(encoded, isNot(contains('ConfigSurfacePasswordX9')));
      expect(encoded, isNot(contains(databaseUrl)));
    });

    test('database credential exposes only its reference name', () {
      final config = const DartclawConfig(database: DatabaseConfig(credential: 'database-main', poolSize: 11));
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);

      expect(json['database'], {'url': null, 'credential': 'database-main', 'poolSize': 11, 'ftsLanguage': 'english'});
    });

    test('live-mutable fields read from RuntimeConfig, not DartclawConfig', () {
      // Config says enabled, but runtime says disabled
      final config = const DartclawConfig(
        scheduling: SchedulingConfig(heartbeatEnabled: true),
        workspace: WorkspaceConfig(gitSyncEnabled: true, gitSyncPushEnabled: true),
      );
      final runtime = RuntimeConfig(heartbeatEnabled: false, gitSyncEnabled: false, gitSyncPushEnabled: false);

      final json = serializer.toJson(config, runtime: runtime);

      final heartbeat = (json['scheduling'] as Map)['heartbeat'] as Map;
      expect(heartbeat['enabled'], false);

      final gitSync = (json['workspace'] as Map)['gitSync'] as Map;
      expect(gitSync['enabled'], false);
      expect(gitSync['pushEnabled'], false);
    });

    test('default config serializes scope fields with defaults', () {
      final config = const DartclawConfig.defaults();
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true, gitSyncPushEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      final sessions = json['sessions'] as Map<String, dynamic>;
      expect(sessions['dmScope'], 'per-channel-contact');
      expect(sessions['groupScope'], 'shared');
      expect(sessions['channels'], isEmpty);
    });

    test('config with channel overrides serializes correctly', () {
      final config = DartclawConfig(
        sessions: SessionConfig(
          scopeConfig: SessionScopeConfig(
            dmScope: DmScope.shared,
            groupScope: GroupScope.perMember,
            model: 'sonnet',
            effort: 'medium',
            channels: {
              'signal': const ChannelScopeConfig(
                dmScope: DmScope.perChannelContact,
                groupScope: GroupScope.shared,
                model: 'haiku',
                effort: 'low',
              ),
            },
          ),
        ),
      );
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true, gitSyncPushEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      final sessions = json['sessions'] as Map<String, dynamic>;
      expect(sessions['dmScope'], 'shared');
      expect(sessions['groupScope'], 'per-member');
      expect(sessions['model'], 'sonnet');
      expect(sessions['effort'], 'medium');
      final channels = sessions['channels'] as Map<String, dynamic>;
      expect(channels, hasLength(1));
      final signal = channels['signal'] as Map<String, dynamic>;
      expect(signal['dmScope'], 'per-channel-contact');
      expect(signal['groupScope'], 'shared');
      expect(signal['model'], 'haiku');
      expect(signal['effort'], 'low');
    });

    test('channel override with only one field omits the other', () {
      final config = DartclawConfig(
        sessions: SessionConfig(
          scopeConfig: SessionScopeConfig(
            dmScope: DmScope.perContact,
            groupScope: GroupScope.shared,
            channels: {'whatsapp': const ChannelScopeConfig(groupScope: GroupScope.perMember)},
          ),
        ),
      );
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true, gitSyncPushEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      final sessions = json['sessions'] as Map<String, dynamic>;
      final channels = sessions['channels'] as Map<String, dynamic>;
      final whatsapp = channels['whatsapp'] as Map<String, dynamic>;
      expect(whatsapp.containsKey('dmScope'), isFalse);
      expect(whatsapp['groupScope'], 'per-member');
    });

    test('default config serializes maintenance fields with defaults', () {
      final config = const DartclawConfig.defaults();
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true, gitSyncPushEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      final sessions = json['sessions'] as Map<String, dynamic>;
      final maintenance = sessions['maintenance'] as Map<String, dynamic>;
      expect(maintenance['mode'], 'warn');
      expect(maintenance['pruneAfterDays'], 30);
      expect(maintenance['maxSessions'], 500);
      expect(maintenance['maxDiskMb'], 0);
      expect(maintenance['cronRetentionHours'], 24);
      expect(maintenance['schedule'], '0 3 * * *');
    });

    test('config with custom maintenance values serializes correctly', () {
      final config = DartclawConfig(
        sessions: SessionConfig(
          maintenanceConfig: const SessionMaintenanceConfig(
            mode: MaintenanceMode.enforce,
            pruneAfterDays: 7,
            maxSessions: 100,
            maxDiskMb: 512,
            cronRetentionHours: 48,
            schedule: '0 4 * * *',
          ),
        ),
      );
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true, gitSyncPushEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      final sessions = json['sessions'] as Map<String, dynamic>;
      final maintenance = sessions['maintenance'] as Map<String, dynamic>;
      expect(maintenance['mode'], 'enforce');
      expect(maintenance['pruneAfterDays'], 7);
      expect(maintenance['maxSessions'], 100);
      expect(maintenance['maxDiskMb'], 512);
      expect(maintenance['cronRetentionHours'], 48);
      expect(maintenance['schedule'], '0 4 * * *');
    });

    test('default config serializes context fields with correct defaults', () {
      final config = const DartclawConfig.defaults();
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true, gitSyncPushEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      final context = json['context'] as Map<String, dynamic>;
      expect(
        context.keys,
        unorderedEquals(const [
          'reserveTokens',
          'maxResultBytes',
          'warningThreshold',
          'compactInstructions',
          'identifierPreservation',
          'identifierInstructions',
        ]),
      );
      expect(context['warningThreshold'], 80);
      expect(context['maxResultBytes'], 50 * 1024);
      expect(context['compactInstructions'], isNull);
    });

    test('custom context values serialize to camelCase JSON', () {
      final config = const DartclawConfig(
        context: ContextConfig(
          warningThreshold: 90,
          maxResultBytes: 64 * 1024,
          compactInstructions: 'Preserve all user preferences and task state.',
        ),
      );
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true, gitSyncPushEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      final context = json['context'] as Map<String, dynamic>;
      expect(context['warningThreshold'], 90);
      expect(context['maxResultBytes'], 64 * 1024);
      expect(context['compactInstructions'], 'Preserve all user preferences and task state.');
    });

    test('scheduling.jobs included from config', () {
      final config = DartclawConfig(
        scheduling: SchedulingConfig(
          jobs: [
            {'name': 'test-job', 'schedule': '0 7 * * *', 'prompt': 'hello', 'delivery': 'announce'},
          ],
        ),
      );
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      final scheduling = json['scheduling'] as Map<String, dynamic>;
      final jobs = scheduling['jobs'] as List;
      expect(jobs, hasLength(1));
      expect((jobs[0] as Map)['name'], 'test-job');
    });

    test('google chat config serializes with camelCase keys', () {
      final config = DartclawConfig(
        channels: ChannelConfig(
          channelConfigs: {
            'google_chat': _googleChatChannelConfig(
              const GoogleChatConfig(
                enabled: true,
                serviceAccount: '/tmp/google-service-account.json',
                oauthCredentials: '/tmp/google-oauth-client.json',
                audience: GoogleChatAudienceConfig(
                  mode: GoogleChatAudienceMode.appUrl,
                  value: 'https://example.com/integrations/googlechat',
                ),
                webhookPath: '/integrations/googlechat',
                botUser: 'users/123',
                quoteReplyMode: QuoteReplyMode.native,
                typingIndicatorMode: TypingIndicatorMode.disabled,
                dmAccess: DmAccessMode.allowlist,
                dmAllowlist: [GroupEntry(id: 'spaces/AAA/users/1')],
                groupAccess: GroupAccessMode.open,
                groupAllowlist: [GroupEntry(id: 'spaces/AAA')],
                requireMention: false,
              ),
            ),
          },
        ),
      );
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true, gitSyncPushEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      final channels = json['channels'] as Map<String, dynamic>;
      final googleChat = channels['googleChat'] as Map<String, dynamic>;

      expect(googleChat['enabled'], isTrue);
      expect(googleChat['serviceAccount'], '/tmp/google-service-account.json');
      expect(googleChat['oauthCredentials'], isTrue);
      expect(googleChat['audience'], {'type': 'app-url', 'value': 'https://example.com/integrations/googlechat'});
      expect(googleChat['webhookPath'], '/integrations/googlechat');
      expect(googleChat['botUser'], 'users/123');
      expect(googleChat['quoteReplyMode'], 'native');
      expect(googleChat['typingIndicator'], 'disabled');
      expect(googleChat['dmAccess'], 'allowlist');
      expect(googleChat['dmAllowlist'], ['spaces/AAA/users/1']);
      expect(googleChat['groupAccess'], 'open');
      expect(googleChat['groupAllowlist'], ['spaces/AAA']);
      expect(googleChat['requireMention'], isFalse);
    });

    test('google chat reactionsAuth serializes as disabled by default', () {
      final config = const DartclawConfig.defaults();
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true, gitSyncPushEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      final googleChat = ((json['channels'] as Map<String, dynamic>)['googleChat'] as Map<String, dynamic>);

      expect(googleChat['reactionsAuth'], 'disabled');
    });

    test('google chat reactionsAuth serializes from loaded config', () {
      final config = DartclawConfig.load(
        configPath: 'dartclaw.yaml',
        fileReader: (path) {
          if (path == 'dartclaw.yaml') {
            return '''
channels:
  google_chat:
    reactions_auth: user
''';
          }
          return null;
        },
        env: {'HOME': '/tmp'},
      );
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true, gitSyncPushEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      final googleChat = ((json['channels'] as Map<String, dynamic>)['googleChat'] as Map<String, dynamic>);

      expect(googleChat['reactionsAuth'], 'user');
    });

    test('google chat inline service account is redacted to client email', () {
      final config = DartclawConfig(
        channels: ChannelConfig(
          channelConfigs: {
            'google_chat': _googleChatChannelConfig(
              const GoogleChatConfig(
                enabled: true,
                serviceAccount: '{"type":"service_account","client_email":"chat-bot@example.iam.gserviceaccount.com","private_key":"secret"}',
                audience: GoogleChatAudienceConfig(mode: GoogleChatAudienceMode.projectNumber, value: '123456789'),
              ),
            ),
          },
        ),
      );
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true, gitSyncPushEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      final channels = json['channels'] as Map<String, dynamic>;
      final googleChat = channels['googleChat'] as Map<String, dynamic>;

      expect(googleChat['serviceAccount'], 'chat-bot@example.iam.gserviceaccount.com');
    });

    test('google chat feedback config serializes when enabled', () {
      final config = DartclawConfig.load(
        configPath: 'dartclaw.yaml',
        fileReader: (path) {
          if (path == 'dartclaw.yaml') {
            return '''
channels:
  google_chat:
    feedback:
      enabled: true
      min_feedback_delay: 2s
      status_interval: 30s
      status_style: minimal
''';
          }
          return null;
        },
        env: {'HOME': '/tmp'},
      );
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true, gitSyncPushEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      final feedback =
          ((json['channels'] as Map<String, dynamic>)['googleChat'] as Map<String, dynamic>)['feedback']
              as Map<String, dynamic>;

      expect(feedback['enabled'], isTrue);
      expect(feedback['statusStyle'], 'minimal');
      expect(feedback['minFeedbackDelay'], anyOf(2, '2s', const Duration(seconds: 2)));
      expect(feedback['statusInterval'], anyOf(30, '30s', const Duration(seconds: 30)));
    });

    test('whatsapp config serializes from parsed typed config', () {
      final config = DartclawConfig(
        channels: const ChannelConfig(
          channelConfigs: {
            'whatsapp': {
              'enabled': 'yes',
              'dm_access': 'invalid',
              'group_access': 'invalid',
              'require_mention': 'invalid',
            },
          },
        ),
      );
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true, gitSyncPushEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      final channels = json['channels'] as Map<String, dynamic>;
      final whatsapp = channels['whatsapp'] as Map<String, dynamic>;

      expect(whatsapp['enabled'], isFalse);
      expect(whatsapp['dmAccess'], 'pairing');
      expect(whatsapp['groupAccess'], 'disabled');
      expect(whatsapp['requireMention'], isTrue);
    });

    test('signal config serializes from parsed typed config', () {
      final config = DartclawConfig(
        channels: const ChannelConfig(
          channelConfigs: {
            'signal': {
              'enabled': 'yes',
              'dm_access': 'invalid',
              'group_access': 'invalid',
              'require_mention': 'invalid',
            },
          },
        ),
      );
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true, gitSyncPushEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      final channels = json['channels'] as Map<String, dynamic>;
      final signal = channels['signal'] as Map<String, dynamic>;

      expect(signal['enabled'], isFalse);
      expect(signal['dmAccess'], 'allowlist');
      expect(signal['groupAccess'], 'disabled');
      expect(signal['requireMention'], isTrue);
    });

    test('governance turn limits serialize nested budgets', () {
      final config = DartclawConfig.load(
        configPath: 'dartclaw.yaml',
        fileReader: (path) {
          if (path == 'dartclaw.yaml') {
            return '''
governance:
  turn_limits:
    stall_timeout: 45s
    stall_action: cancel
    turn_timeout: 900s
''';
          }
          return null;
        },
        env: {'HOME': '/tmp'},
      );
      final runtime = RuntimeConfig(heartbeatEnabled: true, gitSyncEnabled: true, gitSyncPushEnabled: true);

      final json = serializer.toJson(config, runtime: runtime);
      final turnLimits = ((json['governance'] as Map<String, dynamic>)['turnLimits']) as Map<String, dynamic>;

      expect(turnLimits['stallAction'], 'cancel');
      expect(turnLimits['stallTimeout'], anyOf(45, '45s', const Duration(seconds: 45)));
      expect(turnLimits['turnTimeout'], anyOf(900, '900s', const Duration(seconds: 900)));
    });
  });

  group('ConfigSerializer.metaJson', () {
    test('contains all ConfigMeta entries', () {
      final meta = serializer.metaJson();
      expect(meta.length, ConfigMeta.fields.length);
      for (final path in ConfigMeta.fields.keys) {
        expect(meta.containsKey(path), isTrue, reason: 'Missing field: $path');
      }
    });

    test('selected metadata entries expose constraints and flags', () {
      final meta = serializer.metaJson();
      expect(meta.containsKey('guard_audit.max_entries'), isFalse);
      expect(meta.containsKey('memory_max_bytes'), isFalse);

      final cases = [
        (path: 'port', expected: {'type': 'int', 'mutable': 'restart', 'min': 1, 'max': 65535}),
        (path: 'guard_audit.max_retention_days', expected: {'type': 'int', 'mutable': 'restart', 'min': 0, 'max': 365}),
        (path: 'tasks.artifact_retention_days', expected: {'type': 'int', 'mutable': 'restart', 'min': 0, 'max': 3650}),
        (path: 'memory.max_bytes', expected: {'type': 'int', 'mutable': 'restart', 'min': 1}),
        (
          path: 'logging.level',
          expected: {
            'type': 'enum',
            'allowedValues': ['FINE', 'INFO', 'WARNING', 'SEVERE'],
          },
        ),
        (path: 'scheduling.heartbeat.enabled', expected: {'type': 'bool', 'mutable': 'live'}),
        (path: 'scheduling.heartbeat.interval_minutes', expected: {'mutable': 'restart', 'min': 1, 'max': 1440}),
        (
          path: 'workspace.git_sync.interval_minutes',
          expected: {'type': 'int', 'mutable': 'restart', 'min': 1, 'max': 1440},
        ),
        (path: 'sessions.reset_hour', expected: {'mutable': 'reloadable'}),
        (path: 'sessions.dm_scope', expected: {'mutable': 'live'}),
        (path: 'sessions.maintenance.mode', expected: {'mutable': 'restart'}),
        (path: 'agent.model', expected: {'nullable': true}),
        (path: 'gateway.auth_mode', expected: {'mutable': 'readonly'}),
      ];

      for (final testCase in cases) {
        final entry = meta[testCase.path] as Map<String, dynamic>;
        for (final expectedEntry in testCase.expected.entries) {
          expect(entry[expectedEntry.key], expectedEntry.value, reason: testCase.path);
        }
      }

      expect((meta['port'] as Map<String, dynamic>).containsKey('nullable'), isFalse);
    });

    test('every field entry carries a non-blank description', () {
      final meta = serializer.metaJson();
      for (final entry in meta.entries) {
        final description = (entry.value as Map<String, dynamic>)['description'];
        expect(description, isA<String>(), reason: entry.key);
        expect((description as String).trim(), isNotEmpty, reason: entry.key);
      }
      expect((meta['port'] as Map<String, dynamic>)['description'], ConfigMeta.fields['port']!.description);
    });

    test('every serialized leaf under a registered section is itself registered', () {
      // Guards the partly-registered section that neither a per-key nor a
      // per-section check catches: alerts.targets/routes were emitted here for
      // releases while ConfigMeta knew only the three alerts scalars.
      const emittedButUnregistered = {
        // The top-level mirror of the deprecated memory_max_bytes alias. The
        // field itself is registered as memory.max_bytes.
        'memoryMaxBytes',
      };

      final runtime = RuntimeConfig(heartbeatEnabled: false, gitSyncEnabled: false, gitSyncPushEnabled: false);
      final json = serializer.toJson(const DartclawConfig.defaults(), runtime: runtime);

      final leaves = <String>[];
      void walk(String prefix, Map<String, dynamic> map) {
        for (final entry in map.entries) {
          final path = prefix.isEmpty ? entry.key : '$prefix.${entry.key}';
          final value = entry.value;
          if (value is Map<String, dynamic> && value.isNotEmpty) {
            walk(path, value);
          } else {
            leaves.add(path);
          }
        }
      }

      walk('', json);

      // An enclosing entry shape resolves a leaf only when it names it — a
      // shape that merely exists would make the whole section unfailable.
      Map<String, EntryFieldMeta> entryFields(ConfigEntryShape? shape) => switch (shape) {
        ObjectEntry(:final fields) => {
          ...fields,
          for (final field in fields.entries)
            ...entryFields(field.value.entry).map((key, value) => MapEntry('${field.key}.$key', value)),
        },
        ValueEntry() || OpaqueEntry() || null => const {},
      };

      bool resolves(String jsonKey) {
        if (ConfigMeta.byJsonKey.containsKey(jsonKey)) return true;
        // A section serialized as null (an absent optional block) walks as a
        // leaf; it is answerable when its own leaves are registered.
        if (ConfigMeta.byJsonKey.keys.any((key) => key.startsWith('$jsonKey.'))) return true;
        final segments = jsonKey.split('.');
        for (var length = segments.length - 1; length > 0; length--) {
          final meta = ConfigMeta.byJsonKey[segments.take(length).join('.')];
          if (meta == null) continue;
          final shape = meta.entry;
          if (shape == null) return false;
          final relative = meta.type == ConfigFieldType.objectMap
              ? segments.skip(length + 1).join('.')
              : segments.skip(length).join('.');
          return switch (shape) {
            // An opaque shape names no field, so it answers for the entry
            // itself and for no descendant.
            OpaqueEntry() => relative.isEmpty,
            ValueEntry() => relative.isEmpty,
            ObjectEntry() => relative.isEmpty || entryFields(shape).containsKey(relative),
          };
        }
        return false;
      }

      expect(resolves('channels.whatsapp.notAKey'), isFalse);
      expect(resolves('channels.discord.enabled'), isFalse);

      final unregistered = leaves.where((leaf) => !emittedButUnregistered.contains(leaf) && !resolves(leaf)).toSet();
      expect(unregistered, isEmpty, reason: 'serialized leaves absent from ConfigMeta: $unregistered');
    });

    test('github metadata is exposed for typed config fields', () {
      final meta = serializer.metaJson();
      expect((meta['github.enabled'] as Map<String, dynamic>)['type'], 'bool');
      expect((meta['github.webhook_secret'] as Map<String, dynamic>)['nullable'], true);
      expect((meta['github.webhook_path'] as Map<String, dynamic>)['mutable'], 'restart');
      expect((meta['github.triggers'] as Map<String, dynamic>)['type'], 'object[]');
    });
  });

  group('ConfigSerializer.toJson — alerts section', () {
    test('alerts section reflects default and configured values', () {
      final runtime = RuntimeConfig(heartbeatEnabled: false, gitSyncEnabled: false, gitSyncPushEnabled: false);

      final defaults =
          serializer.toJson(const DartclawConfig.defaults(), runtime: runtime)['alerts'] as Map<String, dynamic>;
      expect(defaults['enabled'], isFalse);
      expect(defaults['cooldownSeconds'], 300);
      expect(defaults['burstThreshold'], 5);
      expect(defaults['targets'], isEmpty);
      expect(defaults['routes'], isEmpty);

      final configured =
          serializer.toJson(
                DartclawConfig(
                  alerts: AlertsConfig(
                    enabled: true,
                    cooldownSeconds: 120,
                    burstThreshold: 3,
                    targets: const [
                      AlertTarget(channel: 'whatsapp', recipient: '+1234'),
                      AlertTarget(channel: 'signal', recipient: '+5678'),
                    ],
                    routes: const {
                      'guard_block': ['0'],
                      'compaction': ['*'],
                    },
                  ),
                ),
                runtime: runtime,
              )['alerts']
              as Map<String, dynamic>;
      expect(configured['enabled'], isTrue);
      expect(configured['cooldownSeconds'], 120);
      expect(configured['burstThreshold'], 3);

      final targets = configured['targets'] as List<dynamic>;
      expect(targets, hasLength(2));
      expect(targets[0], {'channel': 'whatsapp', 'recipient': '+1234'});
      expect(targets[1], {'channel': 'signal', 'recipient': '+5678'});

      final routes = configured['routes'] as Map<String, dynamic>;
      expect(routes['guard_block'], ['0']);
      expect(routes['compaction'], ['*']);
    });
  });
}

Map<String, dynamic> _googleChatChannelConfig(GoogleChatConfig config) => {
  'enabled': config.enabled,
  if (config.serviceAccount != null) 'service_account': config.serviceAccount,
  if (config.oauthCredentials != null) 'oauth_credentials': config.oauthCredentials,
  if (config.audience != null)
    'audience': {
      'type': switch (config.audience!.mode) {
        GoogleChatAudienceMode.appUrl => 'app-url',
        GoogleChatAudienceMode.projectNumber => 'project-number',
      },
      'value': config.audience!.value,
    },
  'webhook_path': config.webhookPath,
  if (config.botUser != null) 'bot_user': config.botUser,
  'quote_reply': config.quoteReplyMode.name,
  'typing_indicator': config.typingIndicatorMode.name,
  'dm_access': config.dmAccess.name,
  'dm_allowlist': config.dmIds,
  'group_access': config.groupAccess.name,
  'group_allowlist': config.groupIds,
  'require_mention': config.requireMention,
};
