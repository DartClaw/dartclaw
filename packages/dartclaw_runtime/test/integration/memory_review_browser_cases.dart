part of 'htmx4_browser_test.dart';

const _reviewDetail = 'document.querySelector(".memory-review-detail")';

void _testMemoryReviewBrowser(String Function() staticDir) {
  for (final lost in ['request', 'response']) {
    test('Memory Reviews checks the same approval after a lost $lost', () async {
      final fixture = await ReviewFixture.open();
      final pending = await fixture.prepare();
      final base = await _serveMemoryReviews(fixture, staticDir());
      final chrome = await _Chrome.launch();
      addTearDown(chrome.close);
      final page = chrome.page;
      await page.setViewport(1280, 800);
      final path = '/memory?view=reviews&source=${fixture.sessionId}&review=${pending['id']}';
      await page.navigate('$base$path&token=${ReviewFixture.token}');
      final approve = _reviewButton('Approve entire set');
      final check = _reviewButton('Check approval outcome');
      await page.waitFor('$approve != null');
      await page.evaluate('''
        (() => {
          const send = window.fetch;
          window.decisions = [];
          window.fetch = async (input, options) => {
            if (options?.method === 'POST' && String(input).startsWith('/memory/reviews/decision?')) {
              window.decisions.push(JSON.parse(options.body));
              if (window.decisions.length === 1) {
                if ('$lost' === 'response') await send(input, options);
                throw new TypeError('Test lost approval $lost');
              }
              if (window.decisions.length === 2) return Response.json({status: 'error'}, {status: 502});
            }
            if (window.decisions.length === 3 && String(input).includes('/private-reviews/')) {
              throw new TypeError('Test lost review refresh');
            }
            return send(input, options);
          };
        })()
      ''');
      for (final action in [approve, check, check]) {
        await _activateMemoryReview(page, action);
        await page.waitFor(
          '!["Checking the review…", "Opening private change set…"].includes(document.activeElement?.textContent)',
        );
        expect(await page.evaluate('document.activeElement?.textContent'), 'The approval outcome is unresolved.');
        expect(
          await page.evaluate('$check != null && $approve == null && ${_reviewButton('Reject set')} == null'),
          isTrue,
        );
      }
      await _captureMemoryReview(page, 'approval-lost-$lost');
      await _activateMemoryReview(page, check);
      final saved = lost == 'response';
      await page.waitFor(saved ? '$_reviewDetail.innerText.includes("Memory saved at revision")' : '$approve != null');
      expect(await page.evaluate('window.decisions'), [
        for (final action in ['approve', 'check', 'check', 'check'])
          {'action': action, 'decision': pending['decision']},
      ]);
      expect((await fixture.corpus.manifest()).collectionRevision, fixture.base + (saved ? 1 : 0));
      expect(await fixture.values, saved ? ['Book the room', 'Thursday'] : ['Monday']);
      expect(page.exceptions, isEmpty);
      expect(page.takeConsoleErrors(), isEmpty);
    });
  }

  test('Memory Reviews marks unknown gaps on both sides of a bounded review', () async {
    final fixture = await ReviewFixture.open();
    for (var position = 2; position <= 26; position++) {
      await fixture.exchange('Exchange $position');
    }
    final base = await _serveMemoryReviews(fixture, staticDir());
    final chrome = await _Chrome.launch();
    addTearDown(chrome.close);
    final page = chrome.page;
    await page.setViewport(1280, 800);
    for (final first in [1, 13]) {
      final range = await fixture.service.prepare(fixture.sessionId, scheduled: true);
      final path = '/memory?view=reviews&source=${fixture.sessionId}&review=${range.summary!.reviewId}';
      await page.navigate('$base$path&token=${ReviewFixture.token}');
      await page.waitFor('$_reviewDetail?.innerText.includes("Completed exchanges $first–${first + 11}")');
      final text = await page.evaluate('$_reviewDetail.innerText') as String;
      expect(text, contains('Later exchanges outside the review · Unknown'));
      if (first == 13) {
        expect(text, contains('Earlier exchanges outside the review · Unknown'));
        expect(text, contains('Earlier context · 9, 10, 11, 12'));
      }
      await _captureMemoryReview(page, 'review-coverage-$first');
    }
    expect(page.exceptions, isEmpty);
    expect(page.takeConsoleErrors(), isEmpty);
  });

  test('Memory Reviews keeps the explicit decision and the citation in focus', () async {
    final fixture = await ReviewFixture.open();
    final pending = await fixture.prepare();
    final base = await _serveMemoryReviews(fixture, staticDir());
    final chrome = await _Chrome.launch();
    addTearDown(chrome.close);
    final page = chrome.page;
    await page.setViewport(1280, 800);
    final path = '/memory?view=reviews&source=${fixture.sessionId}&review=${pending['id']}';
    await page.navigate('$base$path&token=${ReviewFixture.token}');
    try {
      await page.waitFor('$_reviewDetail?.innerText.includes("Which venue?")');
    } on TestFailure {
      fail(
        await page
            .evaluate(
              'JSON.stringify({url:location.href, title:document.title, text:document.querySelector("main")?.innerText, state: $_reviewDetail?.outerHTML})',
            )
            .then((value) => '$value ${page.exceptions}'),
      );
    }
    expect(
      await page.evaluate(
        '$_reviewDetail.innerText.includes("Monday") && $_reviewDetail.innerText.includes("Thursday")',
      ),
      isTrue,
    );
    expect(
      await page.evaluate(
        'document.querySelector(".memory-reviews-tabs [aria-current=page]").classList.contains("btn-primary")',
      ),
      isTrue,
    );
    final attention = await page.evaluate(r"""
      Promise.all(['/api/inbox', '/api/attention'].map(path => fetch(path).then(response => response.json())))
        .then(([inbox, attention]) => [inbox.waiting_total, attention.total])
    """);
    expect(attention, [0, 0]);
    await _captureMemoryReview(page, 'memory-review-desktop');
    final citation = """$_reviewDetail.querySelector('[data-citation-key="0-0"]')""";
    await _activateMemoryReview(page, citation);
    await page.waitFor('$_reviewDetail.querySelector("[data-original-message-id]") != null');
    expect(await page.evaluate('$_reviewDetail.innerText.includes("dependency arrives Wednesday")'), isTrue);
    await _captureMemoryReview(page, 'memory-review-original');
    await _activateMemoryReview(page, _reviewButton('Back to change set'));
    await page.waitFor('document.activeElement === $citation');
    await _activateMemoryReview(page, _reviewButton('Reject set'));
    await page.waitFor('$_reviewDetail.innerText.includes("Reject all proposed changes?")');
    expect(
      await page.evaluate(
        'parseFloat(getComputedStyle(${_reviewButton('Confirm rejection')}.parentElement).columnGap) > 0',
      ),
      isTrue,
    );
    await _captureMemoryReview(page, 'memory-review-reject');
    await _activateMemoryReview(page, _reviewButton('Keep review'));
    await page.waitFor('document.activeElement === ${_reviewButton('Reject set')}');
    expect(await fixture.values, ['Monday']);

    await page.setViewport(375, 812);
    await page.evaluate('document.documentElement.dataset.theme = "light"');
    expect(await page.evaluate('document.documentElement.scrollWidth <= innerWidth'), isTrue);
    expect(
      await page.evaluate(
        '[...$_reviewDetail.querySelectorAll("button")].every(b => b.getBoundingClientRect().height >= 44)',
      ),
      isTrue,
    );
    await _captureMemoryReview(page, 'memory-review-mobile');
    await fixture.exchange('An eligible new completion changes the preview.');
    await page.navigate('$base$path');
    await page.waitFor('document.activeElement?.textContent.includes("Prepare a fresh review")');
    expect(await page.evaluate('${_reviewButton('Approve entire set')} == null'), isTrue);
    await _captureMemoryReview(page, 'memory-review-stale-mobile');
    await _activateMemoryReview(page, _reviewButton('Prepare fresh review'));
    await page.waitFor('$_reviewDetail?.innerText.includes("Handoff notes")');
    await _activateMemoryReview(page, _reviewButton('Review memory change set'));
    await page.waitFor('${_reviewButton('Approve entire set')} != null');
    await _activateMemoryReview(page, _reviewButton('Approve entire set'));
    await page.waitFor(
      '$_reviewDetail.innerText.includes("Memory saved at revision") && $_reviewDetail.innerText.includes("Search is catching up")',
    );
    expect(await fixture.values, ['Book the room', 'Thursday']);
    await _captureMemoryReview(page, 'memory-review-saved-mobile');
    await _activateMemoryReview(page, _reviewButton('Check search status'));
    await page.waitFor('$_reviewDetail.innerText.includes("Search is catching up")');
    expect(page.exceptions, isEmpty);
  });

  test('Memory Reviews reverses the complete set through a focused confirmation', () async {
    final fixture = await ReviewFixture.open();
    final pending = await fixture.prepare();
    expect((await fixture.decide(pending)).json['status'], 'saved');
    final base = await _serveMemoryReviews(fixture, staticDir());
    final chrome = await _Chrome.launch();
    addTearDown(chrome.close);
    final page = chrome.page;
    await page.setViewport(1280, 800);
    await page.navigate('$base/memory?view=reviews&token=${ReviewFixture.token}');
    await page.waitFor('document.querySelector(".memory-review-rows a") != null');
    expect(await page.evaluate('document.querySelector("main").innerText.includes("Applied")'), isTrue);
    await _captureMemoryReview(page, 'reversal-applied-desktop');
    await _activateMemoryReview(page, 'document.querySelector(".memory-review-rows a")');
    await page.waitFor('${_reviewButton('Review reversal')} != null');
    await _activateMemoryReview(page, _reviewButton('Review reversal'));
    await page.waitFor('document.activeElement?.textContent === "Reversal preview"');
    expect(await page.evaluate('$_reviewDetail.innerText.includes("Owner only")'), isTrue);
    expect(
      await page.evaluate(
        '$_reviewDetail.innerText.includes("Thursday") && $_reviewDetail.innerText.includes("Monday")',
      ),
      isTrue,
    );
    expect(
      await page.evaluate(
        '$_reviewDetail.innerText.includes("Book the room") && $_reviewDetail.innerText.includes("No entry")',
      ),
      isTrue,
    );
    await _captureMemoryReview(page, 'reversal-preview-desktop');
    await _activateMemoryReview(page, _reviewButton('Cancel'));
    await page.waitFor('document.activeElement === ${_reviewButton('Review reversal')}');
    expect((await fixture.corpus.manifest()).collectionRevision, fixture.base + 1);
    expect(await fixture.values, ['Book the room', 'Thursday']);

    await page.setViewport(375, 812);
    await page.evaluate('document.documentElement.dataset.theme = "light"');
    await _activateMemoryReview(page, _reviewButton('Review reversal'));
    await page.waitFor('${_reviewButton('Confirm reversal')} != null');
    expect(await page.evaluate('document.documentElement.scrollWidth <= innerWidth'), isTrue);
    expect(
      await page.evaluate(
        '[...$_reviewDetail.querySelectorAll("button")].every(b => b.getBoundingClientRect().height >= 44)',
      ),
      isTrue,
    );
    await _captureMemoryReview(page, 'reversal-preview-mobile');
    await fixture.otherEdit();
    await _activateMemoryReview(page, _reviewButton('Confirm reversal'));
    await page.waitFor('document.activeElement?.textContent === "Reversal blocked"');
    expect(await page.evaluate('${_reviewButton('Confirm reversal')} == null'), isTrue);
    expect(await fixture.values, ['Book the room', 'Thursday', 'Unrelated edit']);
    await _captureMemoryReview(page, 'reversal-blocked-mobile');
    await _activateMemoryReview(page, _reviewButton('Inspect current entries'));
    await page.waitFor('document.activeElement?.textContent === "Current entries"');
    expect(
      await page.evaluate(
        '$_reviewDetail.innerText.includes("Thursday") && $_reviewDetail.innerText.includes("Book the room")',
      ),
      isTrue,
    );
    await _captureMemoryReview(page, 'reversal-current-mobile');

    await _activateMemoryReview(page, _reviewButton('Back to applied review'));
    await page.waitFor('document.activeElement === ${_reviewButton('Review reversal')}');
    await _activateMemoryReview(page, _reviewButton('Review reversal'));
    await page.waitFor('document.activeElement?.textContent === "Reversal preview"');
    await page.evaluate(r'''
      (() => {
        const send = window.fetch;
        window.fetch = async (input, options) => {
          if (options?.method === 'POST' && String(input).startsWith('/memory/reviews/reversal?')) {
            if (window.loseReversalResponse) {
              window.loseReversalResponse = false;
              await send(input, options);
              throw new TypeError('Test lost confirmation response');
            }
            if (window.loseReversalRequest) {
              window.loseReversalRequest = false;
              throw new TypeError('Test lost confirmation request');
            }
          }
          return send(input, options);
        };
        window.loseReversalRequest = true;
      })()
    ''');
    await _activateMemoryReview(page, _reviewButton('Confirm reversal'));
    await page.waitFor('document.activeElement?.textContent === "Reversal outcome unresolved"');
    await _activateMemoryReview(page, _reviewButton('Check reversal outcome'));
    await page.waitFor('document.activeElement?.textContent === "Reversal preview"');
    expect((await fixture.corpus.manifest()).collectionRevision, fixture.base + 2);
    expect(await fixture.values, ['Book the room', 'Thursday', 'Unrelated edit']);

    await page.evaluate('window.loseReversalResponse = true');
    await _activateMemoryReview(page, _reviewButton('Confirm reversal'));
    await page.waitFor('document.activeElement?.textContent === "Reversal outcome unresolved"');
    await _activateMemoryReview(page, _reviewButton('Check reversal outcome'));
    await page.waitFor('document.activeElement?.textContent === "Memory changes reversed"');
    expect(await fixture.values, ['Monday', 'Unrelated edit']);
    expect((await fixture.corpus.manifest()).collectionRevision, fixture.base + 3);
    await _captureMemoryReview(page, 'reversal-reversed-mobile');
    expect(page.exceptions, isEmpty);
  });
}

