import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_workflow/dartclaw_workflow.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory root;
  late Directory handoff;

  setUp(() {
    root = Directory.systemTemp.createTempSync('pull_request_handoff_');
    handoff = Directory(p.join(root.path, 'ship'))..createSync();
  });
  tearDown(() => root.deleteSync(recursive: true));

  Map<String, Object?> validJson({List<Object?>? attachments}) => {
    'schemaVersion': '2',
    'base': 'main',
    'head': 'feat/login',
    'headSha': 'a' * 40,
    'title': 'Show the login error',
    'body': 'Why.\n\n![The login error state](shots/login.png)\n\n## Ship summary\n\nPRD: -',
    'attachments':
        attachments ??
        [
          {'path': 'shots/login.png', 'alt': 'The login error state'},
          {'path': 'login-flow.mp4', 'alt': null},
        ],
  };

  void writeFile(String relative, [List<int> bytes = const [1, 2, 3]]) => File(p.join(handoff.path, relative))
    ..parent.createSync(recursive: true)
    ..writeAsBytesSync(bytes);

  String writeHandoff(Map<String, Object?> json) {
    final file = File(p.join(handoff.path, pullRequestHandoffFileName))..writeAsStringSync(jsonEncode(json));
    return file.path;
  }

  Future<String> rejection(Map<String, Object?> json) async {
    try {
      await readPullRequestHandoff(writeHandoff(json));
    } on FormatException catch (error) {
      return error.message;
    }
    fail('expected the handoff to be rejected');
  }

  group('readPullRequestHandoff', () {
    test('reads a valid handoff with its attachments', () async {
      writeFile('shots/login.png');
      writeFile('login-flow.mp4');

      final pullRequest = await readPullRequestHandoff(writeHandoff(validJson()));

      expect(pullRequest.title, 'Show the login error');
      expect(pullRequest.body, endsWith('## Ship summary\n\nPRD: -'));
      final read = pullRequest.handoff!;
      expect(read.directory, handoff.resolveSymbolicLinksSync());
      expect((read.base, read.head, read.headSha), ('main', 'feat/login', 'a' * 40));
      expect(
        [for (final a in read.attachments) (a.path, a.alt)],
        [('shots/login.png', 'The login error state'), ('login-flow.mp4', null)],
      );
      expect(read.digest, hasLength(64));
    });

    test('the digest changes with an attachment\'s bytes', () async {
      writeFile('shots/login.png');
      writeFile('login-flow.mp4');
      final path = writeHandoff(validJson());
      final first = (await readPullRequestHandoff(path)).handoff!;
      expect(await first.attachments.first.isUnchangedIn(first.directory), isTrue);

      writeFile('shots/login.png', [9, 9, 9]);
      final second = (await readPullRequestHandoff(path)).handoff!;

      expect(second.digest, isNot(first.digest));
      expect(await first.attachments.first.isUnchangedIn(first.directory), isFalse);
    });

    final badFields = <String, (Map<String, Object?> Function(Map<String, Object?>), String)>{
      'schemaVersion': ((json) => {...json, 'schemaVersion': 2}, 'schemaVersion:'),
      'legacy schemaVersion': ((json) => {...json, 'schemaVersion': '1'}..remove('headSha'), 'schemaVersion:'),
      'missing schemaVersion': ((json) => {...json}..remove('schemaVersion'), 'schemaVersion:'),
      'title': ((json) => {...json, 'title': '  '}, 'title:'),
      'body': ((json) => {...json, 'body': 7}, 'body:'),
      'base': ((json) => {...json}..remove('base'), 'base:'),
      'head': ((json) => {...json, 'head': ''}, 'head:'),
      'missing headSha': ((json) => {...json}..remove('headSha'), 'headSha:'),
      'abbreviated headSha': ((json) => {...json, 'headSha': 'a' * 7}, 'headSha:'),
      'invalid headSha': ((json) => {...json, 'headSha': 'x' * 40}, 'headSha:'),
      'attachments': ((json) => {...json, 'attachments': 'none'}, 'attachments:'),
      'attachment entry': (
        (json) => {
          ...json,
          'attachments': ['shots/login.png'],
        },
        'attachments[0]:',
      ),
      'missing alt': (
        (json) => {
          ...json,
          'attachments': [
            {'path': 'shots/login.png'},
          ],
        },
        'attachments[0].alt:',
      ),
      'blank alt': (
        (json) => {
          ...json,
          'attachments': [
            {'path': 'shots/login.png', 'alt': ' '},
          ],
        },
        'attachments[0].alt:',
      ),
    };
    for (final MapEntry(key: name, value: (mutate, field)) in badFields.entries) {
      test('rejects a bad $name, naming the field', () async {
        writeFile('shots/login.png');
        writeFile('login-flow.mp4');
        expect(await rejection(mutate(validJson())), startsWith(field));
      });
    }

    final badPaths = <String, String>{
      '/etc/passwd.png': 'must be relative',
      '../outside.png': 'must not contain ".."',
      'shots/../../outside.png': 'must not contain ".."',
      'my shot.png': 'spaces or "#"',
      'shot#1.png': 'spaces or "#"',
      'notes.txt': 'not an image or video',
      'missing.png': 'does not exist',
    };
    for (final MapEntry(key: path, value: reason) in badPaths.entries) {
      test('rejects attachment path "$path"', () async {
        final message = await rejection(
          validJson(
            attachments: [
              {'path': path, 'alt': 'alt'},
            ],
          ),
        );
        expect(message, allOf(startsWith('attachments[0].path:'), contains(reason)));
      });
    }

    test('rejects an attachment that is a symlink to a file outside the handoff folder', () async {
      final outside = File(p.join(root.path, 'secret.png'))..writeAsBytesSync([1]);
      Link(p.join(handoff.path, 'escape.png')).createSync(outside.path);

      final message = await rejection(
        validJson(
          attachments: [
            {'path': 'escape.png', 'alt': 'alt'},
          ],
        ),
      );

      expect(message, allOf(startsWith('attachments[0].path:'), contains('outside the handoff folder')));
    });

    test('rejects an attachment under a symlinked folder that leaves the handoff folder', () async {
      Directory(p.join(root.path, 'elsewhere')).createSync();
      File(p.join(root.path, 'elsewhere', 'shot.png')).writeAsBytesSync([1]);
      Link(p.join(handoff.path, 'shots')).createSync(p.join(root.path, 'elsewhere'));

      final message = await rejection(
        validJson(
          attachments: [
            {'path': 'shots/shot.png', 'alt': 'alt'},
          ],
        ),
      );

      expect(message, contains('outside the handoff folder'));
    });

    test('rejects a directory named like an image', () async {
      Directory(p.join(handoff.path, 'folder.png')).createSync();
      final message = await rejection(
        validJson(
          attachments: [
            {'path': 'folder.png', 'alt': 'alt'},
          ],
        ),
      );
      expect(message, contains('not a regular file'));
    });

    test('rejects more than $pullRequestAttachmentMaxCount attachments', () async {
      final attachments = [
        for (var i = 0; i <= pullRequestAttachmentMaxCount; i++) {'path': 'shot-$i.png', 'alt': 'shot $i'},
      ];
      for (final attachment in attachments) {
        writeFile(attachment['path']!);
      }

      expect(await rejection(validJson(attachments: attachments)), startsWith('attachments: 51 files'));
    });

    test('rejects an attachment over $pullRequestAttachmentMaxBytes bytes', () async {
      File(p.join(handoff.path, 'big.mp4')).openSync(mode: FileMode.write)
        ..setPositionSync(pullRequestAttachmentMaxBytes)
        ..writeByteSync(0)
        ..closeSync();

      final message = await rejection(
        validJson(
          attachments: [
            {'path': 'big.mp4', 'alt': null},
          ],
        ),
      );

      expect(message, allOf(startsWith('attachments[0].path:'), contains('at most')));
    });

    test('rejects a pull-request.json that is a symlink', () async {
      final real = File(p.join(root.path, 'real.json'))..writeAsStringSync(jsonEncode(validJson(attachments: [])));
      final link = Link(p.join(handoff.path, pullRequestHandoffFileName))..createSync(real.path);

      expect(() => readPullRequestHandoff(link.path), throwsA(isA<FormatException>()));
    });

    test('rejects a relative handoff path', () {
      expect(() => readPullRequestHandoff('ship/pull-request.json'), throwsA(isA<FormatException>()));
    });
  });

  group('workflowPullRequestFrom', () {
    test('reads a {title, body} object, with no handoff', () async {
      final pullRequest = await workflowPullRequestFrom({'title': 'T', 'body': 'B'});
      expect((pullRequest.title, pullRequest.body, pullRequest.handoff), ('T', 'B', null));
    });

    test('rejects a blank body', () {
      expect(
        () => workflowPullRequestFrom({'title': 'T', 'body': ' '}),
        throwsA(isA<FormatException>().having((e) => e.message, 'message', startsWith('body:'))),
      );
    });

    test('reads a string as a handoff path', () async {
      final pullRequest = await workflowPullRequestFrom(writeHandoff(validJson(attachments: [])));
      expect(pullRequest.handoff?.attachments, isEmpty);
    });
  });
}
