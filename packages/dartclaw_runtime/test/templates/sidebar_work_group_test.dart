import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/templates/sidebar.dart';
import 'package:dartclaw_runtime/src/web/system_pages.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../test_utils.dart';

/// The rail's Work group: where it sits, what it holds and in which order, its one count, and that the System menu
/// and the rail keep none of the work views it replaced.
void main() {
  setUpAll(() async => initTemplates(await resolveTemplatesDir()));
  tearDownAll(resetTemplates);

  List<NavItem> registeredNav({
    bool showTasks = true,
    bool showWorkflows = true,
    String activePage = '',
    void Function(PageRegistry registry)? extend,
  }) {
    final registry = PageRegistry();
    registerSystemDashboardPages(registry, showTasks: showTasks, hasTaskService: true, showWorkflows: showWorkflows);
    extend?.call(registry);
    return registry.navItems(activePage: activePage);
  }

  String rail(List<NavItem> navItems, {int waitingCount = 3, bool waitingActive = false}) =>
      buildSidebar(sidebarData: _sidebarData(waitingCount), navItems: navItems, waitingActive: waitingActive);

  test('S01 the Work group sits between Search and the project scope, outside the scrolling list', () {
    final html = rail(registeredNav());

    final search = html.indexOf('class="rail-search"');
    final work = html.indexOf('<nav id="sidebar-work-nav"');
    final scope = html.indexOf('rail-scope-row');
    expect(work, greaterThan(search));
    expect(work, lessThan(scope));
    expect(work, lessThan(html.indexOf('<div class="session-list">')));
    expect(_workNav(html), contains('<div class="sidebar-section-label">Work</div>'));
  });

  test('S01 it holds Runs, Workflows and Waiting on you with the count, in that order', () {
    final entries = _entries(_workNav(rail(registeredNav())));

    expect(entries.map((entry) => (entry.label, entry.href, entry.icon)), [
      ('Runs', '/runs', 'tasks'),
      ('Workflows', '/workflows', 'workflows'),
      ('Waiting on you', '/runs?status=waiting', 'clock'),
    ]);
    expect(entries.last.badge, (text: '3', hidden: false));
    expect(entries.where((entry) => entry.badge != null), hasLength(1));
  });

  test('S01 the System menu holds the System pages alone, the rail one count, and no live work section', () {
    final html = rail(registeredNav());
    final start = html.indexOf('<nav class="sidebar-system-panel"');
    final system = html.substring(start, html.indexOf('</nav>', start));

    expect(RegExp(r'>([^<>]+)</a>').allMatches(system).map((m) => m.group(1)).toList(), [
      'Health',
      'Settings',
      'Memory',
      'Knowledge',
      'Scheduling',
    ]);
    // One count in the whole rail, the Work group's; every labelled rail section, so no live work section is left.
    expect(RegExp('class="nav-badge"').allMatches(html), hasLength(1));
    expect(_workNav(html), contains('class="nav-badge"'));
    expect(RegExp(r'class="sidebar-section-label"[^>]*>([^<]*)<').allMatches(html).map((m) => m.group(1)).toList(), [
      'Work',
      'Drafts on this device',
      'Projects',
    ]);
  });

  test('S02 at 0 the Waiting on you entry stays, with its count hidden', () {
    final entries = _entries(_workNav(rail(registeredNav(), waitingCount: 0)));

    expect(entries.map((entry) => entry.label), ['Runs', 'Workflows', 'Waiting on you']);
    expect(entries.last.badge?.hidden, isTrue);
  });

  test('S03 each flag set yields its entries, and no Work group at all with neither', () {
    List<String> labels(bool showTasks, bool showWorkflows) => [
      for (final entry in _entries(_workNav(rail(registeredNav(showTasks: showTasks, showWorkflows: showWorkflows)))))
        entry.label,
    ];

    expect(labels(false, true), ['Runs', 'Workflows', 'Waiting on you']);
    expect(labels(true, false), ['Runs', 'Waiting on you']);
    final neither = rail(registeredNav(showTasks: false, showWorkflows: false));
    expect(neither, isNot(contains('sidebar-work-nav')));
    expect(neither, contains('<details class="sidebar-system-menu">'));
  });

  test('S04 a page registered in the work group follows Waiting on you; another group renders under Extensions', () {
    final html = rail(
      registeredNav(
        extend: (registry) => registry
          ..register(_Page('/improvements', 'Improvements', 'work'))
          ..register(_Page('/reports', 'Reports', 'reports')),
      ),
    );

    expect(_entries(_workNav(html)).map((entry) => entry.label), [
      'Runs',
      'Workflows',
      'Waiting on you',
      'Improvements',
    ]);
    final extensions = html.substring(html.indexOf('aria-label="Extension navigation"'));
    expect(extensions, contains('>Reports</a>'));
    expect(extensions.substring(0, extensions.indexOf('</nav>')), isNot(contains('Improvements')));
  });

  test('S05 the current entry is marked once: Runs, or Waiting on you instead of it, or none on a System page', () {
    List<String> current(String html) => [
      for (final entry in _entries(_workNav(html)))
        if (entry.active) entry.label,
    ];

    expect(current(rail(registeredNav(activePage: 'Runs'))), ['Runs']);
    expect(current(rail(registeredNav(activePage: 'Runs'), waitingActive: true)), ['Waiting on you']);
    expect(current(rail(registeredNav(activePage: 'Workflows'))), ['Workflows']);
    final health = rail(registeredNav(activePage: 'Health'));
    expect(current(health), isEmpty);
    expect(health, contains('>System · Health</span>'));
  });

  test('the out-of-band Work group carries the same marking and count for a runs-list swap', () {
    final fragment = workNavFragment(
      navItems: registeredNav(activePage: 'Runs'),
      waitingCount: 2,
      waitingActive: true,
      outOfBand: true,
    );

    expect(fragment, startsWith('<nav id="sidebar-work-nav"'));
    expect(fragment, contains('hx-swap-oob="true"'));
    final entries = _entries(fragment);
    expect(
      [
        for (final entry in entries)
          if (entry.active) entry.label,
      ],
      ['Waiting on you'],
    );
    expect(entries.last.badge, (text: '2', hidden: false));
    expect(workNavFragment(navItems: const [], waitingCount: 2), isEmpty);
  });
}