Future<String> _serveMemoryReviews(ReviewFixture fixture, String staticDir) async {
  final selector = await wireReviewMemoryPage(fixture);
  final config = DartclawConfig(server: ServerConfig(dataDir: fixture.root.path));
  final worker = FakeAgentHarness();
  final turns = composeServerTurns(
    sessions: fixture.sessions,
    messages: fixture.messages,
    worker: worker,
    config: config,
    behavior: BehaviorFileService(workspaceDir: fixture.root.path, personalMemoryEnabled: false),
  );
  final projects = ProjectServiceImpl(
    dataDir: fixture.root.path,
    localDir: null,
    projectConfig: config.projects,
    credentials: config.credentials,
  );
  await projects.initialize(readOnly: true);
  final sse = SseBroadcast();
  final server = composeServer(
    core: ServerCoreDeps(
      sessions: fixture.sessions,
      messages: fixture.messages,
      worker: worker,
      staticDir: staticDir,
      gatewayToken: ReviewFixture.token,
      tokenService: TokenService(token: ReviewFixture.token),
      dataDir: fixture.root.path,
      config: config,
      configWriter: ConfigWriter(configPath: p.join(fixture.root.path, 'dartclaw.yaml')),
      runtimeConfig: RuntimeConfig(heartbeatEnabled: false, gitSyncEnabled: false),
      restartService: RestartService(turns: turns, exit: (_) {}),
    ),
    turn: ServerTurnDeps(turns: turns),
    tasks: ServerTaskDeps(projectService: projects),
    observability: ServerObservabilityDeps(
      sseBroadcast: sse,
      memoryStatusService: selector.status,
      memoryAdminService: selector.admin,
    ),
    web: ServerWebDeps(sessionFindings: fixture.service),
  );
  final listener = await shelf_io.serve(server.handler, InternetAddress.loopbackIPv4, 0);
  addTearDown(() async {
    await listener.close(force: true);
    await server.shutdown();
    await projects.dispose();
  });
  return 'http://127.0.0.1:${listener.port}';
}

String _reviewButton(String text) =>
    '[...$_reviewDetail.querySelectorAll("button")].find(b => b.textContent === "$text")';

Future<void> _captureMemoryReview(_CdpPage page, String label) async {
  final evidence = Platform.environment['DARTCLAW_UI_EVIDENCE_DIR'];
  if (evidence != null) await page.screenshot(File(p.join(evidence, '$label.png')));
}

Future<void> _activateMemoryReview(_CdpPage page, String selector) async {
  await page.evaluate('$selector.focus()');
  for (final event in ['keyDown', 'keyUp']) {
    await page.send('Input.dispatchKeyEvent', {
      'type': event,
      'key': 'Enter',
      'code': 'Enter',
      'windowsVirtualKeyCode': 13,
      if (event == 'keyDown') 'text': '\r',
    });
  }
}
