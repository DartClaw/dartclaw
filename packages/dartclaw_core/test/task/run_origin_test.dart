import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:test/test.dart';

void main() {
  const slackOrigin = RunOrigin(
    surface: 'slack',
    channelType: 'slack',
    recipientId: 'C0ENG',
    threadId: 'T1',
    sessionKey: 'agent:main:group:slack:C0ENG',
    senderId: 'U07',
  );

  group('RunOrigin', () {
    test('a chat origin with a starter round-trips through JSON', () {
      const origin = RunOrigin(
        surface: 'slack',
        channelType: 'slack',
        recipientId: 'C0ENG',
        threadId: 'T1',
        sessionKey: 'agent:main:group:slack:C0ENG',
        senderId: 'U07',
        starter: 'agent',
      );

      expect(origin.toJson()['starter'], 'agent');
      expect(RunOrigin.fromJson(origin.toJson()), origin);
    });

    test('an origin with no starter serializes to exactly the six keys a run origin always wrote', () {
      expect(slackOrigin.toJson(), {
        'surface': 'slack',
        'channelType': 'slack',
        'recipientId': 'C0ENG',
        'threadId': 'T1',
        'sessionKey': 'agent:main:group:slack:C0ENG',
        'senderId': 'U07',
      });
      expect(const RunOrigin(surface: 'web').toJson(), {
        'surface': 'web',
        'channelType': null,
        'recipientId': null,
        'threadId': null,
        'sessionKey': null,
        'senderId': null,
      });
    });

    test('mcp decodes as a surface', () {
      expect(RunOrigin.fromJson(const {'surface': 'mcp'}), const RunOrigin(surface: 'mcp'));
    });

    test('an unlisted surface and a non-string starter fail decoding', () {
      expect(() => RunOrigin.fromJson(const {'surface': 'slack-ish'}), throwsFormatException);
      expect(() => RunOrigin.fromJson(const {'surface': 'web', 'starter': 7}), throwsFormatException);
    });

    test('a stored admitting row round-trips and participates in equality', () {
      final json = {...slackOrigin.toJson(), 'admittingRow': 'channel:slack:group:C0ENG'};
      final origin = RunOrigin.fromJson(json);

      expect(origin.toJson(), json);
      expect(origin, isNot(slackOrigin));
      expect(origin, isNot(RunOrigin.fromJson({...json, 'admittingRow': 'channel:slack:group:C0OTHER'})));
    });

    test('a present admitting row must be a reader ID', () {
      for (final invalid in ['owner', 'channel:slack:group', 7, null]) {
        expect(
          () => RunOrigin.fromJson({'surface': 'slack', 'admittingRow': invalid}),
          throwsA(isA<FormatException>().having((error) => error.message, 'message', contains('admittingRow'))),
        );
      }
    });

    test('two origins differing only in starter are unequal', () {
      const withStarter = RunOrigin(surface: 'web', starter: 'operator');
      expect(withStarter, isNot(const RunOrigin(surface: 'web')));
      expect(withStarter, const RunOrigin(surface: 'web', starter: 'operator'));
    });

    test('only an origin with channel type, recipient and session key is a chat origin', () {
      expect(slackOrigin.chat, (
        channelType: 'slack',
        recipientId: 'C0ENG',
        sessionKey: 'agent:main:group:slack:C0ENG',
      ));
      expect(const RunOrigin(surface: 'web', sessionKey: 'agent:main:web:s1').chat, isNull);
      expect(const RunOrigin(surface: 'slack', channelType: 'slack', sessionKey: 'k').chat, isNull);
      expect(RunOrigin.unknown.chat, isNull);
    });
  });
}
