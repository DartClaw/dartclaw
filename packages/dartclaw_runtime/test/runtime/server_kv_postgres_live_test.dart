@Tags(['integration'])
library;

import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show TestPostgresInstallation;
import 'package:test/test.dart';

void main() {
  test('hosted keys recover from a database copy with no local state', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final writer = await fixture.open(initialize: true);
    final config = DartclawConfig(server: ServerConfig(dataDir: fixture.root.path));
    final legacy = KvService(filePath: config.kvPath);
    await legacy.set('session_cost:a', 'obsolete');
    await legacy.dispose();
    final legacyTurns = File('${fixture.root.path}/turn_state.json')..writeAsStringSync('invalid legacy state');

    Future<StorageWiring> server(Directory root, PostgresBackend writer) async {
      final wiring = StorageWiring(
        config: DartclawConfig(server: ServerConfig(dataDir: root.path)),
        eventBus: EventBus(),
        personalMemoryEnabled: false,
        serving: true,
        taskBackendFactory: (_) async => writer,
        exitFn: (code) => throw StateError('unexpected exit($code)'),
      );
      await wiring.wire();
      addTearDown(wiring.dispose);
      return wiring;
    }

    final source = (await server(fixture.root, writer)).kvService;
    expect(legacyTurns.readAsStringSync(), 'invalid legacy state');
    expect(await source.get('session_cost:a'), isNull);
    await source.set('session_cost:a', 'old');
    await source.set('session_cost:a', 'current');
    await source.set('session_cost:b', 'removed');
    await source.delete('session_cost:b');
    await source.set('feed:%_', 'cursor');
    await source.set('feed:aa', 'neighbor');
    await expectLater(
      writer.transaction<void>((tx) async {
        await source.set('session_cost:a', 'rolled back');
        await source.set('feed:%_bad', 'failed');
        throw StateError('rollback');
      }),
      throwsStateError,
    );
    expect(await source.get('session_cost:a'), 'current');
    expect(await source.getAll(['session_cost:a', 'session_cost:b', 'feed:aa']), {
      'session_cost:a': 'current',
      'feed:aa': 'neighbor',
    });
    final reader = await fixture.observe();
    expect(
      (await reader.query('SELECT value FROM server_kv WHERE key = ?', ['session_cost:a'])).single['value'],
      'current',
    );
    await reader.close();
    await writer.close();
    final restored = await fixture.database('copy', source: fixture.dsn);
    final replacement = await fixture.root.createTemp('replacement-');
    await secureWriteFile(
      PostgresInstallation(replacement).marker,
      await PostgresInstallation(fixture.root).marker.readAsString(),
    );
    final target = await fixture.open(dsn: restored, dataDir: replacement);
    final kv = (await server(replacement, target)).kvService;
    expect(await kv.get('session_cost:a'), 'current');
    expect(await kv.getByPrefix('session_cost:'), {'session_cost:a': 'current'});
    expect(await kv.getByPrefix('feed:%_'), {'feed:%_': 'cursor'});
    expect(await kv.getByPrefix('feed:'), {'feed:%_': 'cursor', 'feed:aa': 'neighbor'});
    expect(await kv.get('session_cost:b'), isNull);
    expect(File('${replacement.path}/kv.json').existsSync(), isFalse);
    expect(File('${replacement.path}/turn_state.json').existsSync(), isFalse);
    await target.execute('ALTER TABLE server_kv DROP CONSTRAINT server_kv_pkey');
    await target.close();
    await expectLater(fixture.open(dsn: restored, dataDir: replacement), throwsA(isA<SchemaIncompatibleException>()));
  });
}
