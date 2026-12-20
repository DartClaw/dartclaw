import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'package:dartclaw_core/dartclaw_core.dart'
    show MemoryFileService, MemoryResourceLimits, MemoryRole, splitFrontmatter;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'search_file_io.dart';

/// Wiki frontmatter `provenance` values this source ranks and labels as trusted.
///
/// A writer must never move a page into this set on the strength of not
/// recognizing its stored value: that is how a page nothing can classify ends up
/// ranked above the corpus.
const trustedWikiProvenance = {'human-authored', 'hybrid'};

/// Every `provenance` value the wiki pipeline authors and this source
/// interprets. Anything else is stored data the pipeline must leave alone.
const knownWikiProvenance = {...trustedWikiProvenance, 'llm-authored'};

/// Reads synthesized wiki pages as a high-priority memory search source.
class WikiSearchSource {
  /// Workspace root that contains the `wiki/` directory.
  final String workspaceDir;

  /// Creates a source rooted at `<workspaceDir>/wiki`.
  new({required this.workspaceDir});

  /// Searches wiki markdown pages and returns synthesized results before raw memory.
  Future<List<MemorySearchResult>> search(String query, {int limit = 10}) async {
    final results = await searchAll(query);
    return results.take(limit.clamp(1, MemoryResourceLimits.searchResults)).toList(growable: false);
  }

  /// Searches every wiki page admitted by the current traversal.
  Future<List<MemorySearchResult>> searchAll(String query) async {
    return (await searchScan(query)).results;
  }

  /// Rune bound of a search result's excerpt.
  static const searchSnippetRunes = 240;

  /// Searches the bounded wiki scan and reports incomplete coverage.
  ///
  /// Each result's text is an excerpt of at most [excerptRunes] runes, windowed
  /// on the first and last query match; a page within that bound is returned whole.
  /// [anyLabelOf] requires overlap with the page labels before ranking and omits
  /// locators for degradations whose page labels could not be read.
  Future<WikiSearchScan> searchScan(
    String query, {
    int excerptRunes = searchSnippetRunes,
    DomainLabels? anyLabelOf,
  }) async {
    final wikiDir = Directory(p.join(workspaceDir, 'wiki'));
    if (!wikiDir.existsSync()) return const WikiSearchScan(results: []);

    final terms = _queryTerms(query);
    if (terms.isEmpty) return const WikiSearchScan(results: []);

    final labelAdmission = anyLabelOf == null ? null : <String, bool>{};
    final results = <MemorySearchResult>[];
    var files = 0;
    var bytes = 0;
    var degraded = false;
    final degradations = <MemorySearchDegradation>[];
    final fileScan = await MemoryFileService.listRegularFilesBounded(wikiDir);
    var remainingFiles = fileScan.files.length;
    for (final entity in fileScan.files) {
      remainingFiles--;
      final locator = p.relative(entity.path, from: workspaceDir);
      files++;
      if (!entity.path.endsWith('.md')) continue;
      final size = entity.statSync().size;
      final remainingBytes = MemoryResourceLimits.recursiveBodyBytes - bytes;
      if (size > MemoryResourceLimits.sourceBytes || size > remainingBytes) {
        degraded = true;
        degradations.add(
          MemorySearchDegradation(
            layer: 'wiki',
            reason: size > MemoryResourceLimits.sourceBytes ? 'sourceBytes' : 'bodyBytes',
            locator: anyLabelOf == null ? locator : null,
            observed: size > MemoryResourceLimits.sourceBytes ? size : bytes + size,
            limit: size > MemoryResourceLimits.sourceBytes
                ? MemoryResourceLimits.sourceBytes
                : MemoryResourceLimits.recursiveBodyBytes,
            omittedCount: size > remainingBytes ? remainingFiles + 1 : 1,
          ),
        );
        if (size > remainingBytes) break;
        continue;
      }
      bytes += size;
      String raw;
      try {
        raw = MemoryFileService.readRegularFile(
          File(entity.path),
          maxBytes: remainingBytes < MemoryResourceLimits.sourceBytes
              ? remainingBytes
              : MemoryResourceLimits.sourceBytes,
          role: MemoryRole.wiki,
        )!;
      } on Object {
        degraded = true;
        degradations.add(
          MemorySearchDegradation(
            layer: 'wiki',
            reason: 'readFailure',
            locator: anyLabelOf == null ? locator : null,
            observed: bytes,
            limit: MemoryResourceLimits.recursiveBodyBytes,
            omittedCount: 1,
          ),
        );
        continue;
      }
      final split = _completeFrontmatter(raw);
      final frontmatter = split?.frontmatter;
      if (anyLabelOf != null &&
          (frontmatter == null ||
              !labelAdmission!.putIfAbsent(frontmatter, () => _admitsFrontmatter(frontmatter, anyLabelOf)))) {
        continue;
      }
      final body = split?.body.trimLeft() ?? raw;
      final haystack = body.toLowerCase();
      final matches = terms.where(haystack.contains).length;
      if (matches == 0) continue;

      final provenance = _provenance(frontmatter);
      final isTrusted = trustedWikiProvenance.contains(provenance);
      final isSourceBacked = provenance == 'llm-authored' && _hasSources(frontmatter);
      results.add(
        MemorySearchResult(
          text: _snippet(body, terms, excerptRunes),
          source: locator,
          category: isTrusted ? 'synthesized knowledge' : 'untrusted synthesized knowledge',
          score: (isTrusted || isSourceBacked ? -1000.0 : 1000.0) - matches,
          role: 'wiki',
          provenance: provenance ?? 'wiki',
          sourceVersion: sha256.convert(utf8.encode(raw)).toString(),
        ),
      );
    }
    _recordFileExhaustion(degradations, fileScan, workspaceDir, includeLocator: anyLabelOf == null);

    results.sort((a, b) {
      final byScore = a.score.compareTo(b.score);
      return byScore != 0 ? byScore : a.locator.compareTo(b.locator);
    });
    return WikiSearchScan(
      results: results,
      degraded: degraded || degradations.isNotEmpty,
      degradations: degradations,
      processedFiles: files,
      processedBytes: bytes,
    );
  }

