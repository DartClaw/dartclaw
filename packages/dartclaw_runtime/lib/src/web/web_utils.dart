import 'dart:convert';

import 'package:shelf/shelf.dart';

/// Default HTTP response headers for HTML fragment and page bodies.
const htmlHeaders = {'content-type': 'text/html; charset=utf-8'};

/// Prevents the server's generic 404 from replacing an authored route response.
const handledNotFoundContextKey = 'dartclaw.handled_not_found';

/// Header asking the browser to raise a toast once the swap has settled.
///
/// The payload is escaped to ASCII because a header carrying a non-Latin-1
/// message would be mangled on the wire.
Map<String, String> toastTriggerHeader(
  String type,
  String message, {
  String? sourceRef,
  bool persistent = false,
  bool recovered = false,
}) => {
  'HX-Trigger': _asciiJson({
    'dc:toast': {
      'type': type,
      'message': message,
      'sourceRef': ?sourceRef,
      if (persistent) 'persistent': true,
      if (recovered) 'recovered': true,
    },
  }),
};

String _asciiJson(Object value) {
  final buffer = StringBuffer();
  for (final unit in jsonEncode(value).codeUnits) {
    if (unit < 0x20 || unit > 0x7e) {
      buffer.write('\\u${unit.toRadixString(16).padLeft(4, '0')}');
    } else {
      buffer.writeCharCode(unit);
    }
  }
  return buffer.toString();
}

/// Whether the request is an HTMX SPA navigation that expects a fragment
/// (not a history-restore which needs the full page).
bool wantsFragment(Request request) {
  final isHx = request.headers['HX-Request'] == 'true';
  final isHistoryRestore = request.headers['HX-History-Restore-Request'] == 'true';
  return isHx && !isHistoryRestore;
}

/// Whether the request swaps the element with id [targetId] itself, so it wants that fragment alone.
///
/// A sidebar navigation is an HTMX request too, but it targets `#main-content` and selects from the full page, so a
/// page whose own controls swap a narrower root keys on the target, not the header.
bool wantsFragmentFor(Request request, String targetId) =>
    wantsFragment(request) && (request.headers['HX-Target']?.endsWith('#$targetId') ?? false);

/// Returns an HTML fragment response (used for SPA partial swaps).
Response htmlFragment(String html) => Response.ok(html, headers: htmlHeaders);
