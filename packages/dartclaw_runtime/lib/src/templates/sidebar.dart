import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import '../runs/run_status_bucket.dart';
import 'helpers.dart';
import 'loader.dart';
import 'runs.dart' show runsHref;

/// Navigation item for sidebar system links.
typedef NavItem = ({String label, String href, bool active, String navGroup, String? icon});

/// Session entry for sidebar rendering, carrying type info.
typedef SidebarSession = ({String id, String title, SessionType type, String provider});

/// Partitioned session data for sidebar rendering.
///
/// [waitingCount] is the Work group's Waiting on you count; `0` hides it.
typedef SidebarData = ({
  SidebarSession? main,
  List<SidebarSession> dmChannels,
  List<SidebarSession> groupChannels,
  List<SidebarSession> activeEntries,
  List<SidebarSession> archivedEntries,
  int waitingCount,
  bool showChannels,
  bool tasksEnabled,
  String? activeSessionId,
});

/// Sidebar with typed session sections.
///
/// - [mainSession]: pinned at top (always present after startup)
/// - [dmChannels]: DM channel sessions
/// - [groupChannels]: group channel sessions
/// - [activeEntries]: user sessions (pre-sorted by updatedAt desc)
/// - [archivedEntries]: archived sessions (pre-sorted by updatedAt desc)
/// - [navItems]: the registered pages; `work` items render in the Work group, `system` items in the System menu,
///   any other group under Extensions
/// - [waitingCount]: the Work group's Waiting on you count
/// - [waitingActive]: marks Waiting on you, rather than Runs, as the current entry
/// - [navOnly]: omits the conversation list and its controls, for a rail rendered without the session store
///
/// All session links carry HTMX SPA navigation attributes for partial page swap.
/// All dynamic values are auto-escaped by Trellis (`tl:text`, `tl:attr`).
String sidebarTemplate({
  SidebarData? sidebarData,
  SidebarSession? mainSession,
  List<SidebarSession> dmChannels = const [],
  List<SidebarSession> groupChannels = const [],
  List<SidebarSession> activeEntries = const [],
  List<SidebarSession> archivedEntries = const [],
  int waitingCount = 0,
  bool showChannels = true,
  bool tasksEnabled = false,
  String? activeSessionId,
  List<NavItem> navItems = const [],
  bool waitingActive = false,
  bool navOnly = false,
  String appName = 'DartClaw',
}) {
  final resolvedMainSession = sidebarData?.main ?? mainSession;
  final resolvedDmChannels = sidebarData?.dmChannels ?? dmChannels;
  final resolvedGroupChannels = sidebarData?.groupChannels ?? groupChannels;
  final resolvedActiveEntries = sidebarData?.activeEntries ?? activeEntries;
  final resolvedArchivedEntries = sidebarData?.archivedEntries ?? archivedEntries;
  final resolvedWaitingCount = sidebarData?.waitingCount ?? waitingCount;
  final resolvedShowChannels = sidebarData?.showChannels ?? showChannels;
  final resolvedTasksEnabled = sidebarData?.tasksEnabled ?? tasksEnabled;
  final resolvedActiveSessionId = sidebarData?.activeSessionId ?? activeSessionId;
  final systemNavItems = navItems.where((item) => item.navGroup == 'system').toList();
  final extensionNavItems = navItems.where((item) => item.navGroup != 'system' && item.navGroup != 'work').toList();

  // A badge repeated on every row carries no discriminating information, so the
  // rail renders provider badges only where the visible rows actually disagree.
  final visibleProviders = <String>{
    if (resolvedMainSession != null) resolvedMainSession.provider,
    ...resolvedDmChannels.map((s) => s.provider),
    ...resolvedGroupChannels.map((s) => s.provider),
    ...resolvedActiveEntries.map((s) => s.provider),
    ...resolvedArchivedEntries.map((s) => s.provider),
  }..removeWhere((provider) => provider.trim().isEmpty);
  final providersAreUniform = visibleProviders.length < 2;
  bool showProvider(String provider) => !providersAreUniform && provider.trim().isNotEmpty;

  Map<String, Object?> mapChannel(SidebarSession ch) {
    final trimmed = ch.title.trim();
    return {
      'id': ch.id,
      'title': trimmed.isEmpty ? 'Channel' : trimmed,
      'href': '/sessions/${ch.id}',
      'active': ch.id == resolvedActiveSessionId,
      'provider': ch.provider,
      'providerLabel': ProviderIdentity.displayName(ch.provider),
      'showProvider': showProvider(ch.provider),
    };
  }

  final dmList = resolvedDmChannels.map(mapChannel).toList();
  final groupList = resolvedGroupChannels.map(mapChannel).toList();

  // Build active entries list (user sessions only — all get delete button).
  final activeList = resolvedActiveEntries.map((entry) {
    final isActive = entry.id == resolvedActiveSessionId;
    return {
      'id': entry.id,
      'href': '/sessions/${entry.id}',
      'active': isActive,
      'extraClass': isActive ? 'row--selected' : '',
      'title': displayChatTitle(entry.title),
      'provider': entry.provider,
      'providerLabel': ProviderIdentity.displayName(entry.provider),
      'showProvider': showProvider(entry.provider),
    };
  }).toList();

  // Build archived entries list.
  final archiveList = resolvedArchivedEntries.map((entry) {
    final trimmed = entry.title.trim();
    final isActive = entry.id == resolvedActiveSessionId;
    return {
      'id': entry.id,
      'href': '/sessions/${entry.id}',
      'active': isActive,
      'extraClass': isActive ? 'active' : '',
      'title': trimmed.isEmpty ? 'Archived session' : trimmed,
      'provider': entry.provider,
      'providerLabel': ProviderIdentity.displayName(entry.provider),
      'showProvider': showProvider(entry.provider),
    };
  }).toList();

  final archiveContainsActive =
      resolvedActiveSessionId != null && resolvedArchivedEntries.any((e) => e.id == resolvedActiveSessionId);
  final activeSystemItem = systemNavItems.where((item) => item.active).firstOrNull;
  final systemMenuLabel = activeSystemItem == null ? 'System' : 'System · ${activeSystemItem.label}';

  final aside = templateLoader.trellis.renderFragment(
    templateLoader.source('sidebar'),
    fragment: 'sidebar',
    context: {
      'appName': appName,
      'mainSession': resolvedMainSession != null,
      'mainHref': resolvedMainSession != null ? '/sessions/${resolvedMainSession.id}' : '',
      'mainActive': resolvedMainSession != null && resolvedMainSession.id == resolvedActiveSessionId,
      'mainProvider': resolvedMainSession?.provider,
      'mainProviderLabel': resolvedMainSession != null
          ? ProviderIdentity.displayName(resolvedMainSession.provider)
          : null,
      'mainShowProvider': resolvedMainSession != null && showProvider(resolvedMainSession.provider),
      'workNavHtml': workNavFragment(
        navItems: navItems,
        waitingCount: resolvedWaitingCount,
        waitingActive: waitingActive,
      ),
      'tasksEnabledAttr': resolvedTasksEnabled ? 'true' : null,
      'providerBadgeAttr': providersAreUniform ? 'hidden' : null,
      'navOnly': navOnly,
      'showChannels': resolvedShowChannels,
      'noChannels': resolvedDmChannels.isEmpty && resolvedGroupChannels.isEmpty,
      'noDmChannels': resolvedDmChannels.isEmpty,
      'hasGroupChannels': resolvedGroupChannels.isNotEmpty,
      'showDmLabel': resolvedGroupChannels.isNotEmpty && resolvedDmChannels.isNotEmpty,
      'dmChannels': dmList,
      'groupChannels': groupList,
      // `hidden` is a boolean attribute, so it has to be absent (null) to show
      // the empty state and present (any value) to hide it.
      'anyActiveEntriesAttr': activeList.isEmpty ? null : 'hidden',
      // The scope selector heads the conversation list on its own; a "Chats"
      // label earns its place only once another section sits above it.
      'hasRailSections': resolvedMainSession != null || resolvedShowChannels,
      'activeEntries': activeList,
      'hasArchivedEntries': resolvedArchivedEntries.isNotEmpty,
      'archivedEntries': archiveList,
      'archivedCount': resolvedArchivedEntries.length,
      'archiveContainsActive': archiveContainsActive,
      'hasNav': navItems.isNotEmpty,
      'showSystemNav': systemNavItems.isNotEmpty,
      'showExtensionNav': extensionNavItems.isNotEmpty,
      'systemMenuLabel': systemMenuLabel,
      'systemNavItems': systemNavItems.map(_navEntry).toList(),
      'extensionNavItems': extensionNavItems.map(_navEntry).toList(),
    },
  );
  // Both must be siblings of <aside class="sidebar">: the rail clips, so a
  // handle straddling its border would be cut in half, and the scrim is shown by
  // `.sidebar.open ~ .sidebar-scrim`. Appending here covers all render paths
  // (direct string injection in web_routes.dart and tl:utext in HTML templates).
  // An <hr>, not a <div>: `.shell > div { display: contents }` (app.css) strips
  // the box off every div the shell holds, and a handle with no box has its
  // absolutely-positioned ::before resolve against .shell instead — a
  // full-height invisible overlay over the rail that swallows clicks and starts
  // a drag. <hr> is the separator element, so it keeps the semantics and is not
  // matched by that rule.
  return '$aside'
      '<hr class="sidebar-resize-handle" role="separator" aria-orientation="vertical" '
      'aria-label="Rail width" aria-valuemin="240" aria-valuemax="420" aria-valuenow="280" tabindex="0" '
      'title="Drag to resize &middot; double-click to reset &middot; arrow keys to nudge">'
      '<button class="sidebar-scrim" type="button" aria-label="Close sidebar" '
      'aria-hidden="true" tabindex="-1"></button>';
}

