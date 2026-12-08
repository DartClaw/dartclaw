import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/improvement/improvement_inbox.dart';
import 'package:dartclaw_runtime/src/web/pages/improvements_page.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../../improvement/improvement_inbox_fixture.dart';
import '../../test_utils.dart';

void main() {
  setUpAll(() async => initTemplates(await resolveTemplatesDir()));
  tearDownAll(resetTemplates);

  late Directory tempDir;
  late KvService kv;
  late _StubInbox inbox;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('improvements_page_test_');
    kv = KvService(filePath: '${tempDir.path}/kv.json');
    inbox = _StubInbox(_fixtureSnapshot());
  });

  tearDown(() async {
    await kv.dispose();
    tempDir.deleteSync(recursive: true);
  });

  Future<({int status, String body, Map<String, String> headers})> send(
    String method,
    String path, {
    Map<String, String>? form,
    bool htmx = false,
    String? target,
  }) async {
    final registry = PageRegistry()..register(ImprovementsPage(inbox));
    final handler = webRoutes(
      SessionService(baseDir: tempDir.path),
      MessageService(baseDir: tempDir.path),
      kvService: kv,
      pageRegistry: registry,
    ).call;
    final response = await handler(
      Request(
        method,
        Uri.parse('http://localhost$path'),
        headers: {
          if (htmx) 'HX-Request': 'true',
          'HX-Target': ?target,
          if (form != null) 'content-type': 'application/x-www-form-urlencoded',
        },
        body: form?.entries
            .map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
            .join('&'),
      ),
    );
    return (status: response.statusCode, body: await response.readAsString(), headers: response.headers);
  }

  Future<String> page([String path = '/improvements']) async {
    final response = await send('GET', path);
    expect(response.status, 200);
    return response.body;
  }

  Map<String, dynamic>? toastOf(Map<String, String> headers) {
    final trigger = headers['hx-trigger'];
    return trigger == null ? null : (jsonDecode(trigger) as Map<String, dynamic>)['dc:toast'] as Map<String, dynamic>;
  }

  String cardOf(String html, String id) {
    final start = html.indexOf('id="proposal-$id"');
    expect(start, isNot(-1), reason: 'card $id is rendered');
    final end = html.indexOf('</article>', start);
    return html.substring(start, end);
  }

  test('route, title, icon and navGroup read /improvements, Improvements, wrench and work', () {
    final improvements = ImprovementsPage(inbox);
    expect(
      (improvements.route, improvements.title, improvements.icon, improvements.navGroup),
      ('/improvements', 'Improvements', 'wrench', 'work'),
    );
    expect(improvements.declaredRoutes, [
      (method: 'GET', path: '/improvements/<id>'),
      (method: 'POST', path: '/improvements/<id>/filed'),
      (method: 'POST', path: '/improvements/<id>/applied'),
      (method: 'POST', path: '/improvements/<id>/dismiss'),
    ]);
    final registry = PageRegistry()..register(improvements);
    expect(registry.resolve('/improvements'), same(improvements));
  });

  group('S02 Needs review', () {
    test('lists A, B and C with heading, fix, target, project, raised and evidence', () async {
      final html = await page();

      expect(html, contains('aria-current="page"'));
      expect(RegExp(r'class="tab active"[^>]*>Needs review \(3\)</a>').hasMatch(html), isTrue);
      expect(html, contains('>Resolved (5)</a>'));
      final order = ['proposal-a', 'proposal-b', 'proposal-c'].map((id) => html.indexOf('id="proposal-$id"')).toList();
      expect(order, everyElement(isNot(-1)));
      expect(order, orderedEquals([...order]..sort()));
      expect(html, isNot(contains('id="proposal-proposal-g"')));

      final a = cardOf(html, 'proposal-a');
      expect(a, contains('<h2 class="t-heading">Implementation starts before the project\'s skills are read</h2>'));
      expect(a, contains('>Fix</span><span>Fix for proposal-a.</span>'));
      expect(a, contains('<span>Project file</span> <code>workflows/implement-story.yaml</code>'));
      expect(a, contains('<dd>Website</dd>'));
      expect(a, contains('href="/workflows/run-proposer">improvement-proposals run</a>'));
      expect(a, contains('>3 runs</summary>'));

      final b = cardOf(html, 'proposal-b');
      expect(b, contains('<span>AndThen skill</span> <code>andthen:review</code>'));
      expect(b, contains('>4 runs</summary>'));
      expect(b, contains('<span class="chip">Workflow run</span>'));
      expect(b, contains('<a href="/workflows/run-1">implement-story</a>'));
      expect(b, contains('<span class="chip">Task</span>'));
      expect(b, contains('<a href="/tasks/task-1">Add retry to webhook sender</a>'));
      expect(b, contains('>15 Nov</span>'));
      expect(b, contains('<span class="improvements-muted">deleted run</span>'));
      expect('deleted run'.allMatches(b), hasLength(1));
    });

    test('A carries its PR badge, the Open PR link and note, and no approve control', () async {
      final a = cardOf(await page(), 'proposal-a');

      expect(a, contains('<span class="status-badge">PR #212 open</span>'));
      expect(
        a,
        contains(
          '<a class="btn btn-ghost" target="_blank" rel="noopener noreferrer" title="Opens the PR on GitHub" '
          'href="https://github.com/acme/website/pull/212">Open PR #212</a>',
        ),
      );
      expect(a, contains('Approve by merging the PR; close it to reject.'));
      expect(a, isNot(contains('Approve<')));
      expect(a, isNot(contains('hx-post')));
      expect(a, isNot(contains('Dismiss')));
    });

    test('B and C carry their draft disclosures and actions', () async {
      final html = await page();
      final b = cardOf(html, 'proposal-b');
      expect(b, contains('<span class="status-badge">Issue draft</span>'));
      expect(b, contains('<summary>View draft</summary>'));
      expect(b, contains('<h3 class="t-label">Review skill reports style nits as gating findings</h3>'));
      expect(b, contains(InboxFixture.b.draftBody!.split('\n').last));
      expect(b, contains('data-action="click->dc-improvements#copy">Copy</button>'));
      expect(b, contains('hx-get="/improvements/proposal-b?view=filed"'));
      expect(b, contains('>Mark as filed</button>'));
      expect(b, contains('hx-get="/improvements/proposal-b?view=dismiss"'));

      final c = cardOf(html, 'proposal-c');
      expect(c, contains('<span class="status-badge">Patch draft</span>'));
      expect(c, contains('<summary>View patch</summary>'));
      expect(c, contains('+## Test plan'));
      expect(c, isNot(contains('Copy</button>')));
      expect(c, contains('hx-post="/improvements/proposal-c/applied"'));
      expect(c, contains('>Mark as applied</button>'));
      expect(c, contains('hx-get="/improvements/proposal-c?view=dismiss"'));
    });

    test('a draft title drops the Markdown heading marker its first line opens with', () async {
      final headed = InboxFixture.proposal(
        'headed',
        project: 'website',
        problem: 'p',
        target: InboxFixture.skillB,
        createdAt: DateTime(2026, 11, 26),
        kind: ImprovementProposalKind.issueDraft,
        draftBody: '## Split schema changes\n\nBody.',
      );
      inbox.snapshot = _snapshot([headed]);
      final card = cardOf(await page(), 'headed');
      expect(card, contains('<h3 class="t-label">Split schema changes</h3>'));
      expect(card, contains('## Split schema changes\n\nBody.</pre>'));
    });

    test('the strip names the refresh time of this load', () async {
      expect(await page(), contains('PR state from GitHub · refreshed 14:32'));
    });
  });

  test('S04 a stale snapshot shows the banner, the as-of badge and the last refresh', () async {
    inbox.snapshot = _fixtureSnapshot(failedIds: {'proposal-a'}, staleSince: InboxFixture.aRefreshedAt);
    final html = await page();

    expect(html, contains("GitHub can't be reached. PR states are as of 20 Nov 14:02 and may be out of date."));
    expect(cardOf(html, 'proposal-a'), contains('>PR #212 open (as of 14:02)</span>'));
    expect(html, contains('PR state from GitHub · last refreshed 20 Nov 14:02'));
    expect(html, isNot(contains('PR state from GitHub · refreshed')));

    final never = InboxFixture.proposal(
      'pr-new',
      project: 'website',
      problem: 'new',
      target: InboxFixture.projectFileA,
      createdAt: DateTime(2026, 11, 26),
      kind: ImprovementProposalKind.pullRequest,
      url: 'https://github.com/acme/website/pull/300',
    );
    inbox.snapshot = _snapshot([never, ...InboxFixture.all], failedIds: {'pr-new'}, stale: true);
    final unknown = await page();
    expect(unknown, contains("GitHub can't be reached. PR states may be out of date."));
    expect(cardOf(unknown, 'pr-new'), contains('>PR #300 (state unknown)</span>'));
  });

  group('S05 Resolved', () {
    test('lists G, D, E, F and H with their badges and resolution lines and no actions', () async {
      final html = await page('/improvements?tab=resolved');

      expect(RegExp(r'class="tab active"[^>]*>Resolved \(5\)</a>').hasMatch(html), isTrue);
      final ids = ['g', 'd', 'e', 'f', 'h'].map((id) => html.indexOf('id="proposal-proposal-$id"')).toList();
      expect(ids, everyElement(isNot(-1)));
      expect(ids, orderedEquals([...ids]..sort()));
      expect(html, isNot(contains('id="proposal-proposal-a"')));
      for (final id in ['g', 'd', 'h']) {
        expect(
          cardOf(html, 'proposal-$id'),
          contains('<span class="status-badge status-badge-success">Approved</span>'),
        );
      }
      for (final id in ['e', 'f']) {
        expect(cardOf(html, 'proposal-$id'), contains('<span class="status-badge status-badge-muted">Rejected</span>'));
      }
      for (final id in ['g', 'd', 'e', 'f', 'h']) {
        final card = cardOf(html, 'proposal-$id');
        expect(card, isNot(contains('hx-post')), reason: id);
        expect(card, isNot(contains('hx-get')), reason: id);
      }

      String resolution(String id) {
        final card = cardOf(html, 'proposal-$id');
        final start = card.indexOf('<p class="improvements-resolution">');
        return card.substring(start).replaceAll(RegExp('<[^>]+>'), '').trim();
      }

      expect(resolution('g'), 'ResolutionFiled as IT-HUSET/andthen issue 87 on 15 Nov');
      expect(cardOf(html, 'proposal-g'), contains('href="https://github.com/IT-HUSET/andthen/issues/87"'));
      expect(resolution('d'), 'ResolutionPR #198 merged 12 Nov');
      expect(resolution('e'), 'ResolutionPR #201 closed without merge 9 Nov');
      expect(resolution('f'), 'ResolutionIssue draft dismissed 3 Nov');
      expect(resolution('h'), 'ResolutionPatch draft marked applied 1 Nov');
      expect(cardOf(html, 'proposal-d'), contains('>10 Nov</span>'));
    });

    test('a filed draft with no URL, a dismissed patch draft and a dismissed missing PR read their lines', () async {
      final resolvedAt = DateTime(2026, 11, 20, 9);
      inbox.snapshot = _snapshot([
        InboxFixture.proposal(
          'filed-bare',
          project: 'website',
          problem: 'p',
          target: InboxFixture.skillB,
          createdAt: DateTime(2026, 11, 19),
          kind: ImprovementProposalKind.issueDraft,
          draftBody: 'x',
          state: ImprovementProposalState.approved,
          resolvedAt: resolvedAt,
        ),
        InboxFixture.proposal(
          'patch-dismissed',
          project: 'website',
          problem: 'p',
          target: InboxFixture.projectFileC,
          createdAt: DateTime(2026, 11, 18),
          kind: ImprovementProposalKind.patchDraft,
          draftBody: 'x',
          state: ImprovementProposalState.rejected,
          resolvedAt: resolvedAt,
        ),
        InboxFixture.proposal(
          'pr-gone',
          project: 'website',
          problem: 'p',
          target: InboxFixture.projectFileA,
          createdAt: DateTime(2026, 11, 17),
          kind: ImprovementProposalKind.pullRequest,
          url: 'https://github.com/acme/website/pull/404',
          remoteStatus: 'not_found',
          state: ImprovementProposalState.rejected,
          resolvedAt: resolvedAt,
        ),
      ]);
      final html = await page('/improvements?tab=resolved');
      expect(cardOf(html, 'filed-bare'), contains('<span>Filed on 20 Nov</span>'));
      expect(cardOf(html, 'patch-dismissed'), contains('<span>Patch draft dismissed 20 Nov</span>'));
      expect(cardOf(html, 'pr-gone'), contains('<span>PR #404 not found, dismissed 20 Nov</span>'));
    });

    test('a tab press swaps the content in place, pushing its URL, and loads once like a full GET', () async {
      final full = await send('GET', '/improvements');
      expect(full.body, contains('<!DOCTYPE html>'));
      expect(inbox.loads, [true]);
      expect(full.body, contains('hx-get="/improvements?tab=resolved"'));
      expect(full.body, contains('hx-target="#improvements-content" hx-swap="outerHTML" hx-push-url="true"'));

      final swap = await send('GET', '/improvements?tab=resolved', htmx: true, target: 'div#improvements-content');
      expect(swap.status, 200);
      expect(swap.body, startsWith('<div class="content-inner improvements-page" id="improvements-content">'));
      expect(swap.body, isNot(contains('<!DOCTYPE html>')));
      expect(swap.body, isNot(contains('id="main-content"')));
      expect(swap.body, contains('id="proposal-proposal-g"'));
      expect(inbox.loads, [true, true]);
    });
  });

  group('S06 the approval rate', () {
    String strip(String html) => html.substring(
      html.indexOf('<section class="card improvements-strip"'),
      html.indexOf('</section>', html.indexOf('<section class="card improvements-strip"')),
    );

    test('reads approved ÷ resolved with both counts and a labelled meter', () async {
      final html = strip(await page());
      expect(html, contains('<span class="t-metric">60%</span>'));
      expect(html, contains('<span>3 approved ÷ 5 resolved</span>'));
      expect(html, contains('aria-label="Approval rate 60%, 3 approved of 5 resolved"'));
      expect(html, contains('style="width:60%"'));
      expect(html, isNot(contains('meter--empty')));

      inbox.snapshot = _snapshot([InboxFixture.a, InboxFixture.g, InboxFixture.d, InboxFixture.e]);
      final second = strip(await page());
      expect(second, contains('<span class="t-metric">67%</span>'));
      expect(second, contains('<span>2 approved ÷ 3 resolved</span>'));
    });

    test('with nothing resolved it reads a dash and an empty meter, never 0%', () async {
      inbox.snapshot = _snapshot([InboxFixture.a, InboxFixture.b, InboxFixture.c]);
      final html = await page();
      final rate = strip(html);
      expect(rate, contains('<span class="t-metric">–</span>'));
      expect(rate, contains('<span>No resolved proposals yet</span>'));
      expect(rate, contains('meter--empty'));
      expect(rate, contains('aria-label="Approval rate not available, no resolved proposals"'));
      expect(html, isNot(contains('0%')));
    });
  });

  group('S10 empty states', () {
    test('no proposals shows the empty inbox with its action, dashes and no refresh note', () async {
      inbox.snapshot = _snapshot(const []);
      for (final path in ['/improvements', '/improvements?tab=resolved']) {
        final html = await page(path);
        expect(html, contains('>Needs review (0)</a>'), reason: path);
        expect(html, contains('>Resolved (0)</a>'), reason: path);
        expect(html, contains('<span class="t-metric">–</span>'), reason: path);
        expect(html, contains('<p class="empty-state-title t-label">No proposals yet</p>'), reason: path);
        expect(
          html,
          contains('The improvement workflow raises a proposal when the same correction shows up in 3 separate runs.'),
        );
        expect(html, contains('href="/workflows" hx-get="/workflows"'), reason: path);
        expect(html, contains('>Run the improvement workflow</a>'), reason: path);
        expect(html, isNot(contains('PR state from GitHub')), reason: path);
      }
    });

    test('an empty tab says what will appear there, with no action', () async {
      inbox.snapshot = _snapshot([InboxFixture.g, InboxFixture.f]);
      final review = await page();
      expect(review, contains('<p class="empty-state-title t-label">Nothing to review</p>'));
      expect(review, contains('New proposals appear here when the improvement workflow raises one.'));
      expect(review, isNot(contains('Run the improvement workflow')));

      inbox.snapshot = _snapshot([InboxFixture.b]);
      final resolved = await page('/improvements?tab=resolved');
      expect(resolved, contains('<p class="empty-state-title t-label">Nothing resolved yet</p>'));
      expect(
        resolved,
        contains(
          'A proposal moves here when its PR is merged or closed, or when you file, apply or dismiss its draft.',
        ),
      );
      expect(resolved, isNot(contains('Run the improvement workflow')));
    });
  });

  test('SC02 proposal text renders escaped, and a non-https URL renders no href', () async {
    const payload = '<img src=x onerror=alert(1)>';
    final hostile = InboxFixture.proposal(
      'hostile',
      project: 'website',
      problem: payload,
      target: const ProposalTarget(kind: ProposalTargetKind.projectFile, value: payload),
      createdAt: DateTime(2026, 11, 26),
      kind: ImprovementProposalKind.issueDraft,
      draftBody: payload,
    );
    final hostileFix = ImprovementProposal(
      id: hostile.id,
      projectId: hostile.projectId,
      runId: hostile.runId,
      pattern: hostile.pattern,
      problem: payload,
      fix: payload,
      target: hostile.target,
      citedRuns: hostile.citedRuns,
      evidenceCount: 3,
      kind: hostile.kind,
      draftBody: payload,
      createdAt: hostile.createdAt,
    );
    final badPr = InboxFixture.proposal(
      'bad-pr',
      project: 'website',
      problem: 'p',
      target: InboxFixture.projectFileA,
      createdAt: DateTime(2026, 11, 25),
      kind: ImprovementProposalKind.pullRequest,
      url: 'javascript:alert(1)',
      remoteStatus: 'open',
      stateRefreshedAt: DateTime(2026, 11, 25),
    );
    final badIssue = InboxFixture.proposal(
      'bad-issue',
      project: 'website',
      problem: 'p',
      target: InboxFixture.skillB,
      createdAt: DateTime(2026, 11, 24),
      kind: ImprovementProposalKind.issueDraft,
      url: 'javascript:alert(1)',
      state: ImprovementProposalState.approved,
      resolvedAt: DateTime(2026, 11, 25),
    );
    inbox.snapshot = _snapshot([hostileFix, badPr, badIssue]);

    final review = await page();
    expect(review, isNot(contains(payload)));
    expect('&lt;img src=x onerror=alert(1)&gt;'.allMatches(cardOf(review, 'hostile')).length, greaterThanOrEqualTo(4));
    expect(review, isNot(contains('href="javascript:')));
    expect(cardOf(review, 'bad-pr'), isNot(contains('Open PR')));

    final resolved = await page('/improvements?tab=resolved');
    expect(resolved, isNot(contains('href="javascript:')));
    expect(cardOf(resolved, 'bad-issue'), contains('<span>javascript:alert(1)</span>'));
  });

  group('an unpublished proposal', () {
    test('shows Not published, the publish error and Dismiss, and no draft action', () async {
      inbox.snapshot = _snapshot(
        [InboxFixture.unpublished, ...InboxFixture.all],
        publishErrors: {'proposal-u': '${InboxFixture.unpublishedDetail} <b>'},
      );
      final u = cardOf(await page(), 'proposal-u');

      expect(u, contains('<span class="status-badge status-badge-warning">Not published</span>'));
      expect(u, contains('>Error</span><span>${InboxFixture.unpublishedDetail} &lt;b&gt;</span>'));
      expect(u, contains('Publishing did not finish. Dismiss the proposal to clear it.'));
      expect(
        u,
        contains(
          '<button class="btn btn-ghost" type="button" hx-target="closest article" hx-swap="outerHTML" '
          'hx-get="/improvements/proposal-u?view=dismiss">Dismiss</button>',
        ),
      );
      expect(u, isNot(contains('Mark as')));
      expect(u, isNot(contains('Open PR')));

      final dismiss = await send('GET', '/improvements/proposal-u?view=dismiss', htmx: true);
      expect(dismiss.body, contains('class="delete-confirm-bar improvements-confirm" role="alert"'));
      expect(dismiss.body, contains('hx-post="/improvements/proposal-u/dismiss"'));
    });

    test('once its run ended without a reported error it shows Not published and Dismiss, and no error line', () async {
      inbox.snapshot = _snapshot([InboxFixture.unpublished]);
      final u = cardOf(await page(), 'proposal-u');

      expect(u, contains('>Not published</span>'));
      expect(u, contains('hx-get="/improvements/proposal-u?view=dismiss"'));
      expect(u, isNot(contains('>Error</span>')));
    });

    test('while its run is still publishing it reads Publishing… and offers no Dismiss', () async {
      inbox.snapshot = _snapshot([InboxFixture.unpublished], publishing: {'proposal-u'});
      final u = cardOf(await page(), 'proposal-u');

      expect(u, contains('<span class="status-badge status-badge-running">Publishing…</span>'));
      expect(u, contains('The improvement run is still publishing this proposal.'));
      expect(u, isNot(contains('Not published')));
      expect(u, isNot(contains('Publishing did not finish')));
      expect(u, isNot(contains('Dismiss')));

      final dismiss = await send('GET', '/improvements/proposal-u?view=dismiss', htmx: true);
      expect(dismiss.body, isNot(contains('delete-confirm-bar')));
      expect(dismiss.body, isNot(contains('hx-post="/improvements/proposal-u/dismiss"')));
    });
  });

  group('S07/S08 card modes', () {
    test('view=filed opens the form, view=dismiss the confirm bar, and no view restores the card', () async {
      final filed = await send('GET', '/improvements/proposal-b?view=filed', htmx: true);
      expect(filed.status, 200);
      expect(filed.body, startsWith('<article class="card improvements-proposal" id="proposal-proposal-b">'));
      expect(filed.body, contains('>Issue URL (optional)</label>'));
      expect(filed.body, contains('name="issue_url"'));
      expect(filed.body, contains('hx-post="/improvements/proposal-b/filed"'));
      expect(filed.body, contains('<button class="btn btn-primary" type="submit">Mark as filed</button>'));
      expect(filed.body, contains('>Cancel</button>'));
      expect(filed.body, isNot(contains('hx-get="/improvements/proposal-b?view=filed"')));

      final dismiss = await send('GET', '/improvements/proposal-b?view=dismiss', htmx: true);
      expect(dismiss.body, contains('class="delete-confirm-bar improvements-confirm" role="alert"'));
      expect(dismiss.body, contains('Dismiss this proposal? It moves to Resolved as rejected.'));
      expect(dismiss.body, contains('hx-post="/improvements/proposal-b/dismiss"'));
      expect(dismiss.body, isNot(contains('<dialog')));

      final plain = await send('GET', '/improvements/proposal-b', htmx: true);
      expect(plain.body, contains('hx-get="/improvements/proposal-b?view=filed"'));
      expect(plain.body, isNot(contains('name="issue_url"')));
      expect(plain.body, isNot(contains('delete-confirm-bar')));
      expect(inbox.loads, isEmpty);
    });

    test('a non-HTMX GET for an unknown id answers 404', () async {
      expect((await send('GET', '/improvements/no-such-id')).status, 404);
      final htmx = await send('GET', '/improvements/no-such-id?view=filed', htmx: true);
      expect((htmx.status, htmx.body, toastOf(htmx.headers)?['message']), (200, '', 'Proposal not found'));
    });
  });

  group('S07/S08/S09 actions', () {
    test('each POST calls the inbox with the id and answers the Needs review content with its toast', () async {
      final cases = <(String, Map<String, String>?, ImprovementAction), (String, String, String)>{
        ('filed', {'issue_url': InboxFixture.issueG}, .done): ('markFiled', 'success', 'Marked as filed'),
        ('applied', null, .done): ('markApplied', 'success', 'Marked as applied'),
        ('dismiss', null, .done): ('dismiss', 'success', 'Proposal dismissed'),
        ('applied', null, .notApplicable): ('markApplied', 'error', 'This action does not apply to this proposal'),
        ('filed', {'issue_url': ''}, .alreadyResolved): ('markFiled', 'error', 'This proposal was already resolved'),
        ('dismiss', null, .notFound): ('dismiss', 'error', 'Proposal not found'),
      };
      for (final MapEntry(key: (action, form, answer), value: (call, type, message)) in cases.entries) {
        inbox
          ..answer = answer
          ..calls.clear()
          ..loads.clear();
        final response = await send('POST', '/improvements/proposal-b/$action', form: form ?? const {}, htmx: true);

        expect(response.status, 200, reason: '$action $answer');
        expect(response.body, startsWith('<div class="content-inner improvements-page" id="improvements-content">'));
        expect(RegExp(r'class="tab active"[^>]*>Needs review').hasMatch(response.body), isTrue);
        expect(inbox.calls, ['$call proposal-b${form == null ? '' : ' ${form['issue_url']}'}'], reason: action);
        expect(inbox.loads, [false], reason: 'an action re-reads without a refresh');
        expect(toastOf(response.headers), {'type': type, 'message': message}, reason: '$action $answer');
      }
    });

    test('an invalid issue URL keeps the form open with the value and the field error', () async {
      inbox.answer = ImprovementAction.invalidIssueUrl;
      final response = await send('POST', '/improvements/proposal-b/filed', form: {'issue_url': 'ftp://example.com/x'});

      expect(response.status, 200);
      final b = cardOf(response.body, 'proposal-b');
      expect(b, contains('value="ftp://example.com/x"'));
      expect(b, contains('aria-invalid="true"'));
      expect(b, contains('Enter a full https:// URL, or leave it empty.'));
      expect(toastOf(response.headers), isNull);
    });
  });
}