  /// Lists wiki markdown pages without requiring a search term.
  Future<List<MemorySearchResult>> list({int limit = 10}) async {
    final scan = await listScan();
    return scan.results.take(limit.clamp(1, MemoryResourceLimits.searchResults)).toList();
  }

  /// Lists pages admitted by the bounded wiki scan and reports incomplete coverage.
  Future<WikiSearchScan> listScan() async {
    final wikiDir = Directory(p.join(workspaceDir, 'wiki'));
    if (!wikiDir.existsSync()) return const WikiSearchScan(results: []);

    final results = <MemorySearchResult>[];
    var files = 0;
    var bytes = 0;
    var degraded = false;
    final degradations = <MemorySearchDegradation>[];
    final fileScan = await MemoryFileService.listRegularFilesBounded(wikiDir);
    var remainingFiles = fileScan.files.length;
    for (final entity in fileScan.files) {
      remainingFiles--;
      final locator = p.relative(entity.path, from: workspaceDir);
      files++;
      if (!entity.path.endsWith('.md')) continue;
      final file = entity;
      final size = file.statSync().size;
      final remainingBytes = MemoryResourceLimits.recursiveBodyBytes - bytes;
      if (size > MemoryResourceLimits.sourceBytes || size > remainingBytes) {
        degraded = true;
        degradations.add(
          MemorySearchDegradation(
            layer: 'wiki',
            reason: size > MemoryResourceLimits.sourceBytes ? 'sourceBytes' : 'bodyBytes',
            locator: locator,
            observed: size > MemoryResourceLimits.sourceBytes ? size : bytes + size,
            limit: size > MemoryResourceLimits.sourceBytes
                ? MemoryResourceLimits.sourceBytes
                : MemoryResourceLimits.recursiveBodyBytes,
            omittedCount: size > remainingBytes ? remainingFiles + 1 : 1,
          ),
        );
        if (size > remainingBytes) break;
        continue;
      }
      bytes += size;
      String? raw;
      try {
        raw = MemoryFileService.readRegularFile(
          file,
          maxBytes: remainingBytes < MemoryResourceLimits.sourceBytes
              ? remainingBytes
              : MemoryResourceLimits.sourceBytes,
          role: MemoryRole.wiki,
        );
      } on Object {
        degraded = true;
        degradations.add(
          MemorySearchDegradation(
            layer: 'wiki',
            reason: 'readFailure',
            locator: locator,
            observed: bytes,
            limit: MemoryResourceLimits.recursiveBodyBytes,
            omittedCount: 1,
          ),
        );
        continue;
      }
      if (raw == null) continue;
      final split = _completeFrontmatter(raw);
      final body = split?.body.trimLeft() ?? raw;
      results.add(
        MemorySearchResult(
          text: _snippet(body, const [], searchSnippetRunes),
          source: locator,
          category: 'synthesized knowledge',
          score: 0,
          role: 'wiki',
          provenance: _provenance(split?.frontmatter) ?? 'wiki',
        ),
      );
    }
    _recordFileExhaustion(degradations, fileScan, workspaceDir);

    results.sort((a, b) => a.source.compareTo(b.source));
    return WikiSearchScan(
      results: results,
      degraded: degraded || degradations.isNotEmpty,
      degradations: degradations,
      processedFiles: files,
      processedBytes: bytes,
    );
  }

