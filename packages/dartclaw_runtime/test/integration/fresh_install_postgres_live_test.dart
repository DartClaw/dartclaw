@Tags(['integration'])
library;

import 'package:dartclaw_runtime/dartclaw_runtime.dart' show initEmbeddedTemplates, resetTemplates;
import 'package:test/test.dart';

import 'team_conversations_fixture.dart';

void main() {
  setUpAll(initEmbeddedTemplates);
  tearDownAll(resetTemplates);

  test('starts and reopens a fresh PostgreSQL installation with Dreaming off', () async {
    final app = await TeamServe.start(dreaming: null);
    expect((await app.call('POST', '/api/scheduling/jobs/dreaming/run')).statusCode, 404);
    expect(await app.runs.list(), isEmpty);
    final id = await app.newSoloSession();
    await app.webExchange(id, 'Fresh PostgreSQL question.', 'Fresh PostgreSQL answer.');
    await app.restart(dreaming: null);
    expect((await app.call('POST', '/api/scheduling/jobs/dreaming/run')).statusCode, 404);
    await app.webExchange(id, 'Reopened PostgreSQL question.', 'Reopened PostgreSQL answer.');
    final messages = await app.runtime.messageService.getMessages(id);
    expect(messages.map((message) => message.content), [
      'Fresh PostgreSQL question.',
      'Fresh PostgreSQL answer.',
      'Reopened PostgreSQL question.',
      'Reopened PostgreSQL answer.',
    ]);
  });
}
