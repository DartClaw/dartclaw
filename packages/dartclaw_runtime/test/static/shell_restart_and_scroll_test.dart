import 'package:test/test.dart';

import 'controller_test_support.dart';

/// Two shared seams that several surfaces depend on and that are easy to break
/// silently.
///
/// **Restart banner.** The slot holds one stable node; visibility and dismissal
/// live in `shared.js` so the shell controller and an out-of-band slot
/// replacement cannot disagree. The state machine is proven end to end —
/// dormant, pending, updated, dismissed, replaced-while-dismissed, replaced
/// while live, cleared, pending again. A settings save now delivers the banner
/// as a server-rendered `hx-swap-oob` fragment rather than a client refresh;
/// that the response carries it is proved in `web/settings_form_test.dart`, and
/// what the client does with the replacement is proved here.
///
/// **Sticky scroll.** Auto-scroll must consume an intent captured *before* the
/// mutation. Computing it afterwards is the reported runtime failure: appended
/// content has already moved the bottom, so a reader who scrolled up is yanked
/// back down on every streamed frame.
void main() {
  Future<void> runHarness(String harness, List<String> scripts) async {
    final assets = await Future.wait(scripts.map(controllerAsset));
    await expectNodeHarness(harness, assets.map((asset) => asset.absolute.uri.toString()).toList());
  }

  test('restart banner state survives dismissal, replacement and clearing', () async {
    await runHarness(_restartStateHarness, ['shared.js']);
  });

  test('auto-scroll honours pre-mutation intent at the threshold boundary', () async {
    await runHarness(_scrollIntentHarness, ['shared.js']);
  });

  test('a replacement context can warn while its predecessor banner is still mounted', () async {
    await runHarness(_contextWarningHarness, ['dc_shell_controller.js', 'dc_chat_controller.js']);
  });
}

/// Shared DOM shim: enough of an element tree for the banner seam and the
/// settings save path, with selector strings matching production exactly so a
/// change on either side fails here rather than passing vacuously.
const _domShim = r'''
function assert(condition, message) {
  if (!condition) throw new Error(message);
}

class Attrs {
  constructor() { this.map = new Map(); }
  toggleAttribute(name, force) {
    const on = force === undefined ? !this.map.has(name) : force;
    if (on) this.map.set(name, ''); else this.map.delete(name);
    return on;
  }
  hasAttribute(name) { return this.map.has(name); }
  getAttribute(name) { return this.map.has(name) ? this.map.get(name) : null; }
  setAttribute(name, value) { this.map.set(name, String(value)); }
  removeAttribute(name) { this.map.delete(name); }
}

function el(id) {
  const node = new Attrs();
  node.id = id;
  node.textContent = '';
  node.innerHTML = '';
  node.className = '';
  node.style = {};
  node.dataset = {};
  node.children = [];
  node.firstElementChild = null;
  node.classList = { add() {}, remove() {}, toggle() {}, contains: () => false };
  node.querySelector = () => null;
  node.querySelectorAll = () => [];
  node.addEventListener = () => {};
  node.appendChild = () => {};
  node.removeChild = () => {};
  node.remove = () => {};
  node.closest = () => null;
  node.focus = () => {};
  return node;
}

// The banner starts exactly as the server renders it dormant.
const banner = el('restart-banner');
banner.toggleAttribute('hidden', true);
banner.toggleAttribute('inert', true);
const fields = el('restart-banner-fields');
const byId = { 'restart-banner': banner, 'restart-banner-fields': fields };

globalThis.Stimulus = { Controller: class {} };
globalThis.document = {
  getElementById: (id) => byId[id] ?? null,
  querySelector: () => null,
  querySelectorAll: () => [],
  addEventListener() {},
  removeEventListener() {},
  createElement: () => el(''),
  body: {
    appendChild() {},
    removeChild() {},
    addEventListener() {},
    dataset: {},
    // Toasts are incidental here; they must not crash the save path.
    querySelector: () => el('toast-container'),
  },
};
globalThis.window = globalThis;
globalThis.localStorage = { getItem: () => null, setItem() {}, removeItem() {} };

const visible = () => !banner.hasAttribute('hidden') && !banner.hasAttribute('inert');
const dormant = () => banner.hasAttribute('hidden') && banner.hasAttribute('inert');
''';

