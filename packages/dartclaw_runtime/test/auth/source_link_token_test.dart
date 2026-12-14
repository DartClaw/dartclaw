import 'dart:convert';

import 'package:dartclaw_runtime/src/auth/hmac_signature.dart';
import 'package:dartclaw_runtime/src/auth/session_token.dart';
import 'package:dartclaw_runtime/src/auth/source_link_token.dart';
import 'package:test/test.dart';

void main() {
  final key = 'a' * 64;

  group('hmac signature', () {
    test('a session cookie signs its payload; a source link signs it under its own domain', () {
      final cookiePayload = createSessionToken(key).split('.');
      final linkPayload = createSourceLinkToken(
        layer: 'wiki',
        locator: 'wiki/a.md',
        reader: 'owner',
        key: key,
      ).split('.');

      expect(cookiePayload[1], hmacSign(cookiePayload[0], key));
      expect(linkPayload[1], isNot(hmacSign(linkPayload[0], key)));
    });

    test('verification rejects a signature made under another key', () {
      expect(hmacVerify('data', hmacSign('data', key), key), isTrue);
      expect(hmacVerify('data', hmacSign('data', 'b' * 64), key), isFalse);
    });
  });

  group('source link reader', () {
    const readers = [
      'owner',
      'mcp-client:ci:nightly',
      'channel:googlechat:group:spaces/AAA',
      'channel:whatsapp:group:120363000000000000@g.us',
      'channel:signal:dm:+46700000001',
      'channel:whatsapp:group:a"b,c:d',
    ];
    const locator = 'wiki/team notes.md';

    String encodedPayload(Map<String, Object?> payload) =>
        base64Url.encode(utf8.encode(jsonEncode(payload))).replaceAll('=', '');

    String signedPayload(Map<String, Object?> payload) {
      final encoded = encodedPayload(payload);
      return '$encoded.${hmacSign('source-link\u0000$encoded', key)}';
    }

    test('validates the exact reader and distinguishes a legacy reader-less payload', () {
      for (final reader in readers) {
        final payload = {
          'layer': 'wiki',
          'locator': locator,
          'reader': reader,
          'iat': DateTime.now().millisecondsSinceEpoch,
        };
        final expected = (layer: 'wiki', locator: locator, reader: reader);
        expect(validateSourceLinkToken(signedPayload(payload), key: key), expected);
        final signed = createSourceLinkToken(layer: 'wiki', locator: locator, reader: reader, key: key);
        final unsigned = createSourceLinkToken(layer: 'wiki', locator: locator, reader: reader);
        expect(validateSourceLinkToken(signed, key: key), expected);
        expect(validateSourceLinkToken(unsigned), expected);
        expect(validateSourceLinkToken(encodedPayload(payload)), expected);
      }
      final legacy = {'layer': 'wiki', 'locator': locator, 'iat': DateTime.now().millisecondsSinceEpoch};
      expect(validateSourceLinkToken(signedPayload(legacy), key: key), (layer: 'wiki', locator: locator, reader: null));
    });

    test('reader, layer and locator are authenticated and a present reader must be non-empty text', () {
      final legacy = {'layer': 'wiki', 'locator': locator, 'iat': DateTime.now().millisecondsSinceEpoch};
      final original = {...legacy, 'reader': 'mcp-client:ci:nightly'};
      final signature = signedPayload(original).split('.').last;
      for (final payload in <Map<String, Object?>>[
        {...original, 'reader': 'owner'},
        legacy,
        {...original, 'reader': null},
        {...original, 'reader': 7},
        {...original, 'layer': 'kg'},
        {...original, 'locator': 'wiki/other.md'},
      ]) {
        expect(validateSourceLinkToken('${encodedPayload(payload)}.$signature', key: key), isNull, reason: '$payload');
      }
      for (final reader in [null, 7, '']) {
        expect(validateSourceLinkToken(signedPayload({...legacy, 'reader': reader}), key: key), isNull);
      }
    });
  });

  group('source link token', () {
    test('a signed token names its layer and locator', () {
      final token = createSourceLinkToken(layer: 'wiki', locator: 'wiki/team notes.md', reader: 'owner', key: key);

      expect(validateSourceLinkToken(token, key: key), (layer: 'wiki', locator: 'wiki/team notes.md', reader: 'owner'));
    });

    test('is URL-safe, so it travels in a query parameter unescaped', () {
      final token = createSourceLinkToken(layer: 'kg', locator: '42', reader: 'owner', key: key);

      expect(token, matches(RegExp(r'^[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]+$')));
    });

    test('refuses an altered signature', () {
      final token = createSourceLinkToken(layer: 'wiki', locator: 'wiki/a.md', reader: 'owner', key: key);
      final parts = token.split('.');
      final altered = '${parts[0]}.${parts[1].substring(0, parts[1].length - 1)}${parts[1].endsWith('A') ? 'B' : 'A'}';

      expect(validateSourceLinkToken(altered, key: key), isNull);
    });

    test('refuses an altered locator, because the signature covers the payload', () {
      final forged = createSourceLinkToken(
        layer: 'wiki',
        locator: 'wiki/secret.md',
        reader: 'owner',
        key: key,
      ).split('.').first;
      final genuine = createSourceLinkToken(
        layer: 'wiki',
        locator: 'wiki/a.md',
        reader: 'owner',
        key: key,
      ).split('.').last;

      expect(validateSourceLinkToken('$forged.$genuine', key: key), isNull);
    });

    test('refuses a token signed under another key, as after a gateway token rotation', () {
      final token = createSourceLinkToken(layer: 'wiki', locator: 'wiki/a.md', reader: 'owner', key: key);

      expect(validateSourceLinkToken(token, key: 'b' * 64), isNull);
    });

    test('expires at the session cookie age limit', () {
      final issued = DateTime(2026, 1, 1);
      final token = createSourceLinkToken(layer: 'wiki', locator: 'wiki/a.md', reader: 'owner', key: key, now: issued);

      expect(validateSourceLinkToken(token, key: key, now: issued.add(sessionTtl)), isNotNull);
      expect(
        validateSourceLinkToken(token, key: key, now: issued.add(sessionTtl + const Duration(seconds: 1))),
        isNull,
      );
    });

    test('refuses garbage, an empty signature and an unsigned token when a key is set', () {
      final unsigned = createSourceLinkToken(layer: 'wiki', locator: 'wiki/a.md', reader: 'owner');

      expect(validateSourceLinkToken('', key: key), isNull);
      expect(validateSourceLinkToken('garbage', key: key), isNull);
      expect(validateSourceLinkToken('.', key: key), isNull);
      expect(validateSourceLinkToken('$unsigned.', key: key), isNull);
      expect(validateSourceLinkToken(unsigned, key: key), isNull);
    });

    test('a session cookie is not a source link', () {
      expect(validateSourceLinkToken(createSessionToken(key), key: key), isNull);
    });

    test('a source link is not a session cookie, at any locator length', () {
      // The cookie decoder reads the payload unpadded only when its length is a multiple of 4,
      // so a locator sweep covers every padding residue.
      for (var length = 1; length <= 12; length++) {
        final token = createSourceLinkToken(layer: 'wiki', locator: 'a' * length, reader: 'owner', key: key);

        expect(validateSessionToken(token, key), isFalse, reason: 'locator length $length');
      }
    });

    test('without a key the token carries no signature and opens', () {
      final token = createSourceLinkToken(layer: 'kg', locator: '7', reader: 'owner');

      expect(token, isNot(contains('.')));
      expect(validateSourceLinkToken(token), (layer: 'kg', locator: '7', reader: 'owner'));
    });

    test('without a key a signed token is refused rather than read', () {
      final signed = createSourceLinkToken(layer: 'kg', locator: '7', reader: 'owner', key: key);

      expect(validateSourceLinkToken(signed), isNull);
    });
  });
}
