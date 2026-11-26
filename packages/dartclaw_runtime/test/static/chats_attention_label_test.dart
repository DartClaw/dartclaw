import 'package:test/test.dart';

import 'controller_test_support.dart';

void main() {
  test('the attention button names chats, singular at one, and hides at none', () async {
    final controller = await controllerAsset('dc_shell_controller.js');
    await expectNodeHarness(_chatsAttentionHarness, [controller.absolute.uri.toString()]);
  });
}

const _chatsAttentionHarness = r'''
import { readFile } from 'node:fs/promises';

function assert(condition, message) {
  if (!condition) throw new Error(message);
}

const label = { textContent: '' };
const row = { hidden: true, querySelector: (selector) => (selector === '[data-waiting-label]' ? label : null) };
globalThis.Stimulus = { Controller: class {} };
globalThis.localStorage = { getItem: () => null, setItem() {}, removeItem() {} };
globalThis.document = {
  documentElement: { style: { setProperty() {} }, dataset: {} },
  body: { addEventListener() {}, removeEventListener() {} },
  addEventListener() {},
  removeEventListener() {},
  getElementById: () => null,
  querySelector: (selector) => (selector === '[data-next-attention]' ? row : null),
  querySelectorAll: () => [],
};

let source = await readFile(new URL(process.argv[1]), 'utf8');
source = source.replace(/import \{[\s\S]*?\} from '\.\/shared\.js';/, `
const apiQs = () => '';
const applyIdenticons = () => {};
const beginSessionDraftMutation = () => {};
const closeAllCustomSelects = () => {};
const conversationDraftSessionIds = async () => [];
const confirmDialog = async () => true;
const dismissRestartBannerState = () => {};
const endSessionDraftMutation = () => {};
const getApiToken = () => null;
const initCustomSelects = () => {};
const isAtBottom = () => false;
const queueToast = () => {};
const readHtmxErrorMessage = () => '';
const reconcileRestartBanner = () => {};
const renderMarkdown = () => {};
const scrollToBottom = () => {};
const showToast = () => {};
const syncSidebarSessionTitle = () => {};
const syncRestartBannerAfterSwap = () => {};
const TOAST_QUEUE_KEY = 'toast-queue';
`);
const module = await import('data:text/javascript;base64,' + Buffer.from(source).toString('base64'));
const controller = new module.default();

for (const [total, text] of [[2, '2 chats waiting on you'], [1, '1 chat waiting on you']]) {
  controller.waitingTotal = total;
  controller.renderAttentionRow();
  assert(!row.hidden, `the button was hidden at ${total}`);
  assert(label.textContent === text, `at ${total} the button read "${label.textContent}"`);
}
controller.waitingTotal = 0;
controller.renderAttentionRow();
assert(row.hidden, 'the button was shown with nothing waiting');
''';
