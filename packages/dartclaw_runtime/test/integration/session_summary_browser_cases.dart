part of 'htmx4_browser_test.dart';

void _testSessionSummaryBrowser(String Function() staticDir) {
  test('Session summary restores focus to its original citation', () async {
    final root = await Directory.systemTemp.createTemp('browser-summary-');
    final sessions = SessionService(baseDir: '${root.path}/sessions');
    final messages = MessageService(baseDir: sessions.baseDir);
    final corpus = MemoryCorpusService(workspaceDir: '${root.path}/workspace');
    addTearDown(() async {
      await corpus.close();
      await messages.dispose();
      await root.delete(recursive: true);
    });
    final session = await sessions.createSession();
    await sessions.updateTitle(session.id, 'Launch planning');
    final thursday = await messages.insertMessage(
      sessionId: session.id,
      role: 'user',
      content: '${'Earlier background. ' * 240}Thursday because the dependency arrives Wednesday.',
      metadata: '{"senderId":"actor-blair","senderDisplayName":"Blair"}',
    );
    await TurnCompletion.persistSuccess(
      messages,
      sessionId: session.id,
      requestId: thursday.id,
      turnId: 'thursday-1',
      answer: 'I’ll book the room. The venue is open.',
    );
    var mode = 'ready';
    final summary = SessionFindings(
      sessions: sessions,
      messages: messages,
      corpusFor: (_) => corpus,
      extract: (_, _, _, _, _) async => switch (mode) {
        'empty' => const FindingsExtraction(payload: {'findings': [], 'changes': []}),
        'failed' => const FindingsExtraction(),
        _ => FindingsExtraction(
          payload: {
            'findings': [
              {
                'kind': 'correction',
                'text': 'Thursday because the dependency arrives Wednesday.',
                'sources': [thursday.id],
              },
              {
                'kind': 'commitment',
                'text': 'Blair will book the room. The venue is open.',
                'sources': [thursday.id],
              },
            ],
            'changes': [
              {
                'entry_id': null,
                'topic': 'launch',
                'summary': 'Confirmed launch day',
                'after': 'Thursday',
                'reason': 'The dependency arrives Wednesday.',
                'sources': [thursday.id],
              },
            ],
          },
        ),
      },
    );
    final worker = FakeAgentHarness();
    final config = DartclawConfig(server: ServerConfig(dataDir: root.path));
    await Directory(config.workspaceDir).create(recursive: true);
    final turns = composeServerTurns(
      sessions: sessions,
      messages: messages,
      worker: worker,
      config: config,
      behavior: BehaviorFileService(workspaceDir: root.path, personalMemoryEnabled: false),
    );
    final server = composeServer(
      core: ServerCoreDeps(
        sessions: sessions,
        messages: messages,
        worker: worker,
        staticDir: staticDir(),
        gatewayToken: 'browser-summary-token',
        tokenService: TokenService(token: 'browser-summary-token'),
        dataDir: root.path,
        config: config,
      ),
      turn: ServerTurnDeps(turns: turns),
      web: ServerWebDeps(sessionFindings: summary),
    );
    final listener = await shelf_io.serve(server.handler, InternetAddress.loopbackIPv4, 0);
    addTearDown(() => listener.close(force: true));
    final base = 'http://127.0.0.1:${listener.port}';
    final chrome = await _Chrome.launch();
    addTearDown(chrome.close);
    final page = chrome.page;
    await page.setViewport(1280, 800);
    await page.navigate('$base/sessions/${session.id}?token=browser-summary-token');
    final dialog = 'document.querySelector(".session-summary-dialog")';
    final trigger = 'document.querySelector(".session-summary-tools > button")';
    final title = 'document.querySelector("#session-summary-title")';
    final evidence = Platform.environment['DARTCLAW_UI_EVIDENCE_DIR'];
    Future<void> capture(String label) async {
      if (evidence != null) await page.screenshot(File(p.join(evidence, '$label.png')));
    }

    Future<void> activate(String selector) async {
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

    await page.waitFor(
      "window.dartclaw?.stimulus?.controllers.some(controller => controller.identifier === 'dc-session-summary')",
    );
    // The first chat snapshot initializes the context. A change during extraction invalidates the summary.
    await _eventually(
      () async => (await sessions.getConversationState(session.id)).nextContext != null,
      reason: 'Chat did not initialize the conversation context',
    );
    await activate(trigger);
    await page.waitFor('$dialog.open && $dialog.textContent.includes("Handoff notes")');
    expect(await page.evaluate('$dialog.textContent.includes("Owner only")'), isTrue);
    expect(await page.evaluate('document.activeElement === $title'), isTrue);
    final citation = """$dialog.querySelector('[data-citation-key="0-0"]')""";
    final reviewButton = '$dialog.querySelector("button[data-review-id]")';
    final reviewId = await page.evaluate('$reviewButton.dataset.reviewId');
    expect(reviewId, isA<String>());
    await capture('summary-desktop-dark');
    await activate(citation);
    await page.waitFor('$title.textContent === "Original message"');
    expect(
      await page.evaluate('$dialog.querySelector("[data-original-message-id]").dataset.originalMessageId'),
      thursday.id,
    );
    expect(
      await page.evaluate(
        '$dialog.innerText.includes("Blair") && $dialog.innerText.includes("dependency arrives Wednesday")',
      ),
      isTrue,
    );
    await capture('summary-original-desktop');
    await activate('$dialog.querySelector(".dialog-footer button")');
    await page.waitFor('document.activeElement === $citation');
    await activate(reviewButton);
    await page.waitFor('$title.textContent === "Private memory change set"');
    expect(await page.evaluate('$dialog.querySelector(".dialog-body [data-review-id]").dataset.reviewId'), reviewId);
    expect(
      await page.evaluate('$dialog.innerText.includes("No current entry") && $dialog.innerText.includes("Thursday")'),
      isTrue,
    );
    await capture('private-change-set-desktop');
    final reviewCitation = '$dialog.querySelector(".dialog-body [data-citation-key]")';
    await activate(reviewCitation);
    await page.waitFor('$title.textContent === "Original message"');
    await activate('$dialog.querySelector(".dialog-footer button")');
    await page.waitFor('document.activeElement === $reviewCitation');
    await activate('$dialog.querySelector(".dialog-footer button")');
    await page.waitFor('document.activeElement === $reviewButton');

    await page.setViewport(375, 667);
    await page.evaluate('document.documentElement.dataset.theme = "light"');
    expect(await page.evaluate('document.documentElement.scrollWidth <= innerWidth'), isTrue);
    expect(
      await page.evaluate('[...$dialog.querySelectorAll("button")].every(b => b.getBoundingClientRect().height >= 44)'),
      isTrue,
    );
    await capture('summary-mobile-light');
    await messages.replaceMessageWithIdentity(sessionId: session.id, messageId: thursday.id, content: 'Revoked text');
    await activate(citation);
    await page.waitFor('document.activeElement.textContent.includes("no longer available")');
    expect(
      await page.evaluate(
        '$dialog.querySelector("[data-review-id]") == null && !$dialog.textContent.includes("Thursday")',
      ),
      isTrue,
    );
    await capture('summary-unavailable-mobile');

    await activate('$dialog.querySelector("form button")');
    await page.waitFor('document.activeElement === $trigger');
    mode = 'empty';
    await activate(trigger);
    await page.waitFor('$dialog.textContent.includes("No findings in the reviewed material.")');
    await capture('summary-empty-mobile');
    await activate('$dialog.querySelector("form button")');
    await page.waitFor('document.activeElement === $trigger');
    mode = 'failed';
    await activate(trigger);
    await page.waitFor('$dialog.textContent.includes("Session summary failed.")');
    expect(await page.evaluate('$dialog.textContent.includes("Retry session summary")'), isTrue);
    await capture('summary-failed-mobile');
    mode = 'ready';
    await activate('$dialog.querySelector(".dialog-body button")');
    await page.waitFor('$dialog.textContent.includes("Handoff notes")');
    expect(page.exceptions, isEmpty);
  });
}
