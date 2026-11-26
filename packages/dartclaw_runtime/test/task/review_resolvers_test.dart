import 'package:dartclaw_core/dartclaw_core.dart' show ReviewResolver, ReviewResolverKind, TurnProvenance;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show ChannelType;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:test/test.dart';

(ReviewResolverKind, String, String?) _fields(ReviewResolver resolver) =>
    (resolver.kind, resolver.surface, resolver.id);

void main() {
  group('channelReviewResolver', () {
    test('a sender listed in a non-empty admin list is admin, any other sender is channel', () {
      expect(
        _fields(channelReviewResolver(channelType: 'googlechat', senderId: 'users/123', adminSenders: ['users/123'])),
        (ReviewResolverKind.admin, 'googlechat', 'users/123'),
      );
      expect(
        _fields(channelReviewResolver(channelType: 'googlechat', senderId: 'users/456', adminSenders: ['users/123'])),
        (ReviewResolverKind.channel, 'googlechat', 'users/456'),
      );
    });

    test('with an empty admin list every sender is channel', () {
      for (final sender in ['users/123', 'users/456']) {
        expect(_fields(channelReviewResolver(channelType: 'slack', senderId: sender, adminSenders: const [])), (
          ReviewResolverKind.channel,
          'slack',
          sender,
        ));
      }
    });
  });

  group('toolReviewResolver', () {
    test('a chat turn is the agent, on the turn channel, as the turn sender', () {
      final turn = TurnProvenance.channel(
        channelType: ChannelType.googlechat,
        sessionKey: 'agent:main:group:googlechat:spaces/AAA',
        senderId: 'users/123',
      );

      expect(_fields(toolReviewResolver(turn: turn, authorityId: 'steward')), (
        ReviewResolverKind.agent,
        'googlechat',
        'users/123',
      ));
    });

    test('a web-chat turn is the agent on surface mcp, as the caller authority', () {
      expect(
        _fields(
          toolReviewResolver(
            turn: const TurnProvenance.web(sessionKey: 'web:1'),
            authorityId: 'steward',
          ),
        ),
        (ReviewResolverKind.agent, 'mcp', 'steward'),
      );
    });

    test('a turn-less caller is the MCP client its authority id names', () {
      expect(_fields(toolReviewResolver(turn: null, authorityId: 'client-42')), (
        ReviewResolverKind.mcp,
        'mcp',
        'client-42',
      ));
    });
  });

  test('the web, API, CLI and system resolvers carry their kinds and surfaces and no id', () {
    expect(_fields(webReviewResolver), (ReviewResolverKind.admin, 'web', null));
    expect(_fields(apiReviewResolver('api')), (ReviewResolverKind.admin, 'api', null));
    expect(_fields(apiReviewResolver('cli')), (ReviewResolverKind.admin, 'cli', null));
    expect(_fields(systemReviewResolver), (ReviewResolverKind.system, 'system', null));
  });
}
