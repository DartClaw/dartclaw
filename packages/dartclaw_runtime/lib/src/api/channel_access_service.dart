import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_signal/dartclaw_signal.dart';
import 'package:dartclaw_slack/dartclaw_slack.dart';
import 'package:dartclaw_whatsapp/dartclaw_whatsapp.dart';

import '../restart_service.dart';
import '../runtime/channel_development_admission.dart';
import 'allowlist_validator.dart';

sealed class ChannelAccessResult {
  const new();
}

final class ChannelAccessApplied extends ChannelAccessResult {
  final Map<String, Object?> body;

  const new(this.body);
}

final class ChannelAccessRefused extends ChannelAccessResult {
  final int status;
  final String code;
  final String message;

  const new(this.status, this.code, this.message);
}

final class ChannelAccessService {
  new({
    required this.writer,
    required this.dataDir,
    this.whatsAppChannel,
    this.signalChannel,
    this.googleChatChannel,
    this.slackChannel,
    this.eventBus,
    this.channelManager,
  });

  final ConfigWriter writer;
  final String dataDir;
  final WhatsAppChannel? whatsAppChannel;
  final SignalChannel? signalChannel;
  final GoogleChatChannel? googleChatChannel;
  final SlackChannel? slackChannel;
  final EventBus? eventBus;
  final ChannelManager? channelManager;

  DmAccessController? controllerFor(String type) => switch (type) {
    'whatsapp' => whatsAppChannel?.dmAccess,
    'signal' => signalChannel?.dmAccess,
    'google_chat' => googleChatChannel?.dmAccess,
    'slack' => slackChannel?.dmAccess,
    _ => null,
  };

  bool supportsGroupAccess(String type) => switch (type) {
    'whatsapp' => whatsAppChannel != null,
    'signal' => signalChannel != null,
    'google_chat' => true,
    'slack' => slackChannel != null,
    _ => false,
  };

  /// The id a stored allowlist row answers to: the string itself, or a map
  /// row's `id`. Every read the API and the settings page answer is this
  /// projection; the stored rows themselves are what a write carries.
  static String? _rowId(Object row) => switch (row) {
    final String id => id,
    final Map<Object?, Object?> map when map['id'] is String => map['id'] as String,
    _ => null,
  };

  static List<String> _idsOf(List<Object> rows) => [
    for (final row in rows)
      if (_rowId(row) case final String id) id,
  ];

  Future<ChannelAccessResult> readAllowlist(String type, String list) async {
    if (list == 'dm') {
      final controller = controllerFor(type);
      if (controller != null) return ChannelAccessApplied({'allowlist': controller.allowlist.toList()});
      if (type == 'google_chat') {
        return ChannelAccessApplied({'allowlist': _idsOf(await writer.readChannelAllowlist(type, 'dm_allowlist'))});
      }
      return ChannelAccessRefused(404, 'NOT_FOUND', 'Channel "$type" is not configured');
    }
    if (!supportsGroupAccess(type)) {
      return ChannelAccessRefused(404, 'NOT_FOUND', 'Channel "$type" is not configured');
    }
    return ChannelAccessApplied({'allowlist': _idsOf(await writer.readChannelAllowlist(type, 'group_allowlist'))});
  }

  Future<ChannelAccessResult> addAllowlist(String type, String list, Object? entryValue) =>
      _mutateAllowlist(type, list, entryValue, add: true);

  Future<ChannelAccessResult> removeAllowlist(String type, String list, Object? entryValue) =>
      _mutateAllowlist(type, list, entryValue, add: false);

  Future<ChannelAccessResult> _mutateAllowlist(
    String type,
    String list,
    Object? entryValue, {
    required bool add,
  }) async {
    final entry = entryValue;
    if (entry is! String || entry.isEmpty) {
      return const ChannelAccessRefused(400, 'INVALID_INPUT', '"entry" is required and must be a non-empty string');
    }
    final isDm = list == 'dm';
    final controller = isDm ? controllerFor(type) : null;
    if (isDm ? controller == null && type != 'google_chat' : !supportsGroupAccess(type)) {
      return ChannelAccessRefused(404, 'NOT_FOUND', 'Channel "$type" is not configured');
    }
    var stored = entry;
    if (add) {
      final validationError = isDm ? validateAllowlistEntry(type, entry) : validateGroupAllowlistEntry(type, entry);
      if (validationError != null) return ChannelAccessRefused(400, 'INVALID_INPUT', validationError);
      if (isDm) stored = canonicalAllowlistEntry(type, entry);
    }
    final key = isDm ? 'dm_allowlist' : 'group_allowlist';
    // The stored rows are the write's source for both lists: a DM controller's
    // id set never held a structured row, so writing it back would flatten
    // every binding. The controller still answers for an id it holds in memory
    // only (a Signal sealed-sender self-heal), as it did before.
    final rows = await writer.readChannelAllowlist(type, key);
    final contains = _idsOf(rows).contains(stored) || (controller?.allowlist.contains(stored) ?? false);
    final listLabel = isDm ? 'allowlist' : 'group allowlist';
    if (add == contains) {
      final message = add ? 'Entry "$entry" already in $listLabel' : 'Entry "$entry" not in $listLabel';
      return ChannelAccessRefused(add ? 409 : 404, add ? 'CONFLICT' : 'NOT_FOUND', message);
    }
    final updated = add ? [...rows, stored] : rows.where((row) => _rowId(row) != stored).toList();
    final failure = await _write(() => writer.writeChannelAllowlist(type, key, updated));
    if (failure != null) return failure;
    if (list == 'dm') {
      add ? controller?.addToAllowlist(stored) : controller?.removeFromAllowlist(stored);
      if (GroupConfigResolver.normalizeConfigKey(type) case final ChannelType channelType when !add) {
        channelManager?.revokeDmDevelopment(channelType, stored);
      }
    } else {
      final field = 'channels.$type.group_allowlist';
      if (GroupConfigResolver.normalizeConfigKey(type) case final ChannelType channelType when !add) {
        channelManager?.revokeGroup(channelType, stored);
      }
      writeRestartPending(dataDir, [field]);
      if (add) {
        eventBus?.fire(
          ConfigChangedEvent(
            changedKeys: [field],
            oldValues: {field: rows},
            newValues: {field: updated},
            requiresRestart: true,
            timestamp: DateTime.now(),
          ),
        );
      }
    }
    return ChannelAccessApplied({add ? 'added' : 'removed': true, 'allowlist': _idsOf(updated)});
  }

