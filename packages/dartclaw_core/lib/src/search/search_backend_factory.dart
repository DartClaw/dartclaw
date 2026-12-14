import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'composed_search_backend.dart';
import 'evidence_projection.dart';
import 'lexical_search_backend.dart';
import 'wiki_search_source.dart';

/// Creates search from personal memory and any configured shared corpora.
SearchBackend createSearchBackend({
  required FullTextIndex index,
  String? workspaceDir,
  SearchIndexHealthProbe? indexHealthProbe,
  SearchBackend? personalBackend,
  EvidenceSearch? evidence,
}) {
  final wikiSearch = workspaceDir == null ? null : WikiSearchSource(workspaceDir: workspaceDir);
  final personal = personalBackend ?? LexicalSearchBackend(index: index);

  return wikiSearch == null && indexHealthProbe == null && evidence == null
      ? personal
      : ComposedSearchBackend(
          personal: personal,
          wiki: wikiSearch,
          indexHealthProbe: indexHealthProbe,
          evidence: evidence,
        );
}
