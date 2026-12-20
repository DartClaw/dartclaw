import 'package:shelf/shelf.dart';

import '../../api/api_helpers.dart';
import '../../api/session_summary_routes.dart' show respondToMemoryReviewDecision;
import '../../auth/request_auth_context.dart';
import '../../conversation/session_findings.dart';
import '../../memory/memory_admin_service.dart';
import '../../memory/memory_prune_service.dart';
import '../../memory/memory_status_service.dart';
import '../../templates/memory_dashboard.dart';
import '../dashboard_page.dart';
import '../web_utils.dart';

class MemoryPage extends DashboardPage {
  new({this.memoryStatusServiceGetter, this.memoryPruneServiceGetter, this.memoryAdminServiceGetter});
  final MemoryStatusService? Function()? memoryStatusServiceGetter;
  final MemoryPruneService? Function()? memoryPruneServiceGetter;
  final MemoryAdminService? Function()? memoryAdminServiceGetter;
  @override
  String get route => '/memory';
  @override
  String get title => 'Memory';
  @override
  String? get icon => 'memory';
  @override
  String get navGroup => 'system';
  @override
  List<PageRouteDeclaration> get declaredRoutes => const [
    (method: 'POST', path: '/memory/prune'),
    (method: 'POST', path: '/memory/edit'),
    (method: 'POST', path: '/memory/remove'),
    (method: 'POST', path: '/memory/reviews/decision'),
    (method: 'GET', path: '/memory/reviews/reversal'),
    (method: 'POST', path: '/memory/reviews/reversal'),
  ];
  @override
  Future<Response> handler(Request request, PageContext context) async {
    final memService = memoryStatusServiceGetter?.call();
    if (memService == null) {
      return Response.internalServerError(
        body: 'Memory dashboard not available — workspace not configured',
        headers: htmlHeaders,
      );
    }
    if (request.method == 'POST' && request.url.path == 'memory/prune') {
      return _prune(memService, context);
    }
    if (request.method == 'POST' && request.url.path == 'memory/reviews/decision') {
      return _decideReview(request);
    }
    if (request.url.path == 'memory/reviews/reversal') {
      return (await _reviewReversal(request)).change(headers: {'cache-control': 'no-store'});
    }
    if (request.method == 'POST') return _mutate(request, context, memService);
    return _render(request, context, memService);
  }

  Future<Response> _render(
    Request request,
    PageContext context,
    MemoryStatusService memService, {
    String? selectorOverride,
    String? entryOverride,
    String? notice,
    int statusCode = 200,
  }) async {
    final admin = memoryAdminServiceGetter?.call();
    final selector = selectorOverride ?? request.url.queryParameters['corpus'];
    final params = request.url.queryParameters;
    final reviewsView = params['view'] == 'reviews';
    if (reviewsView && !requestHasAdminAccess(request)) return Response.forbidden('Review unavailable');
    final query = params['q'] ?? '';
    final pageNumber = int.tryParse(request.url.queryParameters['page'] ?? '') ?? 1;
    Map<String, dynamic>? administration;
    if (admin != null) {
      final inventory = await admin.inventory();
      try {
        administration = Map<String, dynamic>.from(
          await admin.list(selector: selector, query: query, page: pageNumber),
        );
        administration['corpora'] = inventory['corpora'];
        administration['notice'] = notice;
        final findings = admin.findings;
        if (findings != null) {
          if (requestHasAdminAccess(request)) {
            administration['reviews'] = await _reviews(
              findings,
              admin.reviewPrincipal(selector),
              selector ?? 'owner',
              pageNumber,
              params,
              reviewsView,
            );
          }
        }
        final entryId = entryOverride ?? request.url.queryParameters['entry'];
        if (entryId != null && entryId.isNotEmpty) {
          final detail = await admin.detail(selector: selector, id: entryId);
          if (detail['collectionRevision'] != administration['collectionRevision']) {
            administration['state'] = 'staleResult';
            administration['entries'] = const <Object>[];
            administration['notice'] = 'The selected corpus changed while loading. Reload its current entries.';
          } else {
            administration['detail'] = detail['entry'];
          }
          if (detail['entry'] == null && administration['state'] != 'staleResult') {
            administration['notice'] = 'That entry changed or is unavailable. Refresh this selected corpus.';
          }
        }
      } on MemoryAdminUnavailable {
        administration = {
          'corpora': inventory['corpora'],
          'selected': const {'selector': '', 'label': 'Unavailable corpus', 'kind': ''},
          'state': 'unavailable',
          'notice': 'The selected corpus is unavailable. Choose an available agent.',
          if (reviewsView)
            'reviews': {'active': true, 'detail': true, 'unavailable': true, 'backUrl': '/memory?view=reviews'},
        };
        statusCode = 200;
      } on ArgumentError {
        return Response(400, body: 'Invalid memory request', headers: htmlHeaders);
      } on Object {
        final selected = (inventory['corpora'] as List).cast<Map<String, Object?>>().firstWhere(
          (item) => item['selector'] == (selector ?? 'owner'),
          orElse: () => {'selector': '', 'label': 'Unavailable corpus', 'kind': ''},
        );
        administration = {
          'corpora': inventory['corpora'],
          'selected': selected,
          'state': 'unavailable',
          'notice': 'The selected corpus could not be read. Choose an available agent.',
        };
        statusCode = 503;
      }
    }
    final sidebarData = await context.sidebar.build();
    final selectedIsOwner = administration == null || (administration['selected'] as Map?)?['selector'] == 'owner';
    final status = selectedIsOwner && !reviewsView ? await memService.getStatus() : <String, dynamic>{};
    final page = memoryDashboardTemplate(
      status: status,
      sidebarData: sidebarData,
      navItems: context.navItems(activePage: title),
      workspacePath: context.config?.workspaceDir ?? '~/.dartclaw/workspace/',
      administration: administration,
      restartBannerHtml: context.restartBannerHtml(),
      appName: context.appName,
    );
    return Response(statusCode, body: page, headers: {...htmlHeaders, if (reviewsView) 'cache-control': 'no-store'});
  }

