import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_slack/dartclaw_slack.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show SchemaValidator;
import 'package:logging/logging.dart';
import 'package:uuid/uuid.dart';

import '../conversation/session_findings.dart';
import '../conversation/turn_completion.dart';
import '../knowledge/publication_graph_store.dart';
import '../knowledge/source_link_sharing.dart';
import '../mcp/kg_tools.dart';
import '../mcp/mcp_server.dart';

typedef _Source = ({Session session, TurnProvenance turn, Channel channel});
typedef PublicationWriter = ({KgAddTool tool, PublicationGraphStore graph});

/// Binds the verified native sender and post to the protected preview and its durable graph outcome.
final class ChannelPublication {
  const new({
    required this.findings,
    required this.writer,
    required this.provenanceFor,
    required this.currentScope,
    required this.channelFor,
    required this.isAdmin,
    required this.redactor,
    required this.sourceLinks,
  });

  final SessionFindings findings;
  final PublicationWriter? Function() writer;
  final TurnProvenance? Function(Session, String) provenanceFor;
  final FindChannelScope currentScope;
  final Channel? Function(ChannelType) channelFor;
  final bool Function(String) isAdmin;
  final MessageRedactor? redactor;
  final SourceLinkSharing? sourceLinks;

  static const editCommand = '/publication-preview';
  static const _unavailable = 'Publication is unavailable in this conversation.';
  static const _expired = 'Publication review expired. Request a fresh review in this thread.';
  static const _invalidFields = 'The publication cannot include private links or original identifiers.';
  static final _lineBoundaries = RegExp(r'[\r\n\u0085\u2028\u2029]+');
  static const _uuid = Uuid();
  static final _log = Logger('ChannelPublication');

  bool canOffer(Session session, Channel channel, TurnProvenance turn) {
    final sender = turn.senderId;
    if (sender == null ||
        !isAdmin(sender) ||
        writer() == null ||
        turn.threadId == null ||
        channel is! SlackChannel && channel is! GoogleChatChannel) {
      return false;
    }
    // A Slack DM key can identify a peer while the click identifies the DM channel.
    final route = provenanceFor(session, sender);
    return route != null &&
        route.channelType == turn.channelType &&
        route.recipientId == turn.recipientId &&
        route.threadId == turn.threadId;
  }

  /// Called with the conversation mutation boundary held by Session summary.
  Future<bool> offer(
    Session session,
    TurnProvenance turn,
    Channel channel,
    String senderName,
    String summary,
    String display,
  ) async {
    if (!canOffer(session, channel, turn)) return false;
    final evidence = await findings.publicationEvidence(session.id, summary, turn, fresh: true);
    if (evidence == null) return false;
    return _postControl(
      (session: session, turn: turn, channel: channel),
      evidence,
      display,
      {'summary': summary, 'sender_name': senderName},
      [ThreadPublicationAction.review],
    );
  }

  /// A command can replace the content of a preview. Only a native button can commit it.
  Future<void> edit(Session session, TurnProvenance turn, Channel channel, String senderName, String input) async {
    final source = (session: session, turn: turn, channel: channel);
    final summaryEnd = input.indexOf(RegExp(r'\s'));
    if (summaryEnd < 0 || !canOffer(session, channel, turn)) {
      await _reply(source, _unavailable);
      return;
    }
    final summary = input.substring(0, summaryEnd);
    final body = input.substring(summaryEnd).trim();
    if (!isValidUuid(summary) || body.length > 3000) {
      await _reply(source, 'Supply the summary ID and the exact publication fields.');
      return;
    }
    final controls = await findings.publicationControls(session.id, turn);
    final authorized = controls.values.any((row) => row['summary'] == summary && row['sender'] == turn.senderId);
    if (!authorized) {
      await _reply(source, _unavailable);
      return;
    }
    final Object? edits;
    try {
      edits = jsonDecode(body);
    } on FormatException {
      await _reply(source, 'Supply the exact publication fields as a JSON object.');
      return;
    }
    if (edits is! Map<String, dynamic>) return _reply(source, 'Supply the exact publication fields as a JSON object.');
    await _preview(source, summary, senderName, edits: edits);
  }

