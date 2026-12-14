import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:test/test.dart';

void main() {
  test('normalizes labels into a sorted set, including public', () {
    final labels = DomainLabels.parse(['ops', ' Eng ', 'eng', 'PUBLIC', 'sre-on_call2'], field: 'domains');
    expect(labels.values, ['eng', 'ops', 'public', 'sre-on_call2']);
    expect(labels, DomainLabels.parse(['public', 'sre-on_call2', 'eng', 'ops'], field: 'domains'));
    expect(labels.hashCode, DomainLabels.parse(labels.values, field: 'domains').hashCode);
    expect(DomainLabels.parse([], field: 'domains').values, isEmpty);
  });

  for (final (value, detail) in <(Object?, String)>[
    (['eng team'], 'eng team'),
    (['Sales!'], 'Sales!'),
    ([' '], '" "'),
    ([2], '2'),
    (['eng\nteam'], 'eng'),
    ('eng', 'eng'),
    (null, 'null'),
  ]) {
    test('refuses malformed domains $value', () {
      expect(
        () => DomainLabels.parse(value, field: 'domains'),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            allOf(contains('domains'), contains(detail)),
          ),
        ),
      );
    });
  }
}
