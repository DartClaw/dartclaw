import 'dart:convert';
import 'dart:io';

/// One request [FakeGitHubApi] received.
typedef GitHubApiRequest = ({String method, String host, String path, String? authorization, String body});

/// A canned GitHub answer: the HTTP status and the JSON-encodable body.
typedef GitHubApiAnswer = ({int status, Object body});

/// A loopback GitHub REST API that records every request and answers each
/// `'<METHOD> <path>'` key of its answers, with 404 for any other.
///
/// Point a client at [uri], or install [interceptor] as `HttpOverrides.global`
/// so every client the process creates connects here whatever host it names,
/// `https://api.github.com` included.
final class FakeGitHubApi {
  new _(this._server, this._answers) {
    _server.listen((request) async {
      requests.add((
        method: request.method,
        host: request.headers.host ?? '',
        path: request.uri.path,
        authorization: request.headers.value(HttpHeaders.authorizationHeader),
        body: await utf8.decodeStream(request),
      ));
      final answer = _answers['${request.method} ${request.uri.path}'];
      request.response
        ..statusCode = answer?.status ?? HttpStatus.notFound
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(answer?.body ?? const {'message': 'Not Found'}));
      await request.response.close();
    });
  }

  static Future<FakeGitHubApi> start(Map<String, GitHubApiAnswer> answers) async =>
      FakeGitHubApi._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0), answers);

  final HttpServer _server;
  final Map<String, GitHubApiAnswer> _answers;
  final requests = <GitHubApiRequest>[];

  Uri get uri => Uri.parse('http://127.0.0.1:${_server.port}');

  HttpOverrides get interceptor => _LoopbackOverrides(_server.port);

  Future<void> close() => _server.close(force: true);
}

final class _LoopbackOverrides extends HttpOverrides {
  new(this._port);

  final int _port;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (uri, proxyHost, proxyPort) => Socket.startConnect(InternetAddress.loopbackIPv4, _port);
}
