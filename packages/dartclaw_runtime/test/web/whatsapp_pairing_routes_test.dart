import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide GoogleJwtVerifier, TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/web/page_registry.dart';
import 'package:dartclaw_whatsapp/dartclaw_whatsapp.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../test_utils.dart';
import '../whatsapp_test_support.dart';

void main() {
  setUpAll(() async => initTemplates(await resolveTemplatesDir()));
  tearDownAll(() => resetTemplates());

  late Directory tempDir;
  late SessionService sessions;
  late FakeGowaManager fakeGowa;
  late WhatsAppChannel channel;
  late Handler handler;

  void buildHandler(FakeGowaManager gowa) {
    fakeGowa = gowa;
    channel = WhatsAppChannel(
      gowa: fakeGowa,
      config: const WhatsAppConfig(enabled: true),
      dmAccess: DmAccessController(mode: DmAccessMode.pairing),
      mentionGating: MentionGating(requireMention: false, mentionPatterns: [], ownJid: ''),
    );
    final router = whatsappPairingRoutes(whatsAppChannel: channel, sessions: sessions, pageRegistry: PageRegistry());
    handler = const Pipeline().addHandler(router.call);
  }

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_wa_route_test_');
    sessions = SessionService(baseDir: tempDir.path);
    buildHandler(FakeGowaManager(running: false));
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  group('GET /pairing — sidecar unreachable', () {
    test('renders the clean "Not Connected" setup card', () async {
      final res = await handler(Request('GET', Uri.parse('http://localhost/pairing')));
      expect(res.statusCode, 200);
      final body = await res.readAsString();
      expect(body, contains('Not Connected'));
      expect(body, contains('GOWA sidecar is not running or not ready'));
      expect(body, contains('class="well-deep"'));
      expect(body, isNot(contains('style="')));
      expect(body, isNot(contains('wa-')));
      expect(fakeGowa.statusRequests, 0);
    });

    test('does not leak the raw exception into the UI', () async {
      buildHandler(FakeGowaManager(running: true, statusThrows: true));
      final res = await handler(Request('GET', Uri.parse('http://localhost/pairing')));
      final body = await res.readAsString();
      expect(fakeGowa.statusRequests, 1);
      expect(body, isNot(contains('Failed to check GOWA status')));
      expect(body, isNot(contains('SocketException')));
      expect(body, isNot(contains('errno')));
    });
  });

  test('a failed disconnect says so in every state the page can be in', () async {
    for (final gowa in [
      FakeGowaManager(running: false),
      FakeGowaManager(running: true, statusThrows: true),
      FakeGowaManager(running: true, status: (isConnected: true, isLoggedIn: true, deviceId: 'device')),
      FakeGowaManager(running: true, loginQrValue: (url: 'http://localhost/qr.png', durationSeconds: 60)),
    ]) {
      buildHandler(gowa);
      final res = await handler(
        Request('GET', Uri.parse('http://localhost/pairing?error=Failed+to+disconnect%3A+busy')),
      );
      final body = await res.readAsString();
      expect(body, contains('Failed to disconnect: busy'));
      expect(body, contains('banner banner-warning'));
    }
  });
}
