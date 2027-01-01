part of 'conversation_service.dart';

extension _ConversationServiceBranching on ConversationService {
  Future<EffectiveConversationContext> _branchDestinationContext(
    Session source,
    ConversationState state,
    ConversationSubmissionClaim? claim,
    ConversationBranchLink? branch,
  ) async {
    if (branch != null && await sessions.getSession(branch.destinationSessionId) != null) {
      final destination = await sessions.getConversationState(branch.destinationSessionId);
      final retained = destination.nextContext;
      if (retained != null) {
        await _revalidateContext(retained);
        return retained;
      }
    }
    final resolved = _resolveBranchDestination(source);
    final context = claim?.admittedContext ?? state.currentContext ?? state.nextContext;
    return _validatedContext(
      projectId: context?.projectId,
      directory: context?.directory ?? ownerWorkspaceDir,
      provider: resolved.provider,
      model: context?.provider == resolved.provider ? context?.model : null,
      effort: context?.provider == resolved.provider ? context?.effort : null,
    );
  }

  ResolvedConversationDestination _resolveBranchDestination(Session source) {
    try {
      return turns.resolveConversationDestination(source);
    } catch (_) {
      throw const ConversationMutationException(
        409,
        'BRANCH_DESTINATION_UNAVAILABLE',
        'The configured destination is no longer available. Create a new conversation to use the current workspace.',
      );
    }
  }

  Future<Map<String, Object?>> _commitBranch(
    Session source,
    ConversationState state,
    ConversationBranchLink branch,
    EffectiveConversationContext context,
    List<AdmittedExchange> prefix,
    Message original,
    ConversationSubmissionClaim? sourceClaim,
    List<Map<String, dynamic>> references,
    String? text,
  ) async {
    final resolved = _resolveBranchDestination(source);
    final id = branch.destinationSessionId;
    final destination = Session(
      id: id,
      type: SessionType.user,
      retention: source.retention,
      provider: resolved.provider,
      securityProfile: resolved.securityProfile,
      executionMode: resolved.executionMode,
      workspace: resolved.workspace,
      createdAt: branch.createdAt,
      updatedAt: branch.createdAt,
    );
    final copies = [
      for (final pair in prefix) ...[pair.request, pair.answer],
    ];
    final files = {
      for (final pair in prefix)
        for (final ref in originalAttachments(pair.request)) ref.id,
    };
    var child = ConversationState().stageContext(context);
    String? wire;
    ConversationSubmissionClaim? edited;
    if (branch.kind == ConversationBranchKind.edit) {
      final manifests = sourceClaim?.attachments ?? originalAttachments(original);
      files.addAll(manifests.map((a) => a.id));
      final revision = '${branch.mutationId}-edit';
      edited = _claim(
        submissionId: branch.mutationId,
        revisionId: revision,
        messageId: branch.destinationMessageId,
        message: text!,
        queued: false,
        payloadDigest: _payloadDigest(
          revisionId: revision,
          message: text,
          attachments: manifests,
          references: references,
        ),
        references: references,
        manifests: manifests,
        admittedContext: context,
        now: branch.createdAt,
        commitState: SubmissionCommitState.committed,
      );
      wire = jsonEncode(await _metadataFor(source.id, edited));
      child = child.put(edited);
    }
    final link = branch.copyWith(
      destinationMessageId: edited?.messageId ?? copies.last.id,
      destinationAttemptId: edited?.attemptId,
      creationPending: false,
      completed: true,
    );
    await messages.conversations!.branch(
      destination: destination,
      link: link,
      source: state,
      child: child,
      copies: copies,
      files: files,
      editedMetadata: wire,
    );
    _broadcast(source.id, state.putBranch(link).revision);
    if (edited != null) await mutations.run(id, () => _dispatch(id, child.putBranch(link), edited!, replayed: false));
    return link.toJson();
  }

  Future<void> _ensureBranchDestination(Session sourceSession, String id) async {
    if (await sessions.getSession(id) != null) return;
    final resolved = _resolveBranchDestination(sourceSession);
    await sessions.createSessionWithIdentity(
      id: id,
      retention: sourceSession.retention,
      provider: resolved.provider,
      securityProfile: resolved.securityProfile,
      executionMode: resolved.executionMode,
      workspace: resolved.workspace,
    );
  }

