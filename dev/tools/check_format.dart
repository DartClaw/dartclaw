import 'dart:io';

// Split through package lib/src and test subdirectories. Leave deeper traversal
// to the formatter and keep its default exclusions for hidden paths and links.
Iterable<String> _inputs(Directory directory, int depth) sync* {
  final entries = directory.listSync(followLinks: false)..sort((a, b) => a.path.compareTo(b.path));
  for (final entry in entries) {
    final name = entry.path.split(Platform.pathSeparator).last;
    if (name.startsWith('.')) continue;
    if (entry is File && name.endsWith('.dart')) yield entry.path;
    if (entry is Directory) {
      if (depth == 0) {
        yield entry.path;
      } else {
        yield* _inputs(entry, depth - 1);
      }
    }
  }
}

Future<void> main() async {
  final workers = Platform.numberOfProcessors.clamp(1, 6);
  final batches = List.generate(workers, (_) => <String>[]);
  var next = 0;
  for (final path in _inputs(Directory('.'), 4)) {
    batches[next++ % workers].add(path);
  }

  // Windows limits a command line to 32,767 UTF-16 units. Reserve space for
  // the SDK path, flags and quoting on small guests with large batches.
  if (Platform.isWindows && batches.any((paths) => paths.join('" "').length > 30000)) {
    batches
      ..clear()
      ..add(['.']);
  }
  await Future.wait(
    batches.where((paths) => paths.isNotEmpty).map((paths) async {
      final result = await Process.run(Platform.resolvedExecutable, [
        'format',
        '--line-length=120',
        '--output=none',
        '--set-exit-if-changed',
        ...paths,
      ]);
      stdout.write(result.stdout);
      stderr.write(result.stderr);
      if (result.exitCode != 0) exitCode = 1;
    }),
  );
}