  Future<Response> _decideReview(Request request) async {
    final admin = memoryAdminServiceGetter?.call();
    final findings = admin?.findings;
    if (!requestHasAdminAccess(request) || admin == null || findings == null) {
      return jsonResponse(403, const {'status': 'unavailable'});
    }
    final query = request.url.queryParameters;
    final source = query['source'];
    final review = query['review'];
    if (source == null || review == null) return jsonResponse(400, const {'status': 'invalid'});
    try {
      return await respondToMemoryReviewDecision(
        request,
        findings,
        source,
        review,
        principal: admin.reviewPrincipal(query['corpus']),
      );
    } on MemoryAdminUnavailable {
      return jsonResponse(404, const {'status': 'unavailable'});
    }
  }

  Future<Response> _reviewReversal(Request request) async {
    final admin = memoryAdminServiceGetter?.call();
    final findings = admin?.findings;
    if (!requestHasAdminAccess(request) || admin == null || findings == null) {
      return jsonResponse(403, const {'status': 'unavailable'});
    }
    final query = request.url.queryParameters;
    final source = query['source'];
    final review = query['review'];
    if (source == null || review == null) return jsonResponse(400, const {'status': 'invalid'});
    String? decision;
    if (request.method == 'POST') {
      final decoded = await readJsonObject(request, maxBytes: 1024);
      if (decoded.error != null) return decoded.error!;
      final body = decoded.value!;
      if (body.length != 1 || body['decision'] is! String) {
        return jsonResponse(400, const {'status': 'invalid'});
      }
      decision = body['decision'] as String;
    }
    MemoryReversal result;
    try {
      result = await findings.reviewReversal(
        source,
        review,
        principal: admin.reviewPrincipal(query['corpus']),
        decision: decision,
      );
    } on MemoryAdminUnavailable {
      result = const MemoryReversal(MemoryReversalStatus.unavailable);
    }
    final status = result.status == MemoryReversalStatus.unavailable ? 404 : 200;
    return jsonResponse(status, result.toJson()).change(context: const {handledNotFoundContextKey: true});
  }

