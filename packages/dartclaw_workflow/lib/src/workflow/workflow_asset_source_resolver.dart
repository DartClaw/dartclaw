import 'dart:io';

import 'package:path/path.dart' as p;

/// Finds DartClaw's own workflow definitions in a source checkout.
///
/// Trust assumption: the candidate roots (`Platform.script`,
/// `Platform.resolvedExecutable`, `Directory.current`) and the path from
/// each up to the filesystem root are operator-controlled. A crafted
/// `packages/dartclaw_workflow/` directory anywhere on those paths would be
/// picked up. This is acceptable for the current threat model (DartClaw runs
/// against operator CWDs); if that widens, anchor resolution to
/// `Isolate.resolvePackageUri` and drop the upward filesystem walk.
class WorkflowAssetSourceResolver {
  const new _();

  /// The directory the built-in workflow definitions are read from in place,
  /// or null when they come from the binary.
  ///
  /// [suppliedDir] is the definitions directory of explicitly resolved assets.
  /// With [discoverSourceTree] a checkout beside the process is a source too:
  /// second to [suppliedDir], or ahead of it with [preferSourceTree].
  ///
  /// [candidateRootsForTesting] replaces the roots discovery walks up from,
  /// which tests cannot otherwise control; an empty list finds nothing.
  static String? resolveBuiltInWorkflowSourceDir({
    String? suppliedDir,
    bool discoverSourceTree = true,
    bool preferSourceTree = false,
    Iterable<String>? candidateRootsForTesting,
  }) {
    final discoveredDir = discoverSourceTree
        ? _discover(
            p.join('packages', 'dartclaw_workflow', 'lib', 'src', 'workflow', 'definitions'),
            candidateRoots: candidateRootsForTesting,
          )
        : null;
    final sourceDir = preferSourceTree ? (discoveredDir ?? suppliedDir) : (suppliedDir ?? discoveredDir);
    // A supplied directory is inferred from the server's template path, so the
    // tree it names may hold no definitions.
    return sourceDir != null && Directory(sourceDir).existsSync() ? sourceDir : null;
  }

  static String? _discover(String relativePath, {Iterable<String>? candidateRoots}) {
    final roots =
        candidateRoots ??
        {
          if (Platform.script.scheme == 'file') p.dirname(Platform.script.toFilePath()),
          p.dirname(Platform.resolvedExecutable),
          Directory.current.path,
        };
    for (final root in roots) {
      var current = p.normalize(root);
      while (true) {
        final candidate = p.join(current, relativePath);
        if (Directory(candidate).existsSync()) return candidate;

        final parent = p.dirname(current);
        if (parent == current) break;
        current = parent;
      }
    }
    return null;
  }
}
