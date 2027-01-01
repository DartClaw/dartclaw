import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:uuid/uuid.dart';

import '../util/text_boundary.dart';
import 'canonical_memory.dart';
import 'memory_corpus.dart';
import 'memory_corpus_service.dart';
import 'memory_documents.dart';
import 'memory_resource_limits.dart';

/// Manages daily memory logs and bounded reads of workspace memory files.
class MemoryFileService {
  /// Maximum UTF-8 size of one daily-log record before a visible truncation marker is added.
  static const maxDailyLogEntryBytes = 512 * 1024;

  /// Maximum UTF-8 size retained in one date-partitioned daily-log file.
  static const maxDailyLogFileBytes = MemoryResourceLimits.observationPartitionBytes;

  /// Maximum size read from one canonical workspace text file.
  static const maxReadableFileBytes = MemoryResourceLimits.sourceBytes;
  static const _maxTraversalEntities = MemoryResourceLimits.recursiveFiles * 2 + 1;
  static const _dailyLogEntryTruncated = '\n\n[Daily log record truncated at 512 KiB]\n';
  static const _uuid = Uuid();
  final MemoryCorpusService corpusService;

  new({required this.corpusService});

  /// Appends an observation to the UTC day's daily log (`memory/YYYY-MM-DD.md`).
  Future<void> appendDailyLog(String entry, {MemorySourceRef? source}) async {
    final recorded = DateTime.now().toUtc();
    final date = recorded.toIso8601String().substring(0, 10);
    final path = 'memory/$date.md';
    while (true) {
      final manifest = await corpusService.manifest();
      final result = await corpusService.changeSelected<void>(
        expectedRevision: manifest.collectionRevision,
        include: (role, locator) => role == MemoryRole.observation && locator == path,
        paths: [path],
        prepare: (corpus) {
          final bounded = _truncateUtf8(entry, maxDailyLogEntryBytes, _dailyLogEntryTruncated).trim();
          final observation = MemoryObservation(
            id: _uuid.v4(),
            recorded: recorded,
            content: bounded,
            trustLabel: 'untrusted-user-content',
            isTruncated: bounded != entry.trim(),
            provenance: source ?? MemorySourceRef(sourceLocator: 'daily-log'),
          );
          MemoryObservationDocument? prior;
          for (final document in corpus.observations) {
            if (document.date == date) prior = document;
          }
          final document = MemoryObservationDocument(
            date: date,
            observations: [...prior?.observations ?? const <MemoryObservation>[], observation],
          );
          final replacement = CanonicalMemoryCorpus(index: corpus.index, observations: [document]);
          final projectedBytes = replacement.byteInventory()[path]!.length;
          final currentBytes = prior == null
              ? 0
              : CanonicalMemoryCorpus(index: corpus.index, observations: [prior]).byteInventory()[path]!.length;
          if (projectedBytes > maxDailyLogFileBytes) {
            throw MemoryResourceLimitException(
              role: MemoryRole.observation,
              locator: path,
              observedBytes: projectedBytes,
              limitBytes: maxDailyLogFileBytes,
              currentBytes: currentBytes,
            );
          }
          return MemoryCorpusChange(value: null, replacement: replacement);
        },
      );
      if (!result.wasStale) return;
    }
  }

  /// Strips markdown formatting for cleaner lexical indexing.
  static String stripMarkdown(String text) => text
      .replaceAll(RegExp(r'#{1,6}\s*'), '')
      .replaceAll(RegExp(r'\*{1,2}|_{1,2}'), '')
      .replaceAll(RegExp(r'`{1,3}'), '')
      .replaceAllMapped(RegExp(r'\[([^\]]+)\]\([^)]+\)'), (m) => m.group(1)!)
      .replaceAll(RegExp(r'^>\s*', multiLine: true), '')
      .trim();