  /// Resolves one wiki locator without following symlinks or leaving `wiki/`.
  /// When [anyLabelOf] is supplied, unreadable pages and pages without an
  /// overlapping label return `null`.
  Future<MemorySearchResult?> resolve(String locator, {DomainLabels? anyLabelOf}) async {
    final normalized = locator.replaceAll('\\', '/');
    if (!normalized.startsWith('wiki/') || normalized.contains('/../') || normalized.endsWith('/..')) return null;
    final root = Directory(p.absolute(p.join(workspaceDir, 'wiki')));
    if (!root.existsSync()) return null;
    final file = File(p.normalize(p.join(p.absolute(workspaceDir), normalized)));
    if (!isRegularFileWithinRoot(root, file)) return null;
    final String? raw;
    try {
      raw = MemoryFileService.readRegularFile(file, role: MemoryRole.wiki);
    } on Exception {
      if (anyLabelOf != null) return null;
      rethrow;
    }
    if (raw == null) return null;
    final split = _completeFrontmatter(raw);
    if (anyLabelOf != null && !_admitsFrontmatter(split?.frontmatter, anyLabelOf)) return null;
    return MemorySearchResult(
      text: split?.body.trimLeft() ?? raw,
      source: normalized,
      category: 'synthesized knowledge',
      score: 0,
      role: 'wiki',
      provenance: _provenance(split?.frontmatter) ?? 'wiki',
      sourceVersion: sha256.convert(utf8.encode(raw)).toString(),
    );
  }

  /// Returns the labels on the exact stored page [text].
  ///
  /// Missing or invalid frontmatter or domains reads as unlabelled.
  static DomainLabels pageDomains(String text) => _frontmatterDomains(_completeFrontmatter(text)?.frontmatter);

  static DomainLabels _frontmatterDomains(String? frontmatter) {
    if (frontmatter == null) return DomainLabels.empty;
    try {
      final parsed = loadYaml(frontmatter);
      final value = parsed is YamlMap ? parsed['domains'] : null;
      return value == null ? DomainLabels.empty : DomainLabels.parse(value, field: 'domains');
    } on YamlException {
      return DomainLabels.empty;
    } on FormatException {
      return DomainLabels.empty;
    }
  }

  /// Whether the labels on the exact stored page [text] overlap [anyLabelOf].
  static bool matchesDomains(String text, DomainLabels anyLabelOf) =>
      _admitsFrontmatter(_completeFrontmatter(text)?.frontmatter, anyLabelOf);

  static bool _admitsFrontmatter(String? frontmatter, DomainLabels anyLabelOf) =>
      _frontmatterDomains(frontmatter).values.any(anyLabelOf.values.contains);

  static List<String> _queryTerms(String query) => query
      .replaceAll('"', ' ')
      .split(RegExp(r'\s+'))
      .map((term) => term.trim().toLowerCase())
      .where((term) => term.isNotEmpty)
      .toList();

  static void _recordFileExhaustion(
    List<MemorySearchDegradation> degradations,
    ({List<File> files, File? firstOmitted, int omittedCount, bool complete}) scan,
    String workspaceDir, {
    bool includeLocator = true,
  }) {
    if (scan.complete && scan.omittedCount == 0) return;
    degradations.add(
      MemorySearchDegradation(
        layer: 'wiki',
        reason: scan.complete ? 'fileLimit' : 'traversalLimit',
        locator: includeLocator && scan.firstOmitted != null
            ? p.relative(scan.firstOmitted!.path, from: workspaceDir)
            : null,
        observed: scan.complete ? scan.files.length + scan.omittedCount : null,
        limit: scan.complete ? MemoryResourceLimits.recursiveFiles : null,
        omittedCount: scan.omittedCount,
      ),
    );
  }

