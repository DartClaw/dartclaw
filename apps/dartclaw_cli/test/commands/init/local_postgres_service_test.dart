import 'dart:io';

import 'package:dartclaw_cli/src/commands/init/local_postgres_service.dart';
import 'package:test/test.dart';

void main() {
  group('HomebrewPostgresService', () {
    late List<List<String>> calls;

    HomebrewPostgresService service(ProcessResult Function(String executable, List<String> arguments) answer) =>
        HomebrewPostgresService(
          run: (executable, arguments) async {
            calls.add([executable, ...arguments]);
            return answer(executable, arguments);
          },
          readyTimeout: const Duration(seconds: 1),
          pollInterval: Duration.zero,
        );

    setUp(() => calls = []);

    ProcessResult result(int exitCode, [String stdout = '']) => ProcessResult(0, exitCode, stdout, '');

    test('starts the newest installed postgresql@14+ formula', () async {
      final brew = service((_, arguments) => result(0, 'git\npostgresql@12\npostgresql@16\npostgresql@18\nzstd\n'));

      expect(await brew.startCommand(), ['brew', 'services', 'start', 'postgresql@18']);
    });

    test('answers no command when only pre-14 servers, or no Homebrew, are installed', () async {
      expect(await service((_, _) => result(0, 'postgresql@13\n')).startCommand(), isNull);
      expect(
        await service((executable, _) => throw ProcessException(executable, const [], 'not found')).startCommand(),
        isNull,
      );
    });

    test('waits for pg_isready from the started formula before reporting it running', () async {
      var probes = 0;
      final brew = service((executable, arguments) {
        if (arguments.first == '--prefix') return result(0, '/opt/homebrew/opt/postgresql@18\n');
        if (executable.endsWith('pg_isready')) return result(++probes < 3 ? 2 : 0);
        return result(0);
      });

      expect(await brew.start(['brew', 'services', 'start', 'postgresql@18']), isTrue);
      expect(calls.first, ['brew', 'services', 'start', 'postgresql@18']);
      expect(calls.last, ['/opt/homebrew/opt/postgresql@18/bin/pg_isready', '-q']);
      expect(probes, 3);
    });

    test('reports failure when brew services fails or the server never accepts connections', () async {
      expect(await service((_, _) => result(1)).start(['brew', 'services', 'start', 'postgresql@18']), isFalse);

      final neverReady = service((executable, arguments) {
        if (arguments.first == '--prefix') return result(0, '/opt/homebrew/opt/postgresql@18\n');
        return result(executable.endsWith('pg_isready') ? 2 : 0);
      });
      expect(await neverReady.start(['brew', 'services', 'start', 'postgresql@18']), isFalse);
    });
  });
}
