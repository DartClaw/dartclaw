import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_whatsapp/dartclaw_whatsapp.dart';
import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import 'page_registry.dart';
import 'sidebar_data_builder.dart';
import 'web_utils.dart';
import 'whatsapp_pairing.dart';

final _log = Logger('whatsappPairing');

/// WhatsApp pairing page and status routes.
///
/// Extracted from [DartclawServer._buildHandler] for testability and
/// consistency with [signalPairingRoutes].
Router whatsappPairingRoutes({
  required WhatsAppChannel whatsAppChannel,
  required SessionService sessions,
  required PageRegistry pageRegistry,
  bool tasksEnabled = false,
  String appName = 'DartClaw',
}) {
  final router = Router();

  // GET /pairing — WhatsApp pairing/status page.
  router.get('/pairing', (Request request) async {
    final sidebarData = await buildMinimalSidebarData(sessions, tasksEnabled: tasksEnabled);
    final gowa = whatsAppChannel.gowa;

    var isConnected = false;
    String? connectedPhone;
    String? qrImageUrl;
    var qrDuration = 60;
    if (gowa.isRunning) {
      try {
        final status = await gowa.status();
        if (status.isLoggedIn) {
          isConnected = true;
          connectedPhone = jidToPhone(gowa.pairedJid ?? status.deviceId);
        } else {
          final loginQr = await gowa.loginQr();
          // Use local proxy URL to avoid CSP img-src blocking.
          if (loginQr.url != null) qrImageUrl = '/whatsapp/pairing/qr';
          qrDuration = loginQr.durationSeconds;
        }
      } catch (e) {
        // Sidecar unreachable (e.g. connection refused) — fall through to the
        // clean "Not Connected" setup card rather than leaking the raw exception
        // (errno/address/port) into the UI. Log server-side for diagnosability.
        _log.fine('GOWA status check failed: $e');
      }
    }

    return Response.ok(
      whatsappPairingTemplate(
        isConnected: isConnected,
        showReconnecting: !gowa.isRunning && gowa.restartCount > 0,
        connectedPhone: connectedPhone,
        qrImageUrl: qrImageUrl,
        qrDuration: qrDuration,
        // Shown while connected too: a failed Disconnect leaves the phone linked.
        error: request.requestedUri.queryParameters['error'],
        restartAttempt: gowa.restartCount,
        maxRestartAttempts: gowa.maxRestartAttempts,
        sidebarData: sidebarData,
        navItems: pageRegistry.navItems(activePage: 'Settings'),
        fragmentOnly: wantsFragment(request),
        appName: appName,
      ),
      headers: htmlHeaders,
    );
  });

  // GET /pairing/qr — proxy QR image from GOWA to avoid CSP issues.
  router.get('/pairing/qr', (Request request) async {
    try {
      final loginQr = await whatsAppChannel.gowa.loginQr();
      if (loginQr.url == null) return Response.notFound('No QR available');
      final client = HttpClient();
      try {
        final req = await client.getUrl(Uri.parse(loginQr.url!));
        final resp = await req.close().timeout(const Duration(seconds: 10));
        final bytes = await resp.fold<List<int>>([], (prev, chunk) => prev..addAll(chunk));
        return Response.ok(bytes, headers: {'content-type': 'image/png', 'cache-control': 'no-store'});
      } finally {
        client.close();
      }
    } catch (e) {
      return Response.internalServerError(body: 'Failed to fetch QR');
    }
  });

  // GET /pairing/poll — lightweight status check for HTMX polling.
  // Returns 204 while waiting (HTMX skips swap), or renders full page
  // when pairing completes.
  router.get('/pairing/poll', (Request request) async {
    try {
      final status = await whatsAppChannel.gowa.status();
      if (!status.isLoggedIn) return Response(204);
      // Connected — render full page.
      final sidebarData = await buildMinimalSidebarData(sessions, tasksEnabled: tasksEnabled);
      return Response.ok(
        whatsappPairingTemplate(
          isConnected: true,
          connectedPhone: jidToPhone(whatsAppChannel.gowa.pairedJid ?? status.deviceId),
          sidebarData: sidebarData,
          navItems: pageRegistry.navItems(activePage: 'Settings'),
          fragmentOnly: wantsFragment(request),
          appName: appName,
        ),
        headers: htmlHeaders,
      );
    } catch (e) {
      return Response(204);
    }
  });

  // POST /pairing/disconnect — reset GOWA and restart for re-pairing.
  router.post('/pairing/disconnect', (Request request) async {
    try {
      await whatsAppChannel.disconnect();
      await whatsAppChannel.connect();
      return Response.found('/whatsapp/pairing');
    } catch (e) {
      final msg = Uri.encodeQueryComponent('Failed to disconnect: $e');
      return Response.found('/whatsapp/pairing?error=$msg');
    }
  });

  return router;
}
