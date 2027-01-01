import 'dart:async';
import 'dart:convert';
import 'dart:io';

enum PostgresCut { commitRequest, commitReply, autocommitReply }

/// A loopback-only plaintext PostgreSQL fixture. The simple COMMIT travels as
/// one Q frame. The extended INSERT executes in the Bind/Execute exchange.
final class PostgresWireCut(final ServerSocket listener, final PostgresCut cut) {
  final intercepted = Completer<void>();
  Socket? client;
  Socket? server;
  int dispatches = 0;
  int requestBytes = 0;
  int responseBytes = 0;
  bool armed = false;
  String? armAfter;
  int get port => listener.port;

  static Future<PostgresWireCut> listen(PostgresCut cut) async {
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final proxy = PostgresWireCut(listener, cut);
    listener.listen(proxy._accept);
    return proxy;
  }

  Future<void> _accept(Socket incoming) async {
    if (client != null) {
      final uri = Uri.parse(Platform.environment['DARTCLAW_TEST_POSTGRES_URL']!);
      final upstream = await Socket.connect(uri.host, uri.port);
      upstream.listen(incoming.add, onDone: incoming.destroy, onError: (Object _) => incoming.destroy());
      incoming.listen(upstream.add, onDone: upstream.destroy, onError: (Object _) => upstream.destroy());
      return;
    }
    client = incoming;
    final uri = Uri.parse(Platform.environment['DARTCLAW_TEST_POSTGRES_URL']!);
    final upstream = server = await Socket.connect(uri.host, uri.port);
    var clientStream = '';
    var serverStream = '';
    final request = cut == PostgresCut.autocommitReply ? 'WITH change AS (INSERT INTO edits' : 'COMMIT';
    final completion = cut == PostgresCut.autocommitReply ? 'INSERT 0 1' : 'COMMIT';
    void intercept() {
      dispatches = request.allMatches(clientStream).length;
      if (!intercepted.isCompleted) intercepted.complete();
    }

    incoming.listen(
      (bytes) {
        requestBytes += bytes.length;
        if (armAfter case final marker? when latin1.decode(bytes).contains(marker)) arm();
        if (armed) clientStream += latin1.decode(bytes);
        if (armed && cut == PostgresCut.commitRequest && clientStream.contains(request)) {
          intercept();
          return;
        }
        upstream.add(bytes);
      },
      onDone: upstream.destroy,
      onError: (Object _) => upstream.destroy(),
    );
    upstream.listen(
      (bytes) {
        responseBytes += bytes.length;
        if (armed) {
          serverStream += latin1.decode(bytes);
          if (serverStream.contains(completion)) {
            intercept();
            return;
          }
        }
        incoming.add(bytes);
      },
      onDone: incoming.destroy,
      onError: (Object _) => incoming.destroy(),
    );
  }

  void arm() => armed = true;

  void disconnect() {
    client?.destroy();
    server?.destroy();
  }

  Future<void> close() async {
    disconnect();
    await listener.close();
  }
}