/// Builds the unified sidebar from [SidebarData] and system nav items.
///
/// Used by system/admin pages (Settings, Health, etc.) that show the
/// full sidebar with sessions but no active session highlighted.
String buildSidebar({
  required SidebarData sidebarData,
  required List<NavItem> navItems,
  bool waitingActive = false,
  bool navOnly = false,
  String appName = 'DartClaw',
}) {
  return sidebarTemplate(
    sidebarData: sidebarData,
    navItems: navItems,
    waitingActive: waitingActive,
    navOnly: navOnly,
    appName: appName,
  );
}

/// The rail's Work group, or an empty string when no `work` page is registered.
///
/// It holds the `work` pages in registration order, with the derived Waiting on you entry after the Runs and
/// Workflows entries, shown whenever Runs is. [waitingActive] moves the current marking from Runs to Waiting on you.
/// [outOfBand] marks the group for an `hx-swap-oob` ride-along on a runs-list fragment, so a filter change moves the
/// marking without a page load.
String workNavFragment({
  required List<NavItem> navItems,
  required int waitingCount,
  bool waitingActive = false,
  bool outOfBand = false,
}) {
  final workItems = navItems.where((item) => item.navGroup == 'work').toList();
  if (workItems.isEmpty) return '';
  final runsLink = runsHref();
  final entries = [
    for (final item in workItems)
      {..._navEntry(item, active: item.active && !(waitingActive && item.href == runsLink)), 'isWaiting': false},
  ];
  if (workItems.any((item) => item.href == runsLink)) {
    final builtInEnd = workItems.lastIndexWhere((item) => _builtInWorkHrefs.contains(item.href)) + 1;
    entries.insert(builtInEnd, {
      ..._navEntry((
        label: _waitingOnYouLabel,
        href: runsHref(status: RunStatusBucket.waitingOnYou),
        active: waitingActive,
        navGroup: 'work',
        icon: 'clock',
      )),
      'isWaiting': true,
    });
  }
  return templateLoader.trellis.renderFragment(
    templateLoader.source('sidebar'),
    fragment: 'workNav',
    context: {
      'workNavItems': entries,
      'waitingCount': '$waitingCount',
      'waitingCountHidden': waitingCount > 0 ? null : 'hidden',
      'outOfBand': outOfBand ? 'true' : null,
    },
  );
}

/// The label of the Work group's derived entry for the runs list filtered to waiting.
const _waitingOnYouLabel = 'Waiting on you';

/// The built-in Work pages, which the derived Waiting on you entry follows; pages registered later come after it.
const _builtInWorkHrefs = {'/runs', '/workflows'};

/// [active] overrides the item's own marking.
Map<String, Object?> _navEntry(NavItem item, {bool? active}) {
  final current = active ?? item.active;
  return {
    'label': item.label,
    'href': item.href,
    'active': current,
    'ariaCurrent': current ? 'page' : null,
    'icon': item.icon,
  };
}