  // Keep the entire page available to unrestricted readers if an opening fence is unterminated.
  static ({String frontmatter, String body})? _completeFrontmatter(String text) {
    if (splitFrontmatter(text) case (frontmatter: final String frontmatter, :final body)) {
      return (frontmatter: frontmatter, body: body);
    }
    return null;
  }

  static final _provenanceLine = RegExp(r'^provenance:\s*(.+?)\r?$', multiLine: true);

  static String? _provenance(String? frontmatter) =>
      frontmatter == null ? null : _provenanceLine.firstMatch(frontmatter)?.group(1)?.replaceAll('"', '').trim();

  /// Whether the page records at least one source.
  ///
  /// Accepts the block, flow, and single-scalar shapes the writer accepts, so a
  /// hand-edited or foreign-tool-written page is not demoted for its YAML style.
  static bool _hasSources(String? frontmatter) {
    if (frontmatter == null) return false;
    final match = RegExp(r'^sources:[ \t]*(.*?)\r?$', multiLine: true).firstMatch(frontmatter);
    if (match == null) return false;
    final raw = match.group(1)!.trim();
    // A trailing comment is not a source, and neither is an empty or explicitly
    // null list: ranking such a page source-backed is the same laundering the
    // writer refuses to do.
    final commented = raw.indexOf(RegExp(r'(^|\s)#'));
    final inline = (commented == -1 ? raw : raw.substring(0, commented)).trim();
    if (inline.startsWith('[')) return inline.replaceAll(RegExp('[\\[\\]"\',\\s]'), '').isNotEmpty;
    if (inline.isNotEmpty && inline != 'null' && inline != '~') return true;
    return frontmatter
        .substring(match.end)
        .split('\n')
        .skip(1)
        .takeWhile((line) => line.startsWith(RegExp(r'\s')))
        .any((line) => line.trim().startsWith('- ') && line.trim().length > 2);
  }

  /// A wiki page grows by appending supplement sections, so the first and the
  /// last match can sit many sections apart. Anchored only on the first match,
  /// the snippet would show the oldest section for every query and hide
  /// everything appended since; when the last match falls outside the window at
  /// the first, the budget is split between a window at each so the newest
  /// matching content is visible from the search result itself.
  static String _snippet(String text, List<String> terms, int width) {
    final compact = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    final runes = compact.runes.toList(growable: false);
    if (runes.length <= width) return compact;
    final lower = compact.toLowerCase();
    final first = terms.map(lower.indexOf).where((index) => index >= 0).fold<int?>(null, (best, index) {
      if (best == null || index < best) return index;
      return best;
    });
    final firstRune = first == null ? 0 : compact.substring(0, first).runes.length;
    final start = (firstRune - width ~/ 3).clamp(0, runes.length);
    final last = terms.map(lower.lastIndexOf).fold(-1, (best, index) => index > best ? index : best);
    final lastRune = last < 0 ? 0 : compact.substring(0, last).runes.length;
    if (lastRune < start + width) {
      return String.fromCharCodes(runes.sublist(start, (start + width).clamp(0, runes.length)));
    }
    // Two windows plus the ' … ' separator fit the width.
    final half = (width - 4) ~/ 2;
    final headStart = (firstRune - width ~/ 6).clamp(0, runes.length);
    final tailStart = (lastRune - width ~/ 6).clamp(0, runes.length);
    final head = runes.sublist(headStart, (headStart + half).clamp(0, runes.length));
    final tail = runes.sublist(tailStart, (tailStart + half).clamp(0, runes.length));
    return '${String.fromCharCodes(head)} … ${String.fromCharCodes(tail)}';
  }
}

/// Accepted wiki candidates plus bounded-scan coverage.
final class WikiSearchScan {
  /// Creates one bounded wiki scan result.
  const new({
    required this.results,
    this.degraded = false,
    this.degradations = const [],
    this.processedFiles = 0,
    this.processedBytes = 0,
  });

  /// Candidates admitted and matched before output top-K.
  final List<MemorySearchResult> results;

  /// Whether a file or byte ceiling or file failure reduced coverage.
  final bool degraded;

  /// Structured limit and failure evidence for omitted wiki sources.
  final List<MemorySearchDegradation> degradations;

  /// Regular files admitted by this request, including unsupported extensions.
  final int processedFiles;

  /// Admitted body bytes read by this request.
  final int processedBytes;
}
