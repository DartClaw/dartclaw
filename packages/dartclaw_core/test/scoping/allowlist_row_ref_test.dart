import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:test/test.dart';

void main() {
  test('row references round-trip their channel, kind and complete row id', () {
    for (final (ref, id) in [
      (const AllowlistRowRef(ChannelType.slack, AllowlistKind.group, 'C0ENG'), 'channel:slack:group:C0ENG'),
      (const AllowlistRowRef(ChannelType.googlechat, AllowlistKind.dm, 'users/7'), 'channel:googlechat:dm:users/7'),
      (
        const AllowlistRowRef(ChannelType.signal, AllowlistKind.group, 'row:with:colons'),
        'channel:signal:group:row:with:colons',
      ),
    ]) {
      expect(ref.id, id);
      expect(AllowlistRowRef.parse(id), ref);
    }
  });

  test('invalid serialized channel readers fail', () {
    for (final id in [
      'owner',
      'mcp-client:ide',
      'channel:typo:dm:x',
      'channel:signal:user:x',
      'channel:signal:dm:',
      'channel:web:dm:x',
    ]) {
      expect(() => AllowlistRowRef.parse(id), throwsFormatException, reason: id);
    }
  });

  test('provenance includes the admitting row in equality and diagnostics', () {
    const row = AllowlistRowRef(ChannelType.slack, AllowlistKind.group, 'C0ENG');
    final scoped = TurnProvenance.channel(channelType: ChannelType.slack, sessionKey: 'session', admittingRow: row);
    final other = TurnProvenance.channel(channelType: ChannelType.slack, sessionKey: 'session');
    expect(scoped, isNot(other));
    expect(scoped.toString(), contains(row.id));
    expect(const TurnProvenance.web().admittingRow, isNull);
    expect(const TurnProvenance.cron(jobId: 'job').admittingRow, isNull);
  });
}
