import 'package:dartclaw_core/dartclaw_core.dart';

import 'markdown_converter.dart';

/// Format agent output into a list of ChannelResponses ready for sending.
///
/// Converts Markdown, chunks the text, and puts [prefix] on its own line above the first chunk when it is not empty.
List<ChannelResponse> formatResponse(String agentOutput, {required String prefix, required int maxChunkSize}) {
  final formattedText = markdownToWhatsApp(agentOutput);

  final header = prefix.isEmpty ? '' : '$prefix\n\n';

  final textChunks = chunkNativeChatMarkup(formattedText, maxSize: maxChunkSize - header.length);
  if (textChunks.isEmpty) return [];

  final responses = <ChannelResponse>[];

  responses.add(ChannelResponse(text: '$header${textChunks.first}'));

  // Subsequent chunks: text only
  for (var i = 1; i < textChunks.length; i++) {
    responses.add(ChannelResponse(text: textChunks[i]));
  }

  return responses;
}
