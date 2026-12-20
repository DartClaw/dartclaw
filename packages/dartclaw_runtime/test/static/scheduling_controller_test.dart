import 'package:test/test.dart';

import 'controller_test_support.dart';

void main() {
  final controller = controllerAsset('dc_scheduling_controller.js');

  test('typing into a served cron form updates its advisory preview without a request', () async {
    await expectNodeHarness(_previewHarness, [(await controller).absolute.uri.toString()]);
  });

  test('Dreaming swaps preserve controls and announce the result without taking link focus', () async {
    await expectNodeHarness(_dreamingHarness, [(await controller).absolute.uri.toString()]);
  });
}

const _previewHarness = r'''
import { readFile } from 'node:fs/promises';

function assert(condition, message) {
  if (!condition) throw new Error(message);
}

let requests = 0;
globalThis.fetch = () => { requests += 1; throw new Error('preview made a request'); };
globalThis.Stimulus = { Controller: class {} };
globalThis.document = { getElementById: () => null };

const source = await readFile(new URL(process.argv[1]), 'utf8');
const module = await import('data:text/javascript;base64,' + Buffer.from(source).toString('base64'));
const controller = new module.default();
const output = { textContent: '' };
globalThis.document.getElementById = id => id === 'cron-preview' ? output : null;

controller.updateJobCronPreview({ currentTarget: { value: '0 7 * * *' } });
assert(output.textContent === 'Daily at 7:00 AM', 'served form preview did not update');
assert(requests === 0, 'advisory preview performed a request');
''';

const _dreamingHarness = r'''
import { readFile } from 'node:fs/promises';
const assert = (condition, message) => { if (!condition) throw new Error(message); };
const before = new Map(), after = new Map(), controls = new Map();
const doc = {
  activeElement: null,
  getElementById: (id) => controls.get(id),
  addEventListener: (name, handler) => before.set(name, handler),
  removeEventListener: (name) => before.delete(name),
};
globalThis.document = doc;
globalThis.Stimulus = { Controller: class {} };
const source = await readFile(new URL(process.argv[1]), 'utf8');
const module = await import('data:text/javascript;base64,' + Buffer.from(source).toString('base64'));
const controller = new module.default();
const announcement = { textContent: '' };
const heading = focusable('dreaming-outcome');
const status = { textContent: 'Running' };
function focusable(id, disabled = false) {
  return {
    id, disabled, closest(selector) { return selector === '#dreaming' ? true : null; },
    focus() { doc.activeElement = this; }
  };
}
controller.element = {
  addEventListener: (name, handler) => after.set(name, handler),
  removeEventListener: (name) => after.delete(name),
  querySelector: (selector) => ({
    '#dreaming-announcement': announcement,
    '#dreaming-outcome': heading,
    '#dreaming-current-outcome': status,
  })[selector],
};
controller.connect();
const event = { detail: { ctx: { target: { id: 'dreaming' } } } };
function swap(next) {
  before.get('htmx:before:swap')?.(event);
  next();
  doc.activeElement = null;
  after.get('htmx:after:swap')?.(event);
}
doc.activeElement = focusable('dreaming-run');
swap(() => controls.set('dreaming-run', focusable('dreaming-run', true)));
assert(doc.activeElement?.id === 'dreaming-outcome', 'Run now lost focus when it became unavailable');
assert(announcement.textContent === 'Running', 'Running was omitted from the persistent announcement');
swap(() => {
  controls.set('dreaming-run', focusable('dreaming-run'));
  status.textContent = 'No findings in reviewed exchanges';
});
assert(doc.activeElement?.id === 'dreaming-run', 'The completed fire did not restore Run now');
assert(announcement.textContent === status.textContent, 'The terminal result was not announced');
doc.activeElement = focusable('dreaming-run-history');
swap(() => controls.set('dreaming-run-history', focusable('dreaming-run-history')));
assert(doc.activeElement?.id === 'dreaming-run-history', 'Polling lost the focused history link');
controller.disconnect();
assert(before.size === 0 && after.size === 0, 'Disconnected cards kept their swap listeners');
''';
