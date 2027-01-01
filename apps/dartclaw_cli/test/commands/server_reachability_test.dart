import 'dart:io';

import 'package:dartclaw_cli/src/commands/server_reachability.dart';
import 'package:test/test.dart';

void main() {
  test('waitForServer polls until the server is ready', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var probes = 0;
    server.listen((request) async {
      request.response.statusCode = ++probes < 3 ? 503 : 200;
      await request.response.close();
    });

    expect(
      await waitForServer(Uri.parse('http://127.0.0.1:${server.port}'), interval: const Duration(milliseconds: 1)),
      isTrue,
    );
    expect(probes, 3);
  });

  test('waitForServer gives up when nothing answers', () async {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();

    expect(
      await waitForServer(
        Uri.parse('http://127.0.0.1:$port'),
        timeout: const Duration(milliseconds: 20),
        interval: const Duration(milliseconds: 1),
      ),
      isFalse,
    );
  });
}
