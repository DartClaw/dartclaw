import 'channel_type.dart';

/// Native controls on a conversation handoff or a publication preview.
enum ThreadPublicationAction {
  /// Opens a preview from the issuing handoff.
  review('Review publication'),

  /// Reopens one exact original under the same channel Reader.
  source('Open supporting message'),

  /// Retires an uncommitted preview.
  cancel('Cancel'),

  /// Confirms one preview.
  confirm('Publish');

  new(this.label);

  /// Native button text.
  final String label;

  /// Stable function reported by each adapter.
  String get id => 'thread_publication_$name';

  /// The action named by a verified native event.
  static ThreadPublicationAction? parse(Object? id) => values.where((action) => action.id == id).firstOrNull;
}

/// Route and actor come from the verified platform event. The lookup comes from the control.
typedef ThreadPublicationClick = ({
  ThreadPublicationAction action,
  String lookup,
  ChannelType channel,
  String sender,
  String recipient,
  String thread,
  String post,
});

/// Processes a verified platform click with no caller-supplied route.
typedef ThreadPublicationHandler = Future<void> Function(ThreadPublicationClick click);
