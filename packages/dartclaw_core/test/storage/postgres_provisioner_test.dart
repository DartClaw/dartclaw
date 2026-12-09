import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:test/test.dart';

void main() {
  group('PostgresProvisioner.scramSha256Verifier', () {
    test('matches an independently computed PBKDF2-HMAC-SHA-256 verifier', () {
      // Reference value from Python's hashlib.pbkdf2_hmac with the same inputs.
      expect(
        PostgresProvisioner.scramSha256Verifier('pencil', salt: List<int>.generate(16, (i) => i)),
        r'SCRAM-SHA-256$4096:AAECAwQFBgcICQoLDA0ODw==$zHCdol2044/ZyWzPLi7oxApCkamKw9Z+E4U/QApd/5Y=:'
        'dd5peBOitVnLNFu7VmwP+HiDaaw4OUCv396eVCWhYiE=',
      );
    });

    test('never contains the plaintext password', () {
      const password = 'PlaintextMustNotAppearX9';
      expect(PostgresProvisioner.scramSha256Verifier(password), isNot(contains(password)));
    });
  });

  group('PostgresAdminConnection.local', () {
    test('finds the Homebrew socket in /tmp and authenticates as the OS user', () {
      final admin = PostgresAdminConnection.local({
        'USER': 'alice',
      }, socketExists: (path) => path == '/tmp/.s.PGSQL.5432');

      expect(admin.identity, '/tmp/.s.PGSQL.5432');
      expect(admin.runtimeHost, '127.0.0.1');
      expect(admin.runtimePort, 5432);
      expect(admin.runtimeSslMode, 'disable');
    });

    test('honours PGHOST and PGPORT as psql does', () {
      final admin = PostgresAdminConnection.local({
        'PGHOST': '/srv/pg',
        'PGPORT': '6543',
      }, socketExists: (path) => path == '/srv/pg/.s.PGSQL.6543');

      expect(admin.identity, '/srv/pg/.s.PGSQL.6543');
      expect(admin.runtimePort, 6543);
    });

    test('refuses with remediation naming the admin URL variable when no socket exists', () {
      expect(
        () => PostgresAdminConnection.local(const {}, socketExists: (_) => false),
        throwsA(
          isA<StorageConnectionException>().having(
            (error) => error.message,
            'message',
            allOf(contains('No local PostgreSQL socket'), contains(postgresAdminUrlEnvVar)),
          ),
        ),
      );
    });
  });

  group('PostgresAdminConnection.fromUrl', () {
    test('keeps host, port and sslmode for the runtime connection and hides the password', () {
      final admin = PostgresAdminConnection.fromUrl(
        'postgresql://postgres:AdminSecretX9@127.0.0.1:55432/postgres?sslmode=disable',
      );

      expect(admin.runtimeHost, '127.0.0.1');
      expect(admin.runtimePort, 55432);
      expect(admin.runtimeSslMode, 'disable');
      expect(admin.identity, '127.0.0.1:55432/postgres');
      expect(admin.identity, isNot(contains('AdminSecretX9')));
    });

    test('applies the runtime TLS posture to the administrator connection', () {
      expect(
        () => PostgresAdminConnection.fromUrl('postgresql://postgres:x@db.example.com/postgres?sslmode=disable'),
        throwsA(isA<StorageConnectionException>()),
      );
    });
  });
}