  /// Splits longer text at paragraph, line or word boundaries.
  ///
  /// A hard cut keeps UTF-16 pairs together, even with a one-unit limit.
  static List<String> splitParagraphs(String text, {int maxChars = 500}) {
    if (text.length <= maxChars) return [text];
    final chunks = <String>[];
    for (final para in text.split('\n\n')) {
      if (para.length <= maxChars) {
        chunks.add(para);
        continue;
      }
      var remaining = '';
      for (final line in para.split('\n')) {
        if (remaining.isNotEmpty && remaining.length + line.length + 1 > maxChars) {
          chunks.add(remaining.trim());
          remaining = '';
        }
        remaining = remaining.isEmpty ? line : '$remaining\n$line';
      }
      remaining = remaining.trim();
      while (remaining.length > maxChars) {
        var end = remaining.lastIndexOf(' ', maxChars);
        if (end <= 0) end = safeUtf16BreakPoint(remaining, maxChars);
        chunks.add(remaining.substring(0, end).trim());
        remaining = remaining.substring(end).trim();
      }
      if (remaining.isNotEmpty) chunks.add(remaining);
    }
    return chunks.where((c) => c.isNotEmpty).toList();
  }

  static String _truncateUtf8(String value, int maxBytes, String marker) {
    if (utf8.encode(value).length <= maxBytes) return value;
    return '${truncateUtf8Bytes(value, maxBytes - utf8.encode(marker).length)}$marker';
  }

  /// Reads [file] when its stable leaf is regular; returns `null` if missing and rejects symlinks and non-files.
  static String? readRegularFile(File file, {int maxBytes = maxReadableFileBytes, MemoryRole? role}) {
    final type = FileSystemEntity.typeSync(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return null;
    if (type != FileSystemEntityType.file) throw FileSystemException('Unexpected filesystem entity', file.path);
    final handle = file.openSync();
    try {
      final sizeBytes = handle.lengthSync();
      if (sizeBytes > maxBytes) {
        if (role != null) {
          throw MemoryResourceLimitException(
            role: role,
            locator: file.path,
            observedBytes: sizeBytes,
            limitBytes: maxBytes,
          );
        }
        throw FileSystemException('File exceeds $maxBytes-byte read limit', file.path);
      }
      final bytes = handle.readSync(sizeBytes);
      return utf8.decode(bytes);
    } finally {
      handle.closeSync();
    }
  }

  /// Selects at most [limit] regular descendants in stable relative-path order without following links.
  ///
  /// [complete] is false when the fixed entity-traversal budget prevents proving a deterministic prefix.
  /// In that case no filesystem-order-dependent candidate is returned.
  static Future<({List<File> files, File? firstOmitted, int omittedCount, bool complete})> listRegularFilesBounded(
    Directory root, {
    int limit = MemoryResourceLimits.recursiveFiles,
  }) async {
    if (limit < 1 || limit > MemoryResourceLimits.recursiveFiles) {
      throw ArgumentError.value(limit, 'limit', 'must be between 1 and ${MemoryResourceLimits.recursiveFiles}');
    }
    if (FileSystemEntity.typeSync(root.path, followLinks: false) != FileSystemEntityType.directory) {
      throw FileSystemException('Expected a regular directory', root.path);
    }

    final collection = await _collectRegularFiles(root);
    if (!collection.complete) {
      return (files: const <File>[], firstOmitted: null, omittedCount: 0, complete: false);
    }
    final selected = collection.files;
    selected.sort((left, right) => left.path.compareTo(right.path));
    final firstOmitted = selected.length > limit ? selected[limit] : null;
    return (
      files: List<File>.unmodifiable(selected.take(limit)),
      firstOmitted: firstOmitted,
      omittedCount: selected.length > limit ? selected.length - limit : 0,
      complete: true,
    );
  }

  static Future<({List<File> files, bool complete})> _collectRegularFiles(Directory root) async {
    final selected = <File>[];
    final pending = <Directory>[root];
    var visitedEntities = 0;
    while (pending.isNotEmpty) {
      final directory = pending.removeLast();
      final entries = <FileSystemEntity>[];
      await for (final entity in directory.list(followLinks: false)) {
        visitedEntities++;
        if (visitedEntities > _maxTraversalEntities) {
          return (files: const <File>[], complete: false);
        }
        entries.add(entity);
      }
      entries.sort((left, right) => left.path.compareTo(right.path));
      for (final entity in entries) {
        if (entity is File) selected.add(entity);
        if (entity is Directory) pending.add(entity);
      }
      pending.sort((left, right) => right.path.compareTo(left.path));
    }
    return (files: selected, complete: true);
  }
}