const _contextWarningHarness = r'''
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';

globalThis.Stimulus = { Controller: class {} };
let mounted = null;
const chat = { prepend: (banner) => { mounted = banner; } };
globalThis.document = {
  getElementById: (id) => mounted?.id === id ? mounted : null,
  querySelector: (selector) => selector === '.chat-area' ? chat : null,
  createElement: () => ({ dataset: {}, setAttribute() {}, remove() { mounted = null; } }),
};

async function load(url) {
  const source = (await readFile(new URL(url), 'utf8'))
    .replace(/import \{[\s\S]*?\} from '\.\/shared\.js';/, '');
  return (await import('data:text/javascript;base64,' + Buffer.from(source).toString('base64'))).default;
}
const Shell = await load(process.argv[1]);
const shell = new Shell();
shell.currentSessionPathId = () => 'chat-1';

function deliver(sessionId, contextId, usagePercent, observedAt) {
  shell.showContextWarning({
    data: JSON.stringify({ sessionId, contextId, usagePercent, observedAt, message: `Context window ${usagePercent}% used` }),
  });
}

deliver('chat-2', 'sibling', 95, '2026-12-15T10:00:00.000Z');
assert.equal(mounted, null);
deliver('chat-1', 'first', 92, '2026-12-15T10:00:00.000Z');
assert.match(mounted.innerHTML, /92%/);
const original = mounted;
deliver('chat-1', 'first', 96, '2026-12-15T10:00:05.000Z');
assert.equal(mounted, original);
deliver('chat-1', 'next', 98, '2026-12-15T10:01:00.000Z');
assert.match(mounted.innerHTML, /98%/);
const replacement = mounted;
deliver('chat-1', 'first', 92, '2026-12-15T10:00:00.000Z');
assert.equal(mounted, replacement);

const Chat = await load(process.argv[2]);
const composer = new Chat();
Object.assign(composer, {
  element: { dataset: { sessionId: 'chat-1' }, querySelector: (selector) => document.getElementById(selector.slice(1)) },
  conversationRevision: 0,
  renderQueue() {}, renderRequestStrip() {}, updateSendState() {}, handleVisibleReadBoundary() {},
});
let snapshot;
globalThis.fetch = async () => ({ ok: true, json: async () => snapshot });
snapshot = { revision: 1, telemetry: { contextId: 'first', observedAt: '2026-12-15T10:00:00.000Z' } };
await composer.refreshConversationState();
assert.equal(mounted, replacement);
snapshot = {
  revision: 2,
  telemetry: { contextId: 'next', observedAt: '2026-12-15T10:01:00.000Z' },
  effective_context: { usage: '98%' },
};
await composer.refreshConversationState();
assert.equal(mounted, replacement);
snapshot = { revision: 3, telemetry: { observedAt: '2026-12-15T10:02:00.000Z' } };
await composer.refreshConversationState();
assert.equal(mounted, null);
''';

