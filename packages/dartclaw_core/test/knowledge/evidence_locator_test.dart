import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:test/test.dart';

void main() {
  test('formats a canonical evidence locator and round-trips both keys', () {
    expect(EvidenceLocator('git:dartclaw', 'docs/a b.md').toString(), 'evidence:git%3Adartclaw:docs%2Fa%20b.md');

    const source = 'source /: % ö';
    const externalId = 'https://example.test/docs/a%20b ö';
    final encoded = EvidenceLocator(source, externalId).toString();
    final parsed = EvidenceLocator.tryParse(encoded);
    expect(encoded, 'evidence:source%20%2F%3A%20%25%20%C3%B6:https%3A%2F%2Fexample.test%2Fdocs%2Fa%2520b%20%C3%B6');
    expect(parsed?.source, source);
    expect(parsed?.externalId, externalId);
    expect(parsed.toString(), encoded);
  });

  test('refuses strings that are not canonical evidence locators', () {
    for (final value in [
      'evidence:a:b:c',
      'evidence::x',
      'evidence:a:',
      'evidence:%zz:x',
      'evidence:%FF:x',
      'evidence:%7e:x',
      'evidence:ö:x',
      'evidence:a:b/c',
      'wiki/a.md',
      '12',
    ]) {
      expect(EvidenceLocator.tryParse(value), isNull, reason: value);
    }
  });
}