  Future<Map<String, Object?>> _continueBranchLocked({
    required EffectiveConversationContext destinationContext,
    required Session sourceSession,
    required ConversationState sourceState,
    required Message sourceMessage,
    required ConversationSubmissionClaim? sourceClaim,
    required List<Map<String, dynamic>> editedReferences,
    required List<AdmittedExchange> prefix,
    required String? editedMessage,
    required ConversationBranchLink branch,
  }) async {
    final destination = requireSession(await sessions.getSession(branch.destinationSessionId), writable: true);
    final destinationStateBeforeCopy = await sessions.getConversationState(destination.id);
    // A branch reserves a new session. Any later lifetime belongs to a cleared chat.
    if (destinationStateBeforeCopy.clearing || destinationStateBeforeCopy.lifetime != 0) {
      throw const ConversationMutationException(
        409,
        'STALE_CONVERSATION_LIFETIME',
        'The branch destination was cleared. Start a new branch.',
      );
    }
    if (destinationStateBeforeCopy.nextContext == null) {
      await _persistSnapshot(destination.id, destinationStateBeforeCopy.stageContext(destinationContext));
    }
    await branchFailpoint?.call('branch_destination', branch);
    final editedAttachments = branch.kind == ConversationBranchKind.edit
        ? sourceClaim?.attachments ?? originalAttachments(sourceMessage)
        : const <ConversationAttachmentManifest>[];
    final existing = branch.kind == ConversationBranchKind.edit
        ? destinationStateBeforeCopy.findSubmission(branch.mutationId)
        : null;
    // An admitted edit already owns its files and follows a completed prefix copy.
    if (existing == null) {
      final manifests = <String, ConversationAttachmentManifest>{
        for (final exchange in prefix)
          for (final attachment in originalAttachments(exchange.request)) attachment.id: attachment,
        for (final attachment in editedAttachments) attachment.id: attachment,
      };
      await _copyAcceptedAttachments(sourceSession.id, destination.id, manifests.values.toList(growable: false));
      for (final exchange in prefix) {
        for (final message in [exchange.request, exchange.answer]) {
          await messages.insertMessageWithIdentity(
            sessionId: destination.id,
            expectedLifetime: destinationStateBeforeCopy.lifetime,
            messageId: message.id,
            role: message.role,
            content: message.content,
            metadata: message.metadata,
            createdAt: message.createdAt,
          );
        }
      }
      await branchFailpoint?.call('branch_history_copied', branch);
    }
    late final String destinationMessageId;
    String? destinationAttemptId;
    if (branch.kind == ConversationBranchKind.edit) {
      if (existing != null) {
        destinationMessageId = existing.messageId;
        destinationAttemptId = existing.attemptId;
      } else {
        final admission = await _submitLocked(
          sessionId: destination.id,
          submissionId: branch.mutationId,
          revisionId: '${branch.mutationId}-edit',
          message: editedMessage!,
          attachments: editedAttachments.map((attachment) => {'id': attachment.id}).toList(growable: false),
          references: editedReferences,
        );
        destinationMessageId = admission.submission.messageId;
        destinationAttemptId = admission.submission.attemptId;
        await branchFailpoint?.call('branch_edit_admitted', branch);
      }
    } else {
      destinationMessageId = prefix.last.answer.id;
    }
    final link = branch.copyWith(
      destinationMessageId: destinationMessageId,
      destinationAttemptId: destinationAttemptId,
      completed: true,
    );
    var destinationState = await sessions.getConversationState(destination.id);
    destinationState = destinationState.putBranch(link);
    await _persistSnapshot(destination.id, destinationState);
    await branchFailpoint?.call('branch_destination_linked', link);
    sourceState = sourceState.putBranch(link);
    await _persistSnapshot(sourceSession.id, sourceState);
    return link.toJson();
  }

  Future<void> _copyAcceptedAttachments(
    String sourceSessionId,
    String destinationSessionId,
    List<ConversationAttachmentManifest> attachments,
  ) async {
    if (attachments.isEmpty) return;
    if (messages.conversations?.attachments case final store?
        when (await sessions.getSession(sourceSessionId))?.retention.isDurable == true) {
      for (final ref in attachments) {
        await store.metadata(sourceSessionId, ref.id);
      }
      await store.share(sourceSessionId, destinationSessionId, attachments.map((item) => item.id));
      return;
    }
    if (!await _usesDurableFiles(sourceSessionId)) {
      final copier = processAttachmentCopier;
      if (copier == null) throw StateError('Process attachment copier is unavailable');
      copier(sourceSessionId, destinationSessionId, [for (final attachment in attachments) attachment.id]);
      return;
    }
    final destination = Directory(p.join(messages.baseDir, destinationSessionId, 'attachments'));
    await destination.create(recursive: true);
    for (final attachment in attachments) {
      final source = p.join(messages.baseDir, sourceSessionId, 'attachments');
      await File(p.join(source, '${attachment.id}.data')).copy(p.join(destination.path, '${attachment.id}.data'));
      final metadata = jsonDecode(await File(p.join(source, '${attachment.id}.json')).readAsString());
      if (metadata is! Map<String, dynamic>) throw StateError('Attachment metadata is invalid');
      metadata['state'] = 'ready';
      metadata.remove('owner');
      metadata.remove('submissionId');
      await atomicWriteJson(File(p.join(destination.path, '${attachment.id}.json')), metadata);
    }
  }
}

List<Map<String, dynamic>> _originalReferences(Message request) => [
  if (originalMetadata(request)?['references'] case final List<Object?> references)
    ...references.whereType<Map<String, dynamic>>(),
];
