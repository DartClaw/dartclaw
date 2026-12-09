import 'package:test/test.dart';

import 'controller_test_support.dart';

/// Copy hands the issue draft's body to the clipboard exactly as the page rendered it, title line included, and a
/// browser without the async clipboard API makes it a no-op rather than an error.
void main() {
  final controller = controllerAsset('dc_improvements_controller.js');

  test('Copy writes the stored draft body, and a missing clipboard API throws nothing', () async {
    await expectNodeHarness(_copyHarness, [(await controller).absolute.uri.toString()]);
  });
}

const _copyHarness = r'''
function assert(condition, message) {
  if (!condition) throw new Error(message);
}

globalThis.Stimulus = { Controller: class {} };
const module = await import(process.argv[2] ?? process.argv[1]);
const DcImprovementsController = module.default;

const stored = 'Review skill reports style nits as gating findings\n\n  The review step <gates> on "nits" & more.\n';
const body = { textContent: stored };
const draft = { querySelector: (selector) => (selector === '[data-dc-improvements-target="body"]' ? body : null) };
const button = { closest: (selector) => (selector === '.improvements-draft' ? draft : null) };

const written = [];
Object.defineProperty(globalThis, 'navigator', {
  configurable: true,
  value: { clipboard: { writeText: async (text) => { written.push(text); } } },
});
new DcImprovementsController().copy({ currentTarget: button });
assert(written.length === 1, `expected one clipboard write, got ${written.length}`);
assert(written[0] === stored, `clipboard got ${JSON.stringify(written[0])}`);

Object.defineProperty(globalThis, 'navigator', { configurable: true, value: {} });
new DcImprovementsController().copy({ currentTarget: button });

Object.defineProperty(globalThis, 'navigator', {
  configurable: true,
  value: { clipboard: { writeText: () => Promise.reject(new Error('denied')) } },
});
new DcImprovementsController().copy({ currentTarget: button });
await new Promise((resolve) => setTimeout(resolve, 0));
''';
