import 'package:test/test.dart';

import 'controller_test_support.dart';

void main() {
  test('the client never re-marks the rail over an entry the server marked current', () async {
    final controller = await controllerAsset('dc_shell_controller.js');
    await expectNodeHarness(_navMarkingHarness, [controller.absolute.uri.toString()]);
  });
}

/// Waiting on you links to `/runs?status=waiting`, and run detail sits under Runs at `/workflows/<id>`, so a
/// path-only match would mark Runs beside Waiting on you, or Workflows instead of Runs.
const _navMarkingHarness = r'''
import { readFile } from 'node:fs/promises';

function assert(condition, message) {
  if (!condition) throw new Error(message);
}

function link(href, current) {
  const classes = new Set(current ? ['active'] : []);
  return {
    href,
    current,
    getAttribute: (name) => (name === 'aria-current' && current ? 'page' : null),
    classList: { toggle: (name, on) => (on ? classes.add(name) : classes.delete(name)), contains: (n) => classes.has(n) },
  };
}

let links = [];
globalThis.window = { location: { pathname: '/runs', search: '?status=waiting', origin: 'http://localhost' } };
globalThis.Stimulus = { Controller: class {} };
globalThis.localStorage = { getItem: () => null, setItem() {}, removeItem() {} };
globalThis.document = {
  documentElement: { style: { setProperty() {} }, dataset: {} },
  body: { addEventListener() {}, removeEventListener() {} },
  addEventListener() {},
  removeEventListener() {},
  getElementById: () => null,
  querySelector: (selector) => (selector === '.sidebar-nav-item[aria-current]' ? links.find((l) => l.current) ?? null : null),
  querySelectorAll: (selector) => (selector === '.sidebar-nav-item' ? links : []),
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

const runs = link('http://localhost/runs', false);
const waiting = link('http://localhost/runs?status=waiting', true);
links = [runs, link('http://localhost/workflows', false), waiting];
controller.syncSidebarNavActiveState();
assert(!runs.classList.contains('active'), 'Runs was marked beside the waiting entry the server marked');
assert(waiting.classList.contains('active'), 'the server-marked waiting entry lost its marking');

window.location.pathname = '/workflows/run-1';
window.location.search = '';
const runsForDetail = link('http://localhost/runs', true);
const workflows = link('http://localhost/workflows', false);
links = [runsForDetail, workflows, link('http://localhost/runs?status=waiting', false)];
controller.syncSidebarNavActiveState();
assert(runsForDetail.classList.contains('active'), 'run detail lost the Runs marking');
assert(!workflows.classList.contains('active'), 'run detail marked Workflows by its path');

// With nothing marked by the server, the path still decides, as before.
window.location.pathname = '/health-dashboard/audit';
const health = link('http://localhost/health-dashboard', false);
links = [health, link('http://localhost/settings', false)];
controller.syncSidebarNavActiveState();
assert(health.classList.contains('active'), 'an unmarked rail no longer falls back to the path');
''';
