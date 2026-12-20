import 'package:dartclaw_core/dartclaw_core.dart' show AllowlistRowRef;

import '../auth/source_link_token.dart';

/// Confines host-mediated source links to their issuing channel Reader.
final class SourceLinkSharing({required String? baseUrl, required bool signed, required String? key}) {
  final Uri? _base = Uri.tryParse(baseUrl ?? '');
  final String? _tokenKey = signed ? key : null;
  final bool _canValidate = !signed || key != null;

  static const _unavailable = '[source-unavailable]';
  static final _links = RegExp(r'''(?:https?://|/)[^\s<>"'()|{}\[\]\\`]+''', caseSensitive: false);
  static final _routeSegments = Uri.parse(sourceLinkPath).pathSegments;
  static final _trailingPunctuation = RegExp(r'[.,;!]+$');

  String filter(String text, AllowlistRowRef? recipient) => text.replaceAllMapped(_links, (match) {
    final span = match.group(0)!;
    final link = span.replaceFirst(_trailingPunctuation, '');
    final uri = Uri.tryParse(link);
    if (uri == null) return span;
    final unavailable = '$_unavailable${span.substring(link.length)}';
    final segments = uri.path.split('/');
    try {
      if (segments.length < _routeSegments.length ||
          !segments
              .skip(segments.length - _routeSegments.length)
              .indexed
              .every((segment) => Uri.decodeComponent(segment.$2) == _routeSegments[segment.$1])) {
        return span;
      }
    } on FormatException {
      return span;
    }
    final onDeployment = !uri.hasAuthority || (uri.host == _base?.host && (!uri.hasScheme || uri.port == _base?.port));
    final String? token;
    try {
      token = uri.queryParameters['t'];
    } on FormatException {
      return unavailable;
    }
    final target = token == null || !_canValidate ? null : validateSourceLinkToken(token, key: _tokenKey);
    if (target == null && !onDeployment) return span;
    return target?.reader != null && target?.reader == recipient?.id ? span : unavailable;
  });

  /// Filters native blocks and cards as well as a delivery's plain text.
  Map<String, dynamic> filterPayload(Map<String, dynamic> payload, AllowlistRowRef? recipient) {
    final filtered = <String, dynamic>{};
    for (final MapEntry(:key, :value) in payload.entries) {
      final content = _filterValue(value, recipient);
      if (key == 'url' && content == _unavailable) continue;
      filtered[key] = content;
    }
    return filtered;
  }

  Object? _filterValue(Object? value, AllowlistRowRef? recipient) => switch (value) {
    final String text => filter(text, recipient),
    final Map<String, dynamic> map => filterPayload(map, recipient),
    final List<Object?> items => [for (final item in items) _filterValue(item, recipient)],
    _ => value,
  };
}