  ChannelAccessResult readPairings(String type) {
    final controller = controllerFor(type);
    if (controller == null) return ChannelAccessRefused(404, 'NOT_FOUND', 'Channel "$type" is not configured');
    final now = DateTime.now();
    final pending = controller.pendingPairings;
    return ChannelAccessApplied({
      'pending': [
        for (final pairing in pending)
          {
            'code': pairing.code,
            'senderId': pairing.jid,
            'displayName': pairing.displayName,
            'expiresAt': pairing.expiresAt.toUtc().toIso8601String(),
            'remainingSeconds': pairing.expiresAt.difference(now).inSeconds.clamp(0, 1 << 31),
          },
      ],
      'total': pending.length,
    });
  }

  /// Approves a pending sender. Only [development] `true` stores the grant; without it the
  /// result carries a `notice` naming what the contact still lacks.
  Future<ChannelAccessResult> confirmPairing(String type, Object? codeValue, {required Object? development}) async {
    final controller = controllerFor(type);
    if (controller == null) return ChannelAccessRefused(404, 'NOT_FOUND', 'Channel "$type" is not configured');
    final code = codeValue;
    if (code is! String || code.isEmpty) return const ChannelAccessRefused(400, 'INVALID_INPUT', '"code" is required');
    if (development is! bool?) {
      return const ChannelAccessRefused(400, 'INVALID_INPUT', '"development" must be a boolean');
    }
    final grant = development ?? false;
    final pairing = controller.pendingPairings.where((value) => value.code == code).firstOrNull;
    if (pairing == null) {
      return const ChannelAccessRefused(404, 'NOT_FOUND', 'Pairing code not found or expired');
    }
    final rows = await writer.readChannelAllowlist(type, 'dm_allowlist');
    final stored = _idsOf(rows).contains(pairing.jid);
    if (stored && grant) {
      return ChannelAccessRefused(
        409,
        'CONFLICT',
        '"${pairing.jid}" already has a row in channels.$type.dm_allowlist. Set development: true there and restart.',
      );
    }
    final updated = stored
        ? rows
        : [
            ...rows,
            if (grant) {'id': pairing.jid, 'development': true} else pairing.jid,
          ];
    final failure = await _write(() => writer.writeChannelAllowlist(type, 'dm_allowlist', updated));
    if (failure != null) return failure;
    if (!controller.confirmPairing(code)) {
      return const ChannelAccessRefused(404, 'NOT_FOUND', 'Pairing code not found or expired');
    }
    if (GroupConfigResolver.normalizeConfigKey(type) case final ChannelType channelType when grant) {
      channelManager?.grantDmDevelopment(channelType, pairing.jid);
    }
    return ChannelAccessApplied({
      'confirmed': true,
      'senderId': pairing.jid,
      'development': grant,
      if (!grant) 'notice': ChannelDevelopmentAdmission.approvedWithoutDevelopment,
    });
  }

  ChannelAccessResult rejectPairing(String type, Object? codeValue) {
    final controller = controllerFor(type);
    if (controller == null) return ChannelAccessRefused(404, 'NOT_FOUND', 'Channel "$type" is not configured');
    final code = codeValue;
    if (code is! String || code.isEmpty) return const ChannelAccessRefused(400, 'INVALID_INPUT', '"code" is required');
    if (!controller.rejectPairing(code)) return const ChannelAccessRefused(404, 'NOT_FOUND', 'Pairing code not found');
    return const ChannelAccessApplied({'rejected': true});
  }

  Future<ChannelAccessRefused?> _write(Future<void> Function() operation) async {
    try {
      await operation();
      return null;
    } on StateError catch (error) {
      return ChannelAccessRefused(500, 'BACKUP_FAILED', error.message);
    } on FileSystemException catch (error) {
      return ChannelAccessRefused(500, 'WRITE_FAILED', 'Config write failed: ${error.message}');
    }
  }
}
