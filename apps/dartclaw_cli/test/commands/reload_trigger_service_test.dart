import 'dart:async';
import 'dart:io';

import 'package:dartclaw_acp/dartclaw_acp.dart';
import 'package:dartclaw_cli/src/commands/config_loader.dart';
import 'package:dartclaw_cli/src/commands/reload_trigger_service.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:fake_async/fake_async.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

// Simple test double for ConfigNotifier that tracks reload() calls.
class _TrackingConfigNotifier extends ConfigNotifier {
  final List<DartclawConfig> reloadCalls = [];

  new(super.initial, {super.platformCapabilities});

  @override
  ConfigDelta? reload(DartclawConfig newConfig) {
    final delta = super.reload(newConfig);
    reloadCalls.add(newConfig);
    return delta;
  }
}

/// Debounce window for the real-filesystem coalescing test — wide enough that
/// its five writes cannot straddle it under load.
const _debounceMs = 1000;

DartclawConfig _defaultConfig() => DartclawConfig.load(env: const {}, fileReader: (_) => null);

void main() {
  group('ReloadTriggerService', () {
    late _TrackingConfigNotifier notifier;
    late DartclawConfig config;
    late DartclawConfig newConfig;
    late int loaderCallCount;
    late DartclawConfig Function() loader;

    setUp(() {
      ensureGitHubWebhookConfigRegistered();
      config = _defaultConfig();
      newConfig = _defaultConfig();
      notifier = _TrackingConfigNotifier(config);
      loaderCallCount = 0;
      loader = () {
        loaderCallCount++;
        return newConfig;
      };
    });

    tearDown(DartclawConfig.clearExtensionParsers);

    group('mode: off', () {
      test('start() registers no subscriptions or unsupported-capability warning', () async {
        final records = <LogRecord>[];
        final logSub = Logger.root.onRecord.listen(records.add);
        addTearDown(logSub.cancel);
        var signalWatchCalls = 0;
        final svc = ReloadTriggerService(
          configPath: '/tmp/dartclaw.yaml',
          notifier: notifier,
          reloadConfig: const ReloadConfig(mode: 'off'),
          configLoader: loader,
          platformCapabilities: PlatformCapabilities(operatingSystem: 'windows'),
          sigusr1Watch: () {
            signalWatchCalls++;
            return const Stream.empty();
          },
        );
        svc.start();
        await Future<void>.delayed(Duration.zero);
        expect(loaderCallCount, 0);
        expect(signalWatchCalls, 0);
        expect(records.where((record) => record.error is UnsupportedCapabilityError), isEmpty);
        svc.dispose();
      });

      test('dispose() is idempotent when nothing was started', () {
        final svc = ReloadTriggerService(
          configPath: '/tmp/dartclaw.yaml',
          notifier: notifier,
          reloadConfig: const ReloadConfig(mode: 'off'),
          configLoader: loader,
        );
        svc.dispose();
        svc.dispose();
      });
    });

    group('doReload() — core reload path', () {
      test('calls configLoader and ConfigNotifier.reload() on success', () async {
        final svc = ReloadTriggerService(
          configPath: '/tmp/dartclaw.yaml',
          notifier: notifier,
          reloadConfig: const ReloadConfig(mode: 'signal'),
          configLoader: loader,
        );

        await svc.doReload();

        expect(loaderCallCount, 1);
        expect(notifier.reloadCalls, hasLength(1));
      });

      test('the default production loader primes a valid ACP section', () async {
        final tempDir = Directory.systemTemp.createTempSync('reload_acp_default_');
        addTearDown(() => tempDir.deleteSync(recursive: true));
        final configFile = File('${tempDir.path}/dartclaw.yaml')
          ..writeAsStringSync('''
harness:
  acp:
    agents:
      goose:
        binary: goose
        runs_unguarded_on_host: true
''');
        final svc = ReloadTriggerService(
          configPath: configFile.path,
          notifier: notifier,
          reloadConfig: const ReloadConfig(mode: 'signal'),
        );

        await svc.doReload();

        // The loaded config, not `notifier.current`: `harness` is restart-tier,
        // so a reload that changes nothing reloadable leaves the active config
        // in place and reports the section as restart-required instead.
        expect(notifier.reloadCalls, hasLength(1));
        expect(acpConfigFor(notifier.reloadCalls.single).agents, contains('goose'));
        expect(notifier.restartRequiredSections, contains('harness'));
      });

      test('invalid reload keeps active config and logs the failure', () async {
        final records = <LogRecord>[];
        final logSub = Logger.root.onRecord.listen(records.add);
        addTearDown(logSub.cancel);
        final activeConfig = notifier.current;
        final svc = ReloadTriggerService(
          configPath: '/tmp/dartclaw.yaml',
          notifier: notifier,
          reloadConfig: const ReloadConfig(mode: 'signal'),
          configLoader: () => throw const FormatException('malformed YAML'),
        );

        await expectLater(svc.doReload(), completes);

        expect(notifier.current, same(activeConfig));
        expect(notifier.reloadCalls, isEmpty);
        expect(records.map((record) => record.message), contains(contains('config reload failed')));
      });

      test('an unparseable ACP section loaded through the production primer is refused', () async {
        final records = <LogRecord>[];
        final logSub = Logger.root.onRecord.listen(records.add);
        addTearDown(logSub.cancel);
        final activeConfig = notifier.current;
        final svc = ReloadTriggerService(
          configPath: '/tmp/dartclaw.yaml',
          notifier: notifier,
          reloadConfig: const ReloadConfig(mode: 'signal'),
          configLoader: () => loadCliConfig(
            fileReader: (_) => '''
harness:
  acp:
    agents:
      goose:
        args: [acp]
''',
            harnessSectionPrimers: {'acp': acpConfigFor},
          ),
        );

        await expectLater(svc.doReload(), completes);

        expect(notifier.current, same(activeConfig));
        expect(notifier.reloadCalls, isEmpty);
        expect(
          records.map((record) => record.message),
          contains(contains('harness.acp.agents.goose missing "binary"')),
        );
      });

      for (final testCase in const [
        (
          name: 'warning-backed validation failure',
          yaml: 'gateway:\n  reload:\n    mode: invalid\n',
          diagnostic: 'Invalid gateway.reload.mode',
        ),
        (name: 'malformed YAML', yaml: 'gateway:\n  reload: [invalid\n', diagnostic: 'YAML parse error'),
        (
          name: 'type-invalid reload value',
          yaml: 'gateway:\n  reload:\n    debounce_ms: invalid\n',
          diagnostic: 'Invalid type for debounce_ms',
        ),
      ]) {
        test('${testCase.name} keeps the active config', () async {
          final tempDir = Directory.systemTemp.createTempSync('reload_validation_');
          addTearDown(() => tempDir.deleteSync(recursive: true));
          final configFile = File('${tempDir.path}/dartclaw.yaml')..writeAsStringSync(testCase.yaml);
          final records = <LogRecord>[];
          final logSub = Logger.root.onRecord.listen(records.add);
          addTearDown(logSub.cancel);
          final activeConfig = notifier.current;
          final svc = ReloadTriggerService(
            configPath: configFile.path,
            notifier: notifier,
            reloadConfig: const ReloadConfig(mode: 'signal'),
          );

          await expectLater(svc.doReload(), completes);

          expect(notifier.current, same(activeConfig));
          expect(notifier.reloadCalls, isEmpty);
          expect(records.map((record) => record.message), contains(contains(testCase.diagnostic)));
        });
      }

      test('legacy-key advisories do not block reload', () async {
        final tempDir = Directory.systemTemp.createTempSync('reload_deprecation_');
        addTearDown(() => tempDir.deleteSync(recursive: true));
        final configFile = File('${tempDir.path}/dartclaw.yaml')
          ..writeAsStringSync('automation:\n  scheduled_tasks: []\n');
        final svc = ReloadTriggerService(
          configPath: configFile.path,
          notifier: notifier,
          reloadConfig: const ReloadConfig(mode: 'signal'),
        );

        await svc.doReload();

        expect(notifier.reloadCalls, hasLength(1));
        expect(
          notifier.reloadCalls.single.warnings,
          anyElement(allOf(contains('automation.scheduled_tasks'), contains('scheduling.jobs'))),
        );
      });

      test('accepted full-access advisory is logged before reload', () async {
        final tempDir = Directory.systemTemp.createTempSync('reload_full_access_');
        addTearDown(() => tempDir.deleteSync(recursive: true));
        final configFile = File('${tempDir.path}/dartclaw.yaml')
          ..writeAsStringSync('providers:\n  claude:\n    executable: claude\n    approval: never\n');
        final records = <LogRecord>[];
        final logSub = Logger.root.onRecord.listen(records.add);
        addTearDown(logSub.cancel);
        final svc = ReloadTriggerService(
          configPath: configFile.path,
          notifier: notifier,
          reloadConfig: const ReloadConfig(mode: 'signal'),
        );

        await svc.doReload();

        expect(
          notifier.reloadCalls,
          hasLength(1),
          reason: records.map((record) => '${record.level.name}: ${record.message}').join('\n'),
        );
        expect(
          records.map((record) => record.message),
          anyElement(allOf(contains('advisory'), contains('approval is "never"'), contains('fully trusted'))),
        );
      });

      test('accepted project-path advisory does not block a valid reload', () async {
        final tempDir = Directory.systemTemp.createTempSync('reload_advisory_');
        addTearDown(() => tempDir.deleteSync(recursive: true));
        final missingProjectPath = '${tempDir.path}/missing-project';
        final configFile = File('${tempDir.path}/dartclaw.yaml')
          ..writeAsStringSync(
            'concurrency:\n'
            '  max_parallel_turns: 7\n'
            'projects:\n'
            '  local:\n'
            '    localPath: "$missingProjectPath"\n',
          );
        final svc = ReloadTriggerService(
          configPath: configFile.path,
          notifier: notifier,
          reloadConfig: const ReloadConfig(mode: 'signal'),
        );

        await svc.doReload();

        expect(notifier.reloadCalls, hasLength(1));
        expect(notifier.reloadCalls.single.server.maxParallelTurns, 7);
        expect(notifier.reloadCalls.single.warnings, anyElement(contains('accepting')));
        expect(notifier.reloadCalls.single.reloadBlockingWarnings, isEmpty);
      });

      test('an unregistered section keeps the running config instead of taking the process down', () async {
        final tempDir = Directory.systemTemp.createTempSync('reload_unregistered_section_');
        addTearDown(() => tempDir.deleteSync(recursive: true));
        final configFile = File('${tempDir.path}/dartclaw.yaml')
          ..writeAsStringSync(
            'concurrency:\n'
            '  max_parallel_turns: 8\n'
            'custom_plugin:\n'
            '  enabled: true\n',
          );
        final svc = ReloadTriggerService(
          configPath: configFile.path,
          notifier: notifier,
          reloadConfig: const ReloadConfig(mode: 'signal'),
        );

        await svc.doReload();

        // A fatal parse must not propagate out of a reload: the edit is refused
        // and the server stays on the config it is already running.
        expect(notifier.reloadCalls, isEmpty);
      });

      test('invalid GitHub webhook config keeps the active config', () async {
        final tempDir = Directory.systemTemp.createTempSync('reload_github_validation_');
        addTearDown(() => tempDir.deleteSync(recursive: true));
        final configFile = File('${tempDir.path}/dartclaw.yaml')..writeAsStringSync('github:\n  enabled: true\n');
        final activeConfig = notifier.current;
        final svc = ReloadTriggerService(
          configPath: configFile.path,
          notifier: notifier,
          reloadConfig: const ReloadConfig(mode: 'signal'),
        );

        await svc.doReload();

        expect(notifier.current, same(activeConfig));
        expect(notifier.reloadCalls, isEmpty);
      });

      test('native Windows rejects container isolation enabled by reload', () async {
        final tempDir = Directory.systemTemp.createTempSync('reload_windows_container_');
        addTearDown(() => tempDir.deleteSync(recursive: true));
        final configFile = File('${tempDir.path}/dartclaw.yaml')..writeAsStringSync('container:\n  enabled: true\n');
        final activeConfig = notifier.current;
        notifier = _TrackingConfigNotifier(
          activeConfig,
          platformCapabilities: PlatformCapabilities(operatingSystem: 'windows'),
        );
        final svc = ReloadTriggerService(
          configPath: configFile.path,
          notifier: notifier,
          reloadConfig: const ReloadConfig(mode: 'auto'),
          platformCapabilities: PlatformCapabilities(operatingSystem: 'windows'),
        );

        await svc.doReload();

        expect(notifier.current, same(activeConfig));
        expect(notifier.reloadCalls, isEmpty);
      });

      test('doReload logs info when no reloadable changes detected', () async {
        // Config is same as current — no changes.
        final svc = ReloadTriggerService(
          configPath: '/tmp/dartclaw.yaml',
          notifier: notifier,
          reloadConfig: const ReloadConfig(mode: 'signal'),
          configLoader: () => config, // returns the same config
        );

        // Should complete without error even when delta is null.
        await svc.doReload();

        expect(notifier.reloadCalls, hasLength(1));
      });

      test('doReload names the restart-required sections a delta cannot report', () async {
        // A restart-tier-only edit produces no delta, so the summary alone read
        // as "nothing changed" while the new values sat waiting on a restart.
        final records = <LogRecord>[];
        final logSub = Logger.root.onRecord.listen(records.add);
        addTearDown(logSub.cancel);
        final restartTierNotifier = _TrackingConfigNotifier(const DartclawConfig());
        final svc = ReloadTriggerService(
          configPath: '/tmp/dartclaw.yaml',
          notifier: restartTierNotifier,
          reloadConfig: const ReloadConfig(mode: 'signal'),
          configLoader: () => const DartclawConfig(governance: GovernanceConfig(queueStrategy: QueueStrategy.fair)),
        );

        await svc.doReload();

        expect(
          records.map((record) => record.message),
          contains(allOf(contains('restart required for'), contains('governance'))),
        );
      });
    });

    group('mode: signal', () {
      test('unsupported signal reload reports the structured capability error', () async {
        final records = <LogRecord>[];
        final logSub = Logger.root.onRecord.listen(records.add);
        addTearDown(logSub.cancel);
        var signalWatchCalls = 0;
        final svc = ReloadTriggerService(
          configPath: '/tmp/dartclaw.yaml',
          notifier: notifier,
          reloadConfig: const ReloadConfig(mode: 'signal'),
          configLoader: loader,
          platformCapabilities: PlatformCapabilities(operatingSystem: 'windows'),
          sigusr1Watch: () {
            signalWatchCalls++;
            return const Stream.empty();
          },
        );

        svc.start();
        await Future<void>.delayed(Duration.zero);

        expect(signalWatchCalls, 0);
        final error = records.map((record) => record.error).whereType<UnsupportedCapabilityError>().single;
        expect(error.capability, contains('signal-based config reload'));
        expect(error.attemptedContext, contains('signal'));
        expect(error.remediation, allOf(contains('auto'), contains('file-watch')));
        svc.dispose();
      });

      test('available POSIX signals register the SIGUSR1 subscription', () {
        var signalWatchCalls = 0;
        final svc = ReloadTriggerService(
          configPath: '/tmp/dartclaw.yaml',
          notifier: notifier,
          reloadConfig: const ReloadConfig(mode: 'signal'),
          configLoader: loader,
          platformCapabilities: PlatformCapabilities(operatingSystem: 'linux'),
          sigusr1Watch: () {
            signalWatchCalls++;
            return const Stream.empty();
          },
        );
        expect(() => svc.start(), returnsNormally);
        expect(signalWatchCalls, 1);
        svc.dispose();
      });
    });

    group('mode: auto — file-watch integration', () {
      late Directory tempDir;
      late File configFile;

      setUp(() {
        tempDir = Directory.systemTemp.createTempSync('reload_trigger_test_');
        configFile = File('${tempDir.path}/dartclaw.yaml');
        // Do NOT write configFile here — each test writes as needed to avoid
        // spurious filesystem events that arrive after watch() starts.
      });

      tearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      test('Windows file-watch applies an atomic config change without restart', () async {
        configFile.writeAsStringSync('# initial\n');
        newConfig = config.copyWith(server: const ServerConfig(maxParallelTurns: 7));
        final records = <LogRecord>[];
        final logSub = Logger.root.onRecord.listen(records.add);
        addTearDown(logSub.cancel);
        final svc = ReloadTriggerService(
          configPath: configFile.path,
          notifier: notifier,
          reloadConfig: const ReloadConfig(mode: 'auto', debounceMs: 100),
          configLoader: loader,
          platformCapabilities: PlatformCapabilities(operatingSystem: 'windows'),
        );
        addTearDown(svc.dispose);
        await _saveWithWatcher(svc, configFile, () {
          final tempFile = File('${tempDir.path}/dartclaw.yaml.tmp');
          tempFile.writeAsStringSync('# updated\n');
          tempFile.renameSync(configFile.path);
        });

        await _waitForCount(() => loaderCallCount, 1);

        expect(loaderCallCount, greaterThanOrEqualTo(1));
        expect(notifier.current.server.maxParallelTurns, 7);
        expect(records.map((record) => record.message), contains(contains('changed sections: server.*')));
      });

      test('events for unrelated files in parent directory are ignored', () async {
        final svc = ReloadTriggerService(
          configPath: configFile.path,
          notifier: notifier,
          reloadConfig: const ReloadConfig(mode: 'auto', debounceMs: 100),
          configLoader: loader,
        );
        svc.start();

        // Write to a different file — must not trigger a reload.
        File('${tempDir.path}/other.yaml').writeAsStringSync('# other\n');

        await Future<void>.delayed(const Duration(milliseconds: 300));

        expect(loaderCallCount, 0);
        svc.dispose();
      });

      test('rapid successive saves trigger one debounced live reload', () async {
        final svc = ReloadTriggerService(
          configPath: configFile.path,
          notifier: notifier,
          // 1s window: the 5 writes below span ~100ms, so they stay inside it even
          // when load stretches the gaps. A window near the write span would let a
          // straddled gap fire the timer twice and legitimately produce 2 reloads.
          reloadConfig: const ReloadConfig(mode: 'auto', debounceMs: _debounceMs),
          configLoader: loader,
        );
        addTearDown(svc.dispose);
        await _saveWithWatcher(svc, configFile, () async {
          for (var i = 0; i < 5; i++) {
            configFile.writeAsStringSync('# update $i\n');
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        });

        await _waitForCount(() => loaderCallCount, 1);
        // 2x the debounce: one full window to catch a second cycle, plus an equal
        // allowance for late watch delivery. Anything <= the debounce would let a
        // second reload land unobserved and the assertion would prove nothing.
        final settled = await _waitForStableCount(
          () => loaderCallCount,
          quiet: const Duration(milliseconds: _debounceMs * 2),
        );

        // Coalescing is the subject: 5 writes inside one debounce window must
        // produce exactly one reload on the real ReloadTriggerService. Waiting
        // for quiescence rather than a fixed settle removes the false-green
        // window a fixed wait leaves — it will now see a second reload instead
        // of finishing before it arrives. reloadCalls also proves the loader
        // reached the notifier — a loader count alone would not, since an
        // invalid reload increments it and stops short.
        expect(settled, 1);
        expect(notifier.reloadCalls, contains(same(newConfig)));
      });

      test('atomic-save rename to config filename triggers reload after debounce', () async {
        configFile.writeAsStringSync('# initial\n');

        final svc = ReloadTriggerService(
          configPath: configFile.path,
          notifier: notifier,
          reloadConfig: const ReloadConfig(mode: 'auto', debounceMs: 100),
          configLoader: loader,
        );
        addTearDown(svc.dispose);
        await _saveWithWatcher(svc, configFile, () {
          final tempFile = File('${tempDir.path}/dartclaw.yaml.tmp');
          tempFile.writeAsStringSync('# renamed update\n');
          tempFile.renameSync(configFile.path);
        });

        await _waitForCount(() => loaderCallCount, 1);

        // Asserts the reached effect, not the poll's own exit condition: a
        // rename can surface as more than one watch event, so the reload count
        // is not deterministic here.
        expect(notifier.reloadCalls, contains(same(newConfig)));
      });

      test('dispose() during pending debounce cancels timer — no reload fires', () async {
        final svc = ReloadTriggerService(
          configPath: configFile.path,
          notifier: notifier,
          reloadConfig: const ReloadConfig(mode: 'auto', debounceMs: 300),
          configLoader: loader,
        );
        svc.start();

        configFile.writeAsStringSync('# updated\n');
        // Dispose before debounce fires.
        await Future<void>.delayed(const Duration(milliseconds: 50));
        svc.dispose();

        await Future<void>.delayed(const Duration(milliseconds: 500));

        expect(loaderCallCount, 0);
      });

      test('Windows file-watch setup failure reports that reload remains unavailable', () async {
        final records = <LogRecord>[];
        final logSub = Logger.root.onRecord.listen(records.add);
        addTearDown(logSub.cancel);
        const badPath = '/nonexistent_dartclaw_test_dir_12345/dartclaw.yaml';
        final svc = ReloadTriggerService(
          configPath: badPath,
          notifier: notifier,
          reloadConfig: const ReloadConfig(mode: 'auto', debounceMs: 100),
          configLoader: loader,
          platformCapabilities: PlatformCapabilities(operatingSystem: 'windows'),
          fileWatch: (_) => Stream.error(const FileSystemException('not found')),
        );
        expect(() => svc.start(), returnsNormally);
        await Future<void>.delayed(Duration.zero);
        expect(records.map((record) => record.message), contains(contains('config reload remains unavailable')));
        expect(records.map((record) => record.message).join('\n'), isNot(contains('SIGUSR1-only')));
        svc.dispose();
      });
    });

    group('debounce coalescing via fake_async', () {
      test('5 events within debounce window produce exactly 1 reload', () {
        fakeAsync((clock) {
          final svc = _DebounceTestService(debounceMs: 500, configLoader: loader);

          for (var i = 0; i < 5; i++) {
            svc.simulateFileEvent();
            clock.elapse(const Duration(milliseconds: 50));
          }

          expect(loaderCallCount, 0); // debounce not yet elapsed

          clock.elapse(const Duration(milliseconds: 500));

          expect(loaderCallCount, 1);
          svc.dispose();
        });
      });

      test('dispose during pending debounce cancels reload', () {
        fakeAsync((clock) {
          final svc = _DebounceTestService(debounceMs: 500, configLoader: loader);

          svc.simulateFileEvent();
          clock.elapse(const Duration(milliseconds: 100));

          svc.dispose();

          clock.elapse(const Duration(milliseconds: 500));

          expect(loaderCallCount, 0);
        });
      });

      test('two separate event bursts produce 2 reloads', () {
        fakeAsync((clock) {
          final svc = _DebounceTestService(debounceMs: 200, configLoader: loader);

          // First burst.
          svc.simulateFileEvent();
          svc.simulateFileEvent();
          clock.elapse(const Duration(milliseconds: 300));
          expect(loaderCallCount, 1);

          // Second burst.
          svc.simulateFileEvent();
          clock.elapse(const Duration(milliseconds: 300));
          expect(loaderCallCount, 2);

          svc.dispose();
        });
      });
    });
  });
}

Future<void> _saveWithWatcher(ReloadTriggerService service, File configFile, FutureOr<void> Function() save) async {
  const probeName = '.watch-ready';
  final probe = File(p.join(configFile.parent.path, probeName));
  final configName = p.basename(configFile.path);
  final ready = Completer<void>();
  final observedSave = Completer<void>();
  var saving = false;
  final zone = Zone.current;
  IOOverrides.runZoned(
    service.start,
    fsWatch: (path, events, recursive) {
      return zone.run(() => Directory(path).watch(events: events, recursive: recursive)).map((event) {
        final name = p.basename(event.path);
        if (!ready.isCompleted && name == probeName) ready.complete();
        if (saving && !observedSave.isCompleted) {
          final destination = event is FileSystemMoveEvent ? event.destination : null;
          if (name == configName || (destination != null && p.basename(destination) == configName)) {
            observedSave.complete();
          }
        }
        return event;
      });
    },
  );
  // FSEvents can coalesce the first write into a directory event. Wait until
  // the service's real subscription delivers a file event before acting.
  void ping() => probe.writeAsStringSync('.', mode: FileMode.append);
  final timer = Timer.periodic(const Duration(milliseconds: 100), (_) => ping());
  // macOS FSEvents delivery stalled for 14 seconds during workspace checks.
  final watchTimeout = Duration(seconds: Platform.isMacOS ? 20 : 8);
  try {
    ping();
    await ready.future.timeout(watchTimeout);
  } finally {
    timer.cancel();
  }
  saving = true;
  await save();
  // Start the reload deadline after the save reaches the subscription under test.
  if (Platform.isMacOS) await observedSave.future.timeout(watchTimeout);
}

/// Waits until [count] stops changing, then returns it.
///
/// Proving "no further reload arrives" needs quiescence, not a fixed delay
/// sized against the debounce — that races watch delivery under load. Returns
/// early once the value holds steady for [quiet], or at the cap.
///
/// [quiet] must exceed the debounce window under test plus an allowance for
/// filesystem-watch delivery lag, or a second debounce cycle lands after the
/// window closes and the caller's exact-count assertion proves nothing. The
/// overall cap scales with [quiet] rather than being fixed, so a caller's window
/// is never silently truncated.
Future<int> _waitForStableCount(int Function() count, {required Duration quiet}) async {
  final deadline = DateTime.now().add(quiet * 2 + const Duration(seconds: 1));
  var last = count();
  var stableSince = DateTime.now();
  while (DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final now = count();
    if (now != last) {
      last = now;
      stableSince = DateTime.now();
    } else if (DateTime.now().difference(stableSince) >= quiet) {
      return now;
    }
  }
  return count();
}

/// Waits until [count] reaches at least [min].
///
/// Filesystem-watch delivery and the debounce timer are both at the mercy of
/// machine load, so a fixed wait sized just past the debounce races them. The
/// cap is far longer than any debounce under test, so a genuine no-reload still
/// fails the assertion that follows.
Future<void> _waitForCount(int Function() count, int min) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (count() < min && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// Test-only shim that isolates the debounce Timer pattern from real I/O,
/// allowing fake_async to control time precisely.
class _DebounceTestService {
  final int debounceMs;
  final DartclawConfig Function() configLoader;
  Timer? _timer;

  new({required this.debounceMs, required this.configLoader});

  void simulateFileEvent() {
    _timer?.cancel();
    _timer = Timer(Duration(milliseconds: debounceMs), () {
      configLoader();
    });
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
  }
}