  Future<void> handle(ThreadPublicationClick click) async {
    final lookup = click.lookup.split(':');
    final channel = channelFor(click.channel);
    if (channel == null || lookup.length != 2 || !lookup.every(isValidUuid)) return;
    try {
      final session = await findings.sessions.getSession(lookup.first);
      final turn = session == null ? null : provenanceFor(session, click.sender);
      if (turn == null ||
          turn.channelType != click.channel.name ||
          turn.recipientId != click.recipient ||
          turn.threadId != click.thread) {
        return;
      }
      final source = (session: session!, turn: turn, channel: channel);
      await findings.mutations.run(session.id, () async {
        final records = await findings.publicationControls(session.id, turn);
        final record = records[lookup.last] as Map<String, dynamic>?;
        if (record == null ||
            record['sender'] != click.sender ||
            record['post'] != click.post ||
            record['scope'] != currentScope(session, turn) ||
            !canOffer(session, channel, turn)) {
          await _reply(source, _unavailable);
          return;
        }
        final summary = record['summary'] as String;
        final token = lookup.last;
        switch ((click.action, record['fact'] != null)) {
          case (ThreadPublicationAction.review, false):
            return _preview(source, summary, record['sender_name'] as String);
          case (ThreadPublicationAction.confirm, true):
            return _confirm(source, records, token, record);
          case (ThreadPublicationAction.cancel || ThreadPublicationAction.source, true):
            final proof = await findings.publicationEvidence(session.id, summary, turn);
            if (proof == null) return _reply(source, _unavailable);
            if (click.action == ThreadPublicationAction.cancel) {
              if (!_current(records, record) || await writer()!.graph.publishedFact(_witness(token, record)) != null) {
                return;
              }
              final retired = {...record, 'cancelled': true};
              if (await findings.storePublicationControl(session.id, turn, proof, token, retired)) {
                await _reply(source, 'Publication cancelled. Nothing was published.', scope: proof.scope);
              }
              return;
            }
            final original = await findings.openSource(session.id, summary, proof.supportingSourceId, provenance: turn);
            if (original == null) return _reply(source, _unavailable);
            final excerpt = original.excerpt(SessionFindings.excerptOffset(original));
            await _reply(
              source,
              '${original.senderDisplayName ?? original.senderId ?? 'Assistant'}\n${excerpt['text']}',
              scope: proof.scope,
            );
          default:
            return;
        }
      });
    } catch (error) {
      _log.fine('Publication action unavailable (${error.runtimeType})');
    }
  }

