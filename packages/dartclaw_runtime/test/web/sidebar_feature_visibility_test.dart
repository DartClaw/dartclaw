import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/web/page_registry.dart';
import 'package:dartclaw_runtime/src/web/sidebar_feature_visibility.dart';
import 'package:dartclaw_runtime/src/web/system_pages.dart';
import 'package:test/test.dart';

import '../test_utils.dart';

void main() {
  group('computeSidebarFeatureVisibility', () {
    test('dev.yaml keeps the core Health dashboard visible', () async {
      final config = DartclawConfig.load(configPath: await resolveWorkspacePath('examples', 'dev.yaml'));
      final visibility = _visibilityForConfig(config);
      final registry = PageRegistry();

      registerSystemDashboardPages(
        registry,
        showMemory: visibility.showMemory,
        showScheduling: visibility.showScheduling,
        hasTaskService: true,
      );

      expect(visibility.showChannels, isFalse);
      expect(_labels(registry), ['Health', 'Settings', 'Knowledge', 'Runs']);
    });

    test('personal-assistant.yaml keeps Health, Settings, and Scheduling on real startup inputs', () async {
      final config = DartclawConfig.load(configPath: await resolveWorkspacePath('examples', 'personal-assistant.yaml'));
      final visibility = _visibilityForConfig(config);
      final registry = PageRegistry();

      registerSystemDashboardPages(
        registry,
        showMemory: visibility.showMemory,
        showScheduling: visibility.showScheduling,
        hasTaskService: true,
      );

      expect(visibility.showChannels, isFalse);
      expect(_labels(registry), ['Health', 'Settings', 'Knowledge', 'Scheduling', 'Runs']);
    });

    test('production.yaml enables the full system nav on real startup inputs', () async {
      final config = DartclawConfig.load(configPath: await resolveWorkspacePath('examples', 'production.yaml'));
      final visibility = _visibilityForConfig(config);
      final registry = PageRegistry();

      registerSystemDashboardPages(
        registry,
        showMemory: visibility.showMemory,
        showScheduling: visibility.showScheduling,
        hasTaskService: true,
      );

      expect(visibility.showChannels, isFalse);
      expect(_labels(registry), ['Health', 'Settings', 'Memory', 'Knowledge', 'Scheduling', 'Runs']);
    });

    test('config-free callers do not infer a workspace', () {
      final visibility = computeSidebarFeatureVisibility(hasChannels: false);
      final registry = PageRegistry();

      registerSystemDashboardPages(
        registry,
        showMemory: visibility.showMemory,
        showScheduling: visibility.showScheduling,
        hasTaskService: true,
      );

      expect(_labels(registry), ['Health', 'Settings', 'Knowledge', 'Runs']);
    });

    test('Memory follows container and enabled-channel entry points, Slack included', () {
      const containerOnly = DartclawConfig(container: ContainerConfig(enabled: true));
      DartclawConfig channel(String type, {required bool enabled}) => DartclawConfig(
        channels: ChannelConfig(
          channelConfigs: {
            type: {'enabled': enabled},
          },
        ),
      );

      expect(_visibilityForConfig(containerOnly).showMemory, isTrue);
      for (final type in ['whatsapp', 'signal', 'google_chat', 'slack']) {
        expect(_visibilityForConfig(channel(type, enabled: true)).showMemory, isTrue, reason: type);
        expect(_visibilityForConfig(channel(type, enabled: false)).showMemory, isFalse, reason: type);
      }
    });
  });
}

SidebarFeatureVisibility _visibilityForConfig(DartclawConfig config, {bool hasChannels = false}) {
  return computeSidebarFeatureVisibility(
    config: config,
    hasChannels: hasChannels,
    schedulingJobs: config.scheduling.jobs,
  );
}

List<String> _labels(PageRegistry registry) {
  return registry.navItems(activePage: '').map((item) => item.label).toList();
}
