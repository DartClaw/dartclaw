import 'package:dartclaw_core/dartclaw_core.dart' show ImprovementProposalState;
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../../api/api_helpers.dart';
import '../../improvement/improvement_inbox.dart';
import '../../templates/improvements.dart';
import '../dashboard_page.dart';
import '../web_utils.dart';

/// Caps a Mark as filed submission: one issue URL.
const _maxFiledFormBytes = 8 * 1024;

/// The improvement inbox at `/improvements`, over [ImprovementInbox].
///
/// Loading either tab refreshes the open PR proposals from GitHub. The page owns its card modes and its three actions
/// as declared routes, each answering a fragment with 200, a refusal included.
class ImprovementsPage extends DashboardPage {
  new(this._inbox);

  final ImprovementInbox _inbox;

  @override
  String get route => '/improvements';

  @override
  String get title => 'Improvements';

  @override
  String? get icon => 'wrench';

  @override
  String get navGroup => 'work';

  @override
  List<PageRouteDeclaration> get declaredRoutes => const [
    (method: 'GET', path: '/improvements/<id>'),
    (method: 'POST', path: '/improvements/<id>/filed'),
    (method: 'POST', path: '/improvements/<id>/applied'),
    (method: 'POST', path: '/improvements/<id>/dismiss'),
  ];

  @override
  Future<Response> handler(Request request, PageContext context) async {
    final rawId = request.params['id'];
    if (rawId == null) return _page(request, context);
    final id = decodePathSegment(rawId);
    return switch ((request.method, request.requestedUri.pathSegments.last)) {
      ('POST', 'filed') => _filed(request, id),
      ('POST', 'applied') => _act(await _inbox.markApplied(id), success: 'Marked as applied'),
      ('POST', 'dismiss') => _act(await _inbox.dismiss(id), success: 'Proposal dismissed'),
      _ => _card(request, id),
    };
  }

  Future<Response> _page(Request request, PageContext context) async {
    final tab = request.url.queryParameters['tab'] == 'resolved'
        ? ImprovementsTab.resolved
        : ImprovementsTab.needsReview;
    final snapshot = await _inbox.load();
    if (_wantsContent(request)) {
      return Response.ok(
        improvementsContentFragment(snapshot: snapshot, tab: tab),
        headers: htmlHeaders,
      );
    }
    return Response.ok(
      improvementsPageTemplate(
        sidebarData: await context.sidebar.build(),
        navItems: context.navItems(activePage: title),
        snapshot: snapshot,
        tab: tab,
        restartBannerHtml: context.restartBannerHtml(),
        appName: context.appName,
      ),
      headers: htmlHeaders,
    );
  }

  /// `GET /improvements/<id>[?view=filed|dismiss]`: the card in that mode, for an in-row swap.
  Future<Response> _card(Request request, String id) async {
    final item = await _inbox.item(id);
    final now = DateTime.now();
    if (item == null) {
      // The swap replaces the card, so an empty answer removes a card whose proposal is gone.
      return wantsFragment(request)
          ? Response.ok('', headers: {...htmlHeaders, ..._toast(ImprovementAction.notFound)})
          : Response.notFound('Proposal not found', headers: htmlHeaders);
    }
    final mode = switch (request.url.queryParameters['view']) {
      'filed' => ProposalCardMode.filed,
      'dismiss' => ProposalCardMode.dismiss,
      _ => ProposalCardMode.plain,
    };
    final card = proposalCardFragment(item, now: now, mode: mode);
    if (mode != ProposalCardMode.plain && item.proposal.state != ImprovementProposalState.open) {
      return Response.ok(card, headers: {...htmlHeaders, ..._toast(ImprovementAction.alreadyResolved)});
    }
    return Response.ok(card, headers: htmlHeaders);
  }

  Future<Response> _filed(Request request, String id) async {
    final body = await readRequestBody(request, maxBytes: _maxFiledFormBytes);
    if (body.error != null) return body.error!;
    final Map<String, String> form;
    try {
      form = Uri.splitQueryString(body.body!);
    } on ArgumentError {
      return errorResponse(400, 'INVALID_INPUT', 'Request body must be form-encoded');
    } on FormatException {
      return errorResponse(400, 'INVALID_INPUT', 'Request body must be form-encoded');
    }
    final issueUrl = form['issue_url'] ?? '';
    final action = await _inbox.markFiled(id, issueUrl: issueUrl);
    if (action == ImprovementAction.invalidIssueUrl) {
      return Response.ok(
        improvementsContentFragment(
          snapshot: await _inbox.load(refresh: false),
          tab: ImprovementsTab.needsReview,
          filedForm: (id: id, value: issueUrl, error: _invalidIssueUrl),
        ),
        headers: htmlHeaders,
      );
    }
    return _act(action, success: 'Marked as filed');
  }

  /// Answers an action with the re-read Needs review content and a toast naming its outcome.
  Future<Response> _act(ImprovementAction action, {required String success}) async {
    final content = improvementsContentFragment(
      snapshot: await _inbox.load(refresh: false),
      tab: ImprovementsTab.needsReview,
    );
    return Response.ok(
      content,
      headers: {
        ...htmlHeaders,
        ..._toast(action, success: success),
      },
    );
  }

  static Map<String, String> _toast(ImprovementAction action, {String success = ''}) => switch (action) {
    ImprovementAction.done => toastTriggerHeader('success', success),
    ImprovementAction.notFound => toastTriggerHeader('error', 'Proposal not found'),
    ImprovementAction.alreadyResolved => toastTriggerHeader('error', 'This proposal was already resolved'),
    ImprovementAction.notApplicable => toastTriggerHeader('error', 'This action does not apply to this proposal'),
    ImprovementAction.invalidIssueUrl => toastTriggerHeader('error', _invalidIssueUrl),
  };

  static const _invalidIssueUrl = 'Enter a full https:// URL, or leave it empty.';

  /// A tab swapping `#improvements-content` gets that fragment alone. A sidebar navigation is an HTMX request too,
  /// but it targets `#main-content` and selects from the full page, so it keys on the target, not the header.
  static bool _wantsContent(Request request) =>
      wantsFragment(request) && (request.headers['HX-Target']?.endsWith('improvements-content') ?? false);
}