  Future<void> _preview(_Source source, String summary, String senderName, {Map<String, dynamic>? edits}) async {
    final (:session, :turn, :channel) = source;
    final add = writer();
    if (add == null || !canOffer(session, channel, turn)) return _reply(source, _unavailable);
    final proof = await findings.publicationEvidence(session.id, summary, turn, fresh: true);
    if (proof == null) return _reply(source, _expired);
    final caller = _caller(source);
    if (await add.tool.writeRefusal(caller) != null) return _reply(source, _unavailable);
    final draft = edits == null ? proof.draft : {...edits, 'sources': proof.draft['sources']};
    final destination = draft['destination'] ?? 'graph';
    if (edits != null) draft.remove('destination');
    final entity =
        edits != null &&
            (edits.containsKey('sources') ||
                const SchemaValidator().validate(draft, threadPublicationDraftSchema).isNotEmpty)
        ? null
        : _fact(draft, [...proof.originalIds, session.id, summary]);
    // The old confirmation expires as soon as a replacement is prepared. It must not
    // become actionable again just because delivery failed or returned no usable post ID.
    final control = _uuid.v4();
    final retired = await findings.storePublicationControl(session.id, turn, proof, control, {
      'summary': summary,
      'sender_name': senderName,
      'fact': const {},
      'cancelled': true,
      'sender': turn.senderId,
    });
    if (!retired) return;
    if (destination != 'graph' || entity == null) {
      final refusal = destination == 'wiki'
          ? 'Wiki publication is unavailable here. Choose Review publication in the original handoff to prepare a separate graph preview.'
          : _invalidFields;
      await _reply(source, refusal, scope: proof.scope);
      return;
    }
    final base = await add.graph.publicationBase(entity['entity'] as String, entity['predicate'] as String);
    final labels = (entity['domains'] as List<String>).join(', ');
    final audience = (entity['domains'] as List<String>).contains(DomainLabels.publicLabel)
        ? 'All authorized knowledge readers'
        : 'Unfiltered readers and authorized readers with at least one of these domains';
    final senderIdentity = '$senderName (${turn.senderId})';
    final visibleSender = (redactor?.redact(senderIdentity) ?? senderIdentity).replaceAll(_lineBoundaries, ' ');
    final text = [
      'Review publication',
      'Confirming sender: $visibleSender',
      'Destination: knowledge graph',
      'Domains: $labels',
      'Who can read: $audience',
      'Entity: ${_displayField(entity['entity'] as String)}',
      'Predicate: ${_displayField(entity['predicate'] as String)}',
      'Value: ${_displayField(entity['value'] as String)}',
      'Effective from: ${entity['valid_from']}',
      if (entity['valid_to'] != null) 'Effective through: ${entity['valid_to']}',
      'Source: ${entity['source']}',
      'Publish only these fields. Supporting originals stay in this conversation.',
      'To change fields, request /publication-preview $summary with the replacement fields.',
    ].join('\n');
    final delivered = await _postControl(
      source,
      proof,
      text,
      {'summary': summary, 'sender_name': senderName, 'fact': entity, 'base': base},
      [ThreadPublicationAction.source, ThreadPublicationAction.cancel, ThreadPublicationAction.confirm],
      token: control,
    );
    if (!delivered) {
      await _reply(source, 'Publication preview unavailable. Request a fresh review.', scope: proof.scope);
    }
  }

  Future<void> _confirm(_Source source, Map<String, dynamic> records, String token, Map<String, dynamic> record) async {
    final (:session, :turn, channel: _) = source;
    final add = writer()!;
    final scope = record['scope'] as String;
    final witness = _witness(token, record);
    final fact = record['fact'] as Map<String, dynamic>;
    if (fact.isEmpty) return;
    int? factId;
    try {
      factId = await add.graph.publishedFact(witness);
      if (factId == null) {
        if (!_current(records, record)) return await _reply(source, _expired, scope: scope);
        Future<bool> live() async =>
            _allowed(source, scope) &&
            (await findings.publicationEvidence(session.id, record['summary'] as String, turn, fresh: true))?.scope ==
                scope;
        factId = await TurnCompletion.withSettlement(
          findings.messages,
          session.id,
          () => add.graph.publish(
            entity: fact['entity'] as String,
            predicate: fact['predicate'] as String,
            base: record['base'] as String,
            witness: witness,
            stillAllowed: live,
            write: () async => (await add.tool.writeFact(fact, _caller(source))).$1,
          ),
        );
      }
    } catch (error) {
      _log.fine('Publication settlement unavailable (${error.runtimeType})');
      return _reply(source, 'Publication outcome unavailable. Repeat the same confirmation to check it.', scope: scope);
    }
    final visible = await findings.publicationControls(session.id, turn);
    if (!visible.containsKey(token)) return;
    final text = factId == null
        ? 'Publication could not proceed. Check the original decision and destination, then request a fresh preview.'
        : 'Published graph fact #$factId to ${(fact['domains'] as List).join(', ')}.';
    await _reply(source, text, scope: scope);
  }

  bool _current(Map<String, dynamic> controls, Map<String, dynamic> record) =>
      record['cancelled'] != true &&
      identical(
        controls.values.where((row) => row['sender'] == record['sender'] && row['fact'] != null).lastOrNull,
        record,
      );

  bool _allowed(_Source source, String scope) =>
      canOffer(source.session, source.channel, source.turn) && currentScope(source.session, source.turn) == scope;

