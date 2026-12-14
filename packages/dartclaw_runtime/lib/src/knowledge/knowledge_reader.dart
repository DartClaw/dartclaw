import 'package:dartclaw_core/dartclaw_core.dart' show AllowlistRowRef;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import '../mcp/context_engine_profile.dart';

sealed class KnowledgeReader {
  const new();

  String get id;
  DomainLabels? get domains;

  static KnowledgeReader parse(String id) {
    if (id == const OwnerKnowledgeReader().id) return const OwnerKnowledgeReader();
    final clientPrefix = mcpClientPrincipal('');
    if (id.startsWith(clientPrefix) && id.length > clientPrefix.length) {
      return McpClientKnowledgeReader(id.substring(clientPrefix.length), null);
    }
    if (id.startsWith('channel:')) return ChannelKnowledgeReader(AllowlistRowRef.parse(id), null);
    throw FormatException('Invalid knowledge reader id', id);
  }
}

final class OwnerKnowledgeReader extends KnowledgeReader {
  const new();

  @override
  String get id => 'owner';

  @override
  DomainLabels? get domains => null;
}

final class McpClientKnowledgeReader extends KnowledgeReader {
  const new(this.name, this.domains);

  final String name;

  @override
  final DomainLabels? domains;

  @override
  String get id => mcpClientPrincipal(name);
}

final class ChannelKnowledgeReader extends KnowledgeReader {
  const new(this.row, this.domains);

  final AllowlistRowRef row;

  @override
  final DomainLabels? domains;

  @override
  String get id => row.id;
}
