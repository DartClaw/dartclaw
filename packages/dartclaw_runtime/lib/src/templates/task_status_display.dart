/// How one task lifecycle status presents: the label the operator reads and the
/// canon `.status-dot--*` variant.
typedef TaskStatusPresentation = ({String label, String dot});

/// The one presentation table for task lifecycle status.
///
/// Task detail resolves through [taskStatusPresentation]. `unknown` is a real
/// entry, not a fallback branch:
/// an unrecognised, null, absent or empty status is reported as unknown rather
/// than silently presented as a draft.
const taskStatusPresentations = <String, TaskStatusPresentation>{
  'draft': (label: 'Draft', dot: 'idle'),
  'queued': (label: 'Queued', dot: 'attention'),
  'running': (label: 'Running', dot: 'live'),
  'interrupted': (label: 'Interrupted', dot: 'warning'),
  'review': (label: 'Review', dot: 'attention'),
  'accepted': (label: 'Accepted', dot: 'success'),
  'rejected': (label: 'Rejected', dot: 'error'),
  'cancelled': (label: 'Cancelled', dot: 'error'),
  'failed': (label: 'Failed', dot: 'error'),
  'unknown': (label: 'Unknown', dot: 'idle'),
};

/// Normalises any raw status value to a key of [taskStatusPresentations].
///
/// Null, an absent key, an empty string and an unrecognised name all resolve to
/// `unknown`.
String taskStatusKey(Object? status) {
  final name = status?.toString();
  if (name == null || name.isEmpty) return 'unknown';
  return taskStatusPresentations.containsKey(name) ? name : 'unknown';
}

/// The presentation for any raw status value. Never null.
TaskStatusPresentation taskStatusPresentation(Object? status) => taskStatusPresentations[taskStatusKey(status)]!;