  Future<bool> _postControl(
    _Source source,
    PublicationEvidence evidence,
    String text,
    Map<String, dynamic> fields,
    List<ThreadPublicationAction> actions, {
    String? token,
  }) async {
    final (:session, :turn, :channel) = source;
    bool canDeliver() => _allowed(source, evidence.scope);
    if (!canDeliver()) return false;
    final postControls = switch (channel) {
      SlackChannel() => channel.postPublicationControls,
      GoogleChatChannel() => channel.postPublicationControls,
      _ => null,
    };
    if (postControls == null) return false;
    token ??= _uuid.v4();
    final post = await postControls(
      recipient: turn.recipientId!,
      thread: _nativeThread(session)!,
      text: text,
      lookup: '${session.id}:$token',
      actions: actions,
      canDeliver: canDeliver,
    );
    return post != null &&
        await findings.storePublicationControl(session.id, turn, evidence, token, {
          ...fields,
          'post': post,
          'sender': turn.senderId,
          'scope': evidence.scope,
          'thread': turn.threadId,
        });
  }

  Future<void> _reply(_Source source, String text, {String? scope}) async {
    final (:session, :turn, :channel) = source;
    final ref = turn.admittingRow!;
    bool allowed() => scope == null ? currentScope(session, turn) != null : _allowed(source, scope);
    if (!allowed()) return;
    final replyPrivately = switch (channel) {
      SlackChannel() => channel.replyPrivately,
      GoogleChatChannel() => channel.replyPrivately,
      _ => null,
    };
    if (replyPrivately == null) return;
    final redacted = redactor?.redact(text) ?? text;
    final safe = sourceLinks?.filter(redacted, ref) ?? redacted;
    final message = ChannelMessage(
      senderJid: turn.senderId!,
      channelType: channel.type,
      groupJid: ref.kind == AllowlistKind.group ? turn.recipientId : null,
      text: '',
      metadata: {'spaceName': turn.recipientId, threadIdMetadataKey: ?_nativeThread(session)},
    );
    await replyPrivately(message, safe, canDeliver: allowed);
  }

  static String? _nativeThread(Session session) => SessionKey.parse(session.channelKey!).channelThreadId;

  // Keep free text from resembling another field label while preserving the approved value.
  static String _displayField(String value) => !_lineBoundaries.hasMatch(value)
      ? value
      : jsonEncode(value)
            .replaceAll('\u0085', r'\u0085')
            .replaceAll('\u2028', r'\u2028')
            .replaceAll('\u2029', r'\u2029');

  static String _witness(String token, Map<String, dynamic> record) =>
      sha256.convert(utf8.encode(jsonEncode([token, record]))).toString();

  static McpCallerContext _caller(_Source source) => McpCallerContext(
    authorityId: source.turn.admittingRow!.id,
    sourceEvent: 'thread-publication',
    sessionId: source.session.id,
    turn: source.turn,
  );

  Map<String, dynamic>? _fact(Map<String, dynamic> draft, Iterable<String> originalIds) {
    bool safe(String value) =>
        value.trim().isNotEmpty &&
        value.length <= 1600 &&
        !value.contains('/session-source') &&
        !originalIds.any(value.contains) &&
        (sourceLinks?.filter(value, null) ?? value) == value &&
        (redactor?.redact(value) ?? value) == value;
    try {
      final entity = normalizeKnowledgeEntity(draft['entity'] as String);
      final predicate = (draft['predicate'] as String).trim();
      final value = (draft['value'] as String).trim();
      final domains = DomainLabels.parse(draft['domains'], field: 'domains');
      final from = tryParseIsoInstant(draft['valid_from'] as String);
      final toText = draft['valid_to'] as String?;
      final to = toText == null ? null : tryParseIsoInstant(toText);
      if (![entity, predicate, value, ...domains.values].every(safe) ||
          domains.values.isEmpty ||
          from == null ||
          (toText != null && (to == null || to.isBefore(from)))) {
        return null;
      }
      return {
        'entity': entity,
        'predicate': predicate,
        'value': value,
        'domains': domains.values,
        'valid_from': from.toUtc().toIso8601String(),
        'valid_to': ?to?.toUtc().toIso8601String(),
        'source': 'Confirmed in the originating thread',
      };
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    }
  }
}
