import 'package:test/test.dart';

import 'controller_test_support.dart';

void main() {
  final controller = controllerAsset('dc_tasks_controller.js');

  test('every task-stream frame carrying waitingCount sets the Work count; a frame without it leaves it', () async {
    await expectNodeHarness(_workNavCountHarness, [(await controller).absolute.uri.toString()]);
  });

  test('the Work group hosts the task stream on a page with no page content controller', () async {
    await expectNodeHarness(_workNavHostHarness, [(await controller).absolute.uri.toString()]);
  });
}

const _workNavCountHarness = r'''
import { readFile } from 'node:fs/promises';

function assert(condition, message) {
  if (!condition) throw new Error(message);
}

const badge = { textContent: '1', hidden: false };
globalThis.window = {
  location: { pathname: '/health-dashboard', search: '' },
  dartclaw: { ui: { initCustomSelects() {} }, shell: {} },
};
globalThis.Stimulus = { Controller: class {} };
globalThis.document = {
  querySelector(selector) {
    if (selector === '[data-tasks-enabled]') return {};
    if (selector === '[data-waiting-count]') return badge;
    return null;
  },
  querySelectorAll() { return []; },
  getElementById() { return null; },
};
globalThis.setInterval = () => 1;
globalThis.clearInterval = () => {};
let stream;
globalThis.EventSource = class {
  constructor(url) { this.url = url; stream = this; }
  close() {}
};

const source = await readFile(new URL(process.argv[1]), 'utf8');
await import('data:text/javascript;base64,' + Buffer.from(source).toString('base64'));
window.dartclaw.tasksControllerApi.onLoad();
assert(stream && stream.url === '/api/tasks/events', 'the task stream did not connect');

const steps = [
  [{ type: 'connected', waitingCount: 2 }, '2', false],
  [{ type: 'task_status_changed', taskId: 'task-1', waitingCount: 3 }, '3', false],
  [{ type: 'task_progress', taskId: 'task-1' }, '3', false],
  [{ type: 'workflow_sidebar_update', runId: 'run-1', newStatus: 'running', waitingCount: 0 }, '0', true],
];
for (const [frame, text, hidden] of steps) {
  stream.onmessage({ data: JSON.stringify(frame) });
  assert(badge.textContent === text, `after ${frame.type} the count read ${badge.textContent}, not ${text}`);
  assert(badge.hidden === hidden, `after ${frame.type} the count was ${badge.hidden ? 'hidden' : 'shown'}`);
}
''';

const _workNavHostHarness = r'''
import { readFile } from 'node:fs/promises';

function assert(condition, message) {
  if (!condition) throw new Error(message);
}

globalThis.window = { location: { pathname: '/health-dashboard', search: '' }, dartclaw: { ui: {}, shell: {} } };
globalThis.Stimulus = { Controller: class {} };
const pageQueries = [];
globalThis.document = {
  querySelector(selector) {
    if (selector === '[data-tasks-enabled]') return {};
    pageQueries.push(selector);
    return null;
  },
  querySelectorAll(selector) { pageQueries.push(selector); return []; },
  getElementById() { return null; },
};
let streams = 0;
let closed = 0;
globalThis.EventSource = class {
  constructor() { streams++; }
  close() { closed++; }
};

const source = await readFile(new URL(process.argv[1]), 'utf8');
const module = await import('data:text/javascript;base64,' + Buffer.from(source).toString('base64'));
const host = new module.default();
host.element = { matches: (selector) => selector === '[data-work-nav]' };
host.connect();
assert(streams === 1, 'the Work group did not open the task stream');
assert(pageQueries.length === 0, `the Work group initialised page content: ${pageQueries.join(', ')}`);

// Swapped out by a navigation and back in: the stream follows the newest host.
host.disconnect();
assert(closed === 1, 'the latest host left the stream open on disconnect');
const next = new module.default();
next.element = host.element;
next.connect();
assert(streams === 2, 'the next Work group did not reopen the stream');
''';
