import 'package:test/test.dart';

import 'controller_test_support.dart';

void main() {
  final controller = controllerAsset('dc_tasks_controller.js');

  test('task and run status frames refresh the open runs page in place; a step frame does not', () async {
    await expectNodeHarness(_runsRefreshHarness, [(await controller).absolute.uri.toString()]);
  });
}

const _runsRefreshHarness = r'''
import { readFile } from 'node:fs/promises';

function assert(condition, message) {
  if (!condition) throw new Error(message);
}

const replacements = [];
const processed = [];
const fetches = [];
const currentContent = {
  replaceWith(content) { replacements.push(content); },
};

globalThis.window = {
  location: { pathname: '/runs', search: '?status=waiting&page=2' },
  dartclaw: { ui: { initCustomSelects() {} }, shell: {} },
};
globalThis.Stimulus = { Controller: class {} };
globalThis.document = {
  querySelector(selector) {
    if (selector === '[data-tasks-enabled]') return {};
    return null;
  },
  querySelectorAll() { return []; },
  getElementById(id) { return id === 'runs-content' ? currentContent : null; },
};
globalThis.DOMParser = class {
  parseFromString() {
    return { getElementById(id) { return id === 'runs-content' ? { id: 'runs-content', fetch: fetches.length } : null; } };
  }
};
globalThis.fetch = async (url, options) => {
  fetches.push({ url, headers: options.headers });
  return { ok: true, text: async () => '<div id="runs-content"></div>' };
};
globalThis.setInterval = () => 1;
globalThis.clearInterval = () => {};
globalThis.htmx = { process(content) { processed.push(content); } };
let stream;
globalThis.EventSource = class {
  constructor(url) { this.url = url; stream = this; }
  close() {}
};

let source = await readFile(new URL(process.argv[1]), 'utf8');
source = source.replace(
  "import { updateRunningTasksSection, updateRunningWorkflowsSection } from './sidebar_sections.js';",
  'const updateRunningTasksSection = (items) => items; const updateRunningWorkflowsSection = () => {};',
);
await import('data:text/javascript;base64,' + Buffer.from(source).toString('base64'));
window.dartclaw.tasksControllerApi.onLoad();
assert(stream && stream.url === '/api/tasks/events', 'the task stream did not connect');

const settle = () => new Promise((resolve) => setTimeout(resolve, 0));
const frames = [
  { type: 'task_status_changed', taskId: 'task-1', reviewCount: 3, activeTasks: [] },
  { type: 'workflow_sidebar_update', activeWorkflows: [], notification: false, runId: 'run-1', newStatus: 'running' },
  { type: 'workflow_sidebar_update', activeWorkflows: [], notification: false },
];
const expectedFetches = [1, 2, 2];
for (const [index, frame] of frames.entries()) {
  stream.onmessage({ data: JSON.stringify(frame) });
  await settle();
  await settle();
  assert(fetches.length === expectedFetches[index], `after frame ${index + 1}: ${fetches.length} fetches`);
  assert(replacements.length === expectedFetches[index], `after frame ${index + 1}: ${replacements.length} replacements`);
  assert(processed.length === expectedFetches[index], `after frame ${index + 1}: ${processed.length} htmx.process calls`);
}
for (const [index, call] of fetches.entries()) {
  assert(call.url === '/runs?status=waiting&page=2', `fetch ${index + 1} went to ${call.url}`);
  assert(call.headers['HX-Request'] === 'true', `fetch ${index + 1} was not an HTMX request`);
  assert(call.headers['HX-Target'] === '#runs-content', `fetch ${index + 1} named ${call.headers['HX-Target']}`);
  assert(replacements[index] === processed[index], `replacement ${index + 1} was not the content HTMX processed`);
}
''';