typedef _Entry = ({String label, String href, String? icon, bool active, ({String text, bool hidden})? badge});

String _workNav(String html) {
  final start = html.indexOf('<nav id="sidebar-work-nav"');
  expect(start, isNot(-1), reason: 'the rail has no Work group');
  return html.substring(start, html.indexOf('</nav>', start) + '</nav>'.length);
}

List<_Entry> _entries(String workNav) => [
  for (final match in RegExp(r'<a ([^>]*)>([\s\S]*?)</a>').allMatches(workNav))
    (
      label: RegExp(r'class="sidebar-nav-label">([^<]*)<').firstMatch(match.group(2)!)!.group(1)!,
      href: _attr(match.group(1)!, 'href')!,
      icon: _attr(match.group(1)!, 'data-icon'),
      active: RegExp(r'class="[^"]*\bactive\b').hasMatch(match.group(1)!) && match.group(1)!.contains('aria-current'),
      badge: switch (RegExp(r'<span class="nav-badge"([^>]*)>([^<]*)</span>').firstMatch(match.group(2)!)) {
        null => null,
        final badge => (text: badge.group(2)!, hidden: badge.group(1)!.contains('hidden')),
      },
    ),
];

String? _attr(String attributes, String name) =>
    RegExp('(?:^|\\s)$name="([^"]*)"').firstMatch(attributes)?.group(1)?.replaceAll('&amp;', '&');

SidebarData _sidebarData(int waitingCount) => (
  main: null,
  dmChannels: const <SidebarSession>[],
  groupChannels: const <SidebarSession>[],
  activeEntries: const <SidebarSession>[],
  archivedEntries: const <SidebarSession>[],
  waitingCount: waitingCount,
  showChannels: false,
  tasksEnabled: true,
  activeSessionId: null,
);

final class _Page extends DashboardPage {
  new(this.route, this.title, this.navGroup);

  @override
  final String route;

  @override
  final String title;

  @override
  final String navGroup;

  @override
  Future<Response> handler(Request request, PageContext context) async => Response.ok('');
}