  Future<Map<String, Object?>> _reviews(
    SessionFindings findings,
    String principal,
    String selector,
    int page,
    Map<String, String> params,
    bool active,
  ) async {
    String url({int? page, String? source, String? review, String? summary}) => Uri(
      path: '/memory',
      queryParameters: {
        'view': 'reviews',
        'corpus': selector,
        if (page != null) 'page': page.toString(),
        'source': ?source,
        'review': ?review,
        'summary': ?summary,
      },
    ).toString();
    final source = params['source'];
    final review = params['review'];
    final summary = params['summary'];
    final hasDetail = active && (source != null || review != null || summary != null);
    final navigation = {
      'active': active,
      'overviewUrl': Uri(path: '/memory', queryParameters: {'corpus': selector}).toString(),
      'reviewsUrl': url(),
      'backUrl': url(page: page),
    };
    if (hasDetail) {
      final shown =
          source != null &&
          (review != null &&
                  summary == null &&
                  await findings.reviewDetail(source, review, principal: principal) != null ||
              summary != null && review == null && await findings.openPrivateNote(source, summary, principal) != null);
      return {
        ...navigation,
        'detail': true,
        'unavailable': !shown,
        if (shown) ...{'source': source, 'review': ?review, 'summary': ?summary, 'corpus': selector},
      };
    }
    final listing = await findings.reviewQueue(principal, page: page, pageSize: MemoryAdminService.pageSize);
    final sections = {
      'Pending': <Map<String, Object?>>[],
      'Applied': <Map<String, Object?>>[],
      'Handoff notes': <Map<String, Object?>>[],
    };
    for (final row in listing.rows) {
      final status = row['status'];
      final section = switch (status) {
        'saved' => 'Applied',
        'notes' => 'Handoff notes',
        _ => 'Pending',
      };
      sections[section]!.add({
        'title': row['title'],
        'state': switch (status) {
          'saved' when row['reversal'] == 'reversed' => 'Reversed',
          'saved' || 'notes' => null,
          'sourceChanged' => 'New evidence',
          'baseChanged' => 'Base changed',
          'outcomeUnknown' => 'Check approval outcome',
          _ => 'Pending',
        },
        'url': url(
          page: page,
          source: row['session_id'] as String,
          review: status == 'notes' ? null : row['id'] as String,
          summary: status == 'notes' ? row['id'] as String : null,
        ),
      });
    }
    return {
      ...navigation,
      'pending': listing.pending,
      if (page > 1) 'previousUrl': url(page: page - 1),
      if (listing.hasNext) 'nextUrl': url(page: page + 1),
      'hasRows': listing.rows.isNotEmpty,
      'sections': [
        for (final section in sections.entries)
          if (section.value.isNotEmpty) {'label': section.key, 'rows': section.value},
      ],
    };
  }

  Future<Response> _mutate(Request request, PageContext context, MemoryStatusService memService) async {
    final admin = memoryAdminServiceGetter?.call();
    if (admin == null) return Response(503, body: 'Memory administration unavailable', headers: htmlHeaders);
    final body = await readRequestBody(request, maxBytes: 16 * 1024);
    if (body.error != null) return body.error!;
    final Map<String, String> form;
    try {
      form = Uri.splitQueryString(body.body!);
    } on FormatException {
      return Response(400, body: 'Invalid memory form', headers: htmlHeaders);
    } on ArgumentError {
      return Response(400, body: 'Invalid memory form', headers: htmlHeaders);
    }
    final selector = form['corpus'];
    final id = form['id'] ?? '';
    final collectionRevision = int.tryParse(form['expectedCollectionRevision'] ?? '');
    final entryRevision = int.tryParse(form['expectedEntryRevision'] ?? '');
    if (selector == null || selector.isEmpty || id.isEmpty || collectionRevision == null || entryRevision == null) {
      return Response(400, body: 'Invalid memory revision', headers: htmlHeaders);
    }
    try {
      final result = await admin.apply(
        selector: selector,
        id: id,
        expectedCollectionRevision: collectionRevision,
        expectedEntryRevision: entryRevision,
        kind: request.url.path == 'memory/edit' ? 'revise' : 'remove',
        topic: form['topic'],
        content: form['content'],
        state: form['state'],
        reason: form['reason'],
      );
      final committed = result['canonicalOutcome'] == 'committed';
      final unchanged = result['canonicalOutcome'] == 'unchanged';
      final indexDegraded = result['indexOutcome'] == 'degraded';
      final notice = unchanged
          ? 'The selected canonical entry is already current; no changes were needed.'
          : committed
          ? request.url.path == 'memory/remove'
                ? 'Curated entry removed. ${MemoryAdminService.removalDisclosure}'
                : indexDegraded
                ? 'Canonical edit saved. Derived search index is degraded.'
                : 'Canonical edit saved and search index is current.'
          : 'This entry or collection changed. Refresh its current revision before trying again.';
      return await _render(
        request,
        context,
        memService,
        selectorOverride: selector,
        entryOverride: committed && request.url.path == 'memory/remove' ? null : id,
        notice: notice,
        statusCode: committed || unchanged ? 200 : 409,
      );
    } on MemoryAdminUnavailable {
      return Response(404, body: 'Selected corpus unavailable', headers: htmlHeaders);
    } on ArgumentError {
      return Response(400, body: 'Invalid memory operation', headers: htmlHeaders);
    }
  }

  Future<Response> _prune(MemoryStatusService statusService, PageContext context) async {
    final result = await memoryPruneServiceGetter?.call()?.prune();
    final type = result == null ? 'error' : 'success';
    final message = result == null
        ? 'Memory pruner not configured'
        : 'Archived ${result.entriesArchived}; de-duplicated ${result.duplicatesRemoved}; '
              '${result.entriesRemaining} entries remain';
    final fragment = memoryDashboardContentFragment(
      status: await statusService.getStatus(),
      workspacePath: context.config?.workspaceDir ?? '',
    );
    return Response.ok(fragment, headers: {...htmlHeaders, ...toastTriggerHeader(type, message)});
  }
}
