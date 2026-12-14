import 'package:dartclaw_runtime/src/knowledge/knowledge_reader.dart';
import 'package:test/test.dart';

void main() {
  test('knowledge reader ids round-trip without interpreting delimiters in names', () {
    for (final id in [
      'owner',
      'mcp-client:ci:nightly',
      'channel:googlechat:group:spaces/AAA',
      'channel:whatsapp:group:120363000000000000@g.us',
      'channel:signal:dm:+46700000001',
      'channel:whatsapp:group:a"b,c:d',
    ]) {
      expect(KnowledgeReader.parse(id).id, id);
    }
    expect((KnowledgeReader.parse('mcp-client:ci:nightly') as McpClientKnowledgeReader).name, 'ci:nightly');
  });

  test('malformed reader ids fail parsing', () {
    for (final id in ['mcp-client:', 'channel:slack:group', 'Owner', 'admin']) {
      expect(() => KnowledgeReader.parse(id), throwsFormatException, reason: id);
    }
  });
}