const _restartStateHarness =
    '''
$_domShim

const { reconcileRestartBanner, dismissRestartBanner, syncRestartBannerAfterSwap } =
  await import(process.argv[1]);

// Dormant: the node exists but is hidden, inert and field-empty.
assert(dormant(), 'the server-rendered dormant banner must start hidden and inert');
assert(fields.textContent === '', 'a dormant banner must carry no field text');

// Pending.
reconcileRestartBanner(['agent.model']);
assert(visible(), 'a pending restart must reveal the banner');
assert(fields.textContent === 'agent.model', 'the pending field must be named');

// Updated: a second restart-mutable field joins the same slot.
reconcileRestartBanner(['agent.model', 'port']);
assert(visible(), 'an updated pending set must stay visible');
assert(fields.textContent === 'agent.model, port', 'the revised field list must replace the old one');

// Dismissed.
dismissRestartBanner();
assert(dormant(), 'dismissal must hide and inert the node');
assert(fields.textContent === 'agent.model, port', 'dismissal must not discard the pending state');

// An OOB slot replacement is server-rendered and knows nothing about this
// session's dismissal, so the shared state has to re-assert it.
banner.removeAttribute('hidden');
banner.removeAttribute('inert');
syncRestartBannerAfterSwap();
assert(dormant(), 'navigation must not resurrect a dismissed banner');

// A pending reconcile while dismissed also stays dismissed.
reconcileRestartBanner(['agent.model', 'port']);
assert(dormant(), 'a repeated pending report must not undo dismissal');

// Cleared: the startup sentinel consumed the marker.
reconcileRestartBanner([]);
assert(dormant(), 'a cleared banner must be hidden and inert');
assert(fields.textContent === '', 'clearing must blank the field list');

// ...and clearing resets dismissal, so the next independent restart surfaces.
reconcileRestartBanner(['server.port']);
assert(visible(), 'a later independent pending set must be able to surface again');
assert(fields.textContent === 'server.port', 'the new field must be named');

// A settings save swaps this node in out of band, already carrying its fields.
// Nothing was dismissed, so the replacement must surface as the server sent it.
fields.textContent = 'agent.model';
banner.setAttribute('hidden', '');
banner.setAttribute('inert', '');
syncRestartBannerAfterSwap();
assert(visible(), 'an out-of-band replacement naming a pending field must be visible');
''';

const _scrollIntentHarness =
    '''
$_domShim

const { isAtBottom, scrollToBottom } = await import(process.argv[1]);

// Threshold boundary: 32px is still "at bottom", 33px is not.
const at = (distance) => ({ scrollHeight: 1000, clientHeight: 400, scrollTop: 600 - distance });
assert(isAtBottom(at(0)) === true, 'a container scrolled to the end is at bottom');
assert(isAtBottom(at(32)) === true, 'exactly 32px from the end is within the threshold');
assert(isAtBottom(at(33)) === false, '33px from the end is outside the threshold');

// A container that does not overflow has nothing to scroll back through.
assert(isAtBottom({ scrollHeight: 300, clientHeight: 300, scrollTop: 0 }) === true,
  'a non-overflowing container must report at-bottom so new content keeps tracking');
assert(isAtBottom(null) === false, 'a missing container must not claim to be at bottom');

// The consume contract: only force or a captured intent may move the scroller.
function root(scrollTop) {
  const messages = { scrollHeight: 1000, clientHeight: 400, scrollTop };
  return { messages, querySelector: (sel) => (sel === '.messages' ? messages : null) };
}

const readingBack = root(100);
scrollToBottom(readingBack, {});
assert(readingBack.messages.scrollTop === 100, 'a bare call must not re-anchor');
scrollToBottom(readingBack, { stickToBottom: false });
assert(readingBack.messages.scrollTop === 100, 'a reader who scrolled up must stay put');

const following = root(590);
scrollToBottom(following, { stickToBottom: isAtBottom(following.messages) });
assert(following.messages.scrollTop === 1000, 'a reader at the bottom must keep following');

// Intent captured BEFORE the mutation, consumed after. Recomputing afterwards
// is the actual bug: growth pushes the bottom away and the reader looks
// "scrolled up" even though they were following.
const streaming = root(590);
const intent = isAtBottom(streaming.messages);
streaming.messages.scrollHeight = 4000;
assert(isAtBottom(streaming.messages) === false, 'growth alone must change the post-mutation reading');
scrollToBottom(streaming, { stickToBottom: intent });
assert(streaming.messages.scrollTop === 4000, 'the pre-mutation intent must survive the content growth');

// The same growth must NOT drag a reader who had genuinely scrolled up.
const scrolledUp = root(100);
const noIntent = isAtBottom(scrolledUp.messages);
scrolledUp.messages.scrollHeight = 4000;
scrollToBottom(scrolledUp, { stickToBottom: noIntent });
assert(scrolledUp.messages.scrollTop === 100, 'a streamed frame must not interrupt reading back');

// Initial render and history restoration still anchor unconditionally.
const cold = root(0);
scrollToBottom(cold, { force: true });
assert(cold.messages.scrollTop === 1000, 'force must anchor regardless of intent');
''';
