import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';

import 'content_classification_contract.dart';
import 'content_classifier.dart';
import 'http_request.dart';

/// [ContentClassifier] that calls the Anthropic Messages API directly.
///
/// Requires an `ANTHROPIC_API_KEY`. Opt-in via `content_guard.classifier: anthropic_api`.
class AnthropicApiClassifier implements ContentClassifier {
  static final _log = Logger('AnthropicApiClassifier');

  /// Anthropic API key used to authenticate requests.
  final String apiKey;

  /// Anthropic model name used for classification.
  final String model;
  final HttpClientFactory _httpFactory;

  static const _apiUrl = 'api.anthropic.com';
  static const _apiVersion = '2023-06-01';
  static const _defaultModel = 'haiku';

  /// Creates a classifier backed by the Anthropic Messages API.
  new({required this.apiKey, this.model = _defaultModel, HttpClientFactory? httpFactory})
    : _httpFactory = httpFactory ?? HttpClient.new;

  @override
  Future<String> classify(String content, {Duration timeout = const Duration(seconds: 15)}) async {
    final response = await httpRequest(
      Uri.https(_apiUrl, '/v1/messages'),
      method: 'POST',
      headers: {'content-type': 'application/json', 'x-api-key': apiKey, 'anthropic-version': _apiVersion},
      body: jsonEncode({
        'model': model,
        'max_tokens': 20,
        'system': ContentClassificationContract.classificationPrompt,
        'messages': [
          {
            'role': 'user',
            'content': 'Classify this content:\n\n${ContentClassificationContract.frameContent(content)}',
          },
        ],
      }),
      timeout: timeout,
      factory: _httpFactory,
    );

    if (response.statusCode != 200) {
      throw HttpException('Anthropic API returned ${response.statusCode}: ${response.body}');
    }

    final json = jsonDecode(response.body) as Map<String, dynamic>;
    final contentList = json['content'] as List?;
    if (contentList == null || contentList.isEmpty) {
      throw FormatException('Empty content in API response');
    }

    final text = (contentList.first as Map<String, dynamic>)['text'] as String? ?? '';
    final classification = text.trim().toLowerCase();

    if (!ContentClassificationContract.labels.contains(classification)) {
      _log.warning('Unexpected classification: "$classification" — treating as unsafe');
      return 'harmful_content';
    }

    return classification;
  }
}