/// The inbox fixture as one load finds it, GitHub having answered A as open at 14:32.
ImprovementInboxSnapshot _fixtureSnapshot({Set<String> failedIds = const {}, DateTime? staleSince}) =>
    _snapshot(InboxFixture.all, failedIds: failedIds, stale: staleSince != null, staleAt: staleSince);

ImprovementInboxSnapshot _snapshot(
  List<ImprovementProposal> proposals, {
  Set<String> failedIds = const {},
  Map<String, String> publishErrors = const {},
  Set<String> publishing = const {},
  bool stale = false,
  DateTime? staleAt,
}) {
  const runs = <String, ImprovementRunLink>{
    'task-1': (title: 'Add retry to webhook sender', href: '/tasks/task-1'),
    'task-2': (title: 'Migrate settings page', href: '/tasks/task-2'),
    'run-1': (title: 'implement-story', href: '/workflows/run-1'),
    'run-2': (title: 'review', href: '/workflows/run-2'),
  };
  const names = {'website': 'Website', 'cookbook': 'Cookbook', 'intranet': 'Intranet'};
  final items = [
    for (final proposal in proposals)
      ImprovementInboxItem(
        proposal: proposal,
        projectName: names[proposal.projectId] ?? proposal.projectId,
        proposerRun: (title: 'improvement-proposals', href: '/workflows/${InboxFixture.proposerRunId}'),
        citations: [for (final citation in proposal.citedRuns) (citation: citation, run: runs[citation.id])],
        refreshFailed: failedIds.contains(proposal.id),
        publishError: publishErrors[proposal.id],
        publishing: publishing.contains(proposal.id),
      ),
  ];
  final hasOpenPr = proposals.any(
    (proposal) =>
        proposal.state == ImprovementProposalState.open && proposal.kind == ImprovementProposalKind.pullRequest,
  );
  final loadedAt = DateTime(2026, 11, 26, 14, 32);
  return ImprovementInboxSnapshot(
    loadedAt: loadedAt,
    needsReview: [
      for (final item in items)
        if (item.proposal.state == ImprovementProposalState.open) item,
    ],
    resolved: [
      for (final item in items)
        if (item.proposal.state != ImprovementProposalState.open) item,
    ],
    refreshedAt: hasOpenPr && !stale ? loadedAt : null,
    staleSince: stale ? PullRequestStaleness(staleAt) : null,
  );
}

/// Answers fixed snapshots and records every call, so the page is tested against the inbox's contract alone.
final class _StubInbox implements ImprovementInbox {
  new(this.snapshot);

  ImprovementInboxSnapshot snapshot;
  ImprovementAction answer = ImprovementAction.done;
  final calls = <String>[];

  /// The `refresh` flag of each `load` call.
  final loads = <bool>[];

  @override
  Future<ImprovementInboxSnapshot> load({DateTime? now, bool refresh = true}) async {
    loads.add(refresh);
    return snapshot;
  }

  @override
  Future<ImprovementInboxItem?> item(String id) async =>
      [...snapshot.needsReview, ...snapshot.resolved].where((item) => item.proposal.id == id).firstOrNull;

  @override
  Future<ImprovementAction> markFiled(String id, {String? issueUrl, DateTime? now}) async {
    calls.add('markFiled $id $issueUrl');
    return answer;
  }

  @override
  Future<ImprovementAction> markApplied(String id, {DateTime? now}) async {
    calls.add('markApplied $id');
    return answer;
  }

  @override
  Future<ImprovementAction> dismiss(String id, {DateTime? now}) async {
    calls.add('dismiss $id');
    return answer;
  }
}
