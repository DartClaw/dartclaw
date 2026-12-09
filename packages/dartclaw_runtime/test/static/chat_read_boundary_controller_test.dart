import 'package:test/test.dart';

import 'controller_test_support.dart';

void main() {
  test('the chat posts one read boundary at a time and keeps the newest revision', () async {
    final controller = await controllerAsset('dc_chat_controller.js');
    await expectNodeHarness(_readBoundaryHarness, [controller.absolute.uri.toString()]);
  });
}

const _readBoundaryHarness = r'''
import { readFile } from 'node:fs/promises';

function assert(condition, message) {
  if (!condition) throw new Error(message);
}

globalThis.Stimulus = { Controller: class {} };
globalThis.document = { visibilityState: 'visible' };
globalThis.innerHeight = 600;

let source = await readFile(new URL(process.argv[1]), 'utf8');
source = source.replace(/import \{[\s\S]*?\} from '\.\/shared\.js';/, `
const conversationDraftSessionIds = async () => [];
`);
const module = await import('data:text/javascript;base64,' + Buffer.from(source).toString('base64'));

const message = (id) => ({ dataset: { messageId: id }, getBoundingClientRect: () => ({ top: 100, bottom: 200 }) });
const messages = [message('m1')];
const element = { dataset: { sessionId: 'session-1' }, querySelectorAll: () => messages };

const requests = [];
globalThis.fetch = (url, options) => new Promise((resolve) => {
  requests.push({ url, body: JSON.parse(options.body), respond: (status, body) => resolve({
    ok: status >= 200 && status < 300,
    status,
    json: async () => body,
  }) });
});
const settle = () => new Promise((resolve) => setTimeout(resolve, 0));

const controller = new module.default();
Object.assign(controller, { element, conversationReady: true, conversationRevision: 9 });

// Load fires the boundary from the snapshot and from scroll events together.
const first = controller.handleVisibleReadBoundary();
controller.handleVisibleReadBoundary();
controller.handleVisibleReadBoundary();
await settle();
assert(requests.length === 1, `concurrent triggers posted ${requests.length} read boundaries at revision 9; the second is refused as stale`);
assert(requests[0].url === '/api/inbox/session-1/read', 'the read boundary went to the wrong endpoint');
assert(requests[0].body.conversation_revision === 9 && requests[0].body.visible_message_id === 'm1', 'the boundary lost its revision or message');

// A conversation-state snapshot landed while the write was in flight.
controller.conversationRevision = 12;
requests[0].respond(200, { accepted: true, code: 'READ_ADVANCED', conversation_revision: 10 });
await first;
await settle();
assert(controller.conversationRevision === 12, `the read response moved the revision back to ${controller.conversationRevision}`);
assert(requests.length === 1, 'a trigger queued behind the write re-posted a boundary that was just recorded');

controller.handleVisibleReadBoundary();
await settle();
assert(requests.length === 1, 'a recorded boundary was posted again');

// A later message is a new boundary, written at the newest revision.
messages.push(message('m2'));
const second = controller.handleVisibleReadBoundary();
await settle();
assert(requests.length === 2, 'a newly visible message was not posted');
assert(requests[1].body.conversation_revision === 12 && requests[1].body.visible_message_id === 'm2', 'the second boundary did not carry the newest revision');
requests[1].respond(409, { accepted: false, code: 'STALE_CONVERSATION_REVISION', conversation_revision: 13 });
await second;
assert(controller.conversationRevision === 12, 'a refused write adopted the server revision without a fresh snapshot');

// A refusal stands until the conversation moves on: scrolling does not resend
// it, and the refreshed revision does.
controller.handleVisibleReadBoundary();
await settle();
assert(requests.length === 2, 'a refused boundary was resent at the revision it was refused at');
controller.conversationRevision = 13;
controller.handleVisibleReadBoundary();
await settle();
assert(requests.length === 3 && requests[2].body.visible_message_id === 'm2', 'a refused boundary was treated as read');
assert(requests[2].body.conversation_revision === 13, 'the retried boundary did not carry the refreshed revision');
''';
