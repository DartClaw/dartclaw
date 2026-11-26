import '../observability/run_metrics.dart';
import '../templates/helpers.dart';

/// A time range the metrics page offers: a preset of [days] ending now, or a custom span of whole days.
enum RunMetricsRange {
  last7('7', 'Last 7 days', 7),
  last30('30', 'Last 30 days', 30),
  last90('90', 'Last 90 days', 90),
  custom('custom', 'Custom', null);

  /// The `range` query value.
  final String param;
  final String label;

  /// The span a preset covers; `null` for [custom].
  final int? days;

  new(this.param, this.label, this.days);
}

/// A field the request named wrongly, and what is wrong with it.
typedef RunMetricsRefusal = ({String field, String message});

/// A `/runs/metrics` request: the query's filter and the state of the page's controls.
final class RunMetricsRequest {
  const new({
    required this.range,
    required this.from,
    required this.to,
    required this.projectId,
    required this.kind,
    required this.page,
    required this.filter,
    required this.refusal,
  });

  final RunMetricsRange range;

  /// The From and To fields' text, `YYYY-MM-DD` for a custom range (submitted, else prefilled); `null` otherwise.
  final String? from;
  final String? to;
  final String? projectId;
  final RunMetricsKind? kind;

  /// 1-based; the view clamps it to the last page.
  final int page;

  /// `null` exactly when [refusal] is set.
  final RunMetricsFilter? filter;
  final RunMetricsRefusal? refusal;
}

/// Reads [params] at [now]: an absent or unrecognised `range`, `project` (not among [projectIds]) or `kind` takes its
/// default, while an unparsable custom date, or From after To, is refused naming the field.
///
/// A preset ends at [now] and starts the same local time N calendar days earlier. A custom range covers whole local
/// days, both inclusive, and a missing date takes the matching bound of the last 30 days.
RunMetricsRequest parseRunMetricsRequest(
  Map<String, String> params, {
  required DateTime now,
  required Set<String> projectIds,
}) {
  final range = RunMetricsRange.values.where((value) => value.param == params['range']).firstOrNull ?? .last30;
  final projectId = switch (params['project']) {
    final String id when projectIds.contains(id) => id,
    _ => null,
  };
  final kind = RunMetricsKind.tryParse(params['kind'] ?? '');
  final page = switch (int.tryParse(params['page'] ?? '')) {
    final int n when n >= 1 => n,
    _ => 1,
  };
  final localNow = now.toLocal();
  final defaultStart = _daysBefore(localNow, RunMetricsRange.last30.days!);

  RunMetricsRequest request({String? from, String? to, DateTime? since, DateTime? until, RunMetricsRefusal? refusal}) =>
      RunMetricsRequest(
        range: range,
        from: from,
        to: to,
        projectId: projectId,
        kind: kind,
        page: page,
        filter: refusal != null
            ? null
            : RunMetricsFilter(since: since!.toUtc(), until: until!.toUtc(), projectId: projectId, kind: kind),
        refusal: refusal,
      );

  final days = range.days;
  if (days != null) return request(since: _daysBefore(localNow, days), until: localNow);

  final fromText = _present(params['from']);
  final toText = _present(params['to']);
  final from = fromText == null ? null : _parseDay(fromText);
  final to = toText == null ? null : _parseDay(toText);
  final shownFrom = fromText ?? _isoDay(defaultStart);
  final shownTo = toText ?? _isoDay(localNow);
  if (fromText != null && from == null) {
    return request(
      from: shownFrom,
      to: shownTo,
      refusal: (field: 'from', message: 'From must be a date written as YYYY-MM-DD.'),
    );
  }
  if (toText != null && to == null) {
    return request(
      from: shownFrom,
      to: shownTo,
      refusal: (field: 'to', message: 'To must be a date written as YYYY-MM-DD.'),
    );
  }
  if (from != null && to != null && from.isAfter(to)) {
    return request(from: shownFrom, to: shownTo, refusal: (field: 'from', message: 'From must not be after To.'));
  }
  return request(
    from: shownFrom,
    to: shownTo,
    since: from ?? defaultStart,
    // The last instant of the To day, since both days are inclusive.
    until: to == null ? localNow : DateTime(to.year, to.month, to.day + 1).subtract(const Duration(microseconds: 1)),
  );
}

/// The `/runs/metrics` URL for these controls; a default value is left out, and From and To ride only a custom range.
String runMetricsHref({
  RunMetricsRange range = .last30,
  String? from,
  String? to,
  String? projectId,
  RunMetricsKind? kind,
  int page = 1,
}) {
  final query = Uri(
    queryParameters: {
      if (range != .last30) 'range': range.param,
      if (range == .custom) ...{'from': ?from, 'to': ?to},
      'project': ?projectId,
      'kind': ?kind?.wireName,
      if (page > 1) 'page': '$page',
    },
  ).query;
  return query.isEmpty ? '/runs/metrics' : '/runs/metrics?$query';
}

/// [request]'s URL at [page].
String runMetricsPageHref(RunMetricsRequest request, int page) => runMetricsHref(
  range: request.range,
  from: request.from,
  to: request.to,
  projectId: request.projectId,
  kind: request.kind,
  page: page,
);

/// A definition shown on a metric card, [label] naming it when the card carries more than one.
typedef RunMetricDefinitionView = ({String? label, String text});

/// One metric card: its total, its per-run figure, its extra lines, its definitions and the runs it left out.
final class RunMetricCardView {
  const new({
    required this.label,
    required this.value,
    required this.perRun,
    required this.lines,
    required this.definitions,
    required this.excluded,
  });

  final String label;
  final String value;

  /// `null` when the metric counted no run.
  final String? perRun;
  final List<String> lines;
  final List<RunMetricDefinitionView> definitions;

  /// `null` when the metric left no run out.
  final String? excluded;
}

/// A table cell's text; an [absent] cell reads n/a.
typedef RunMetricCell = ({String text, bool absent});

/// One table row, every cell formatted.
final class RunMetricsRowView {
  const new({
    required this.kindLabel,
    required this.title,
    required this.href,
    required this.started,
    required this.startedIso,
    required this.project,
    required this.interventions,
    required this.time,
    required this.tokens,
    required this.usd,
  });

  final String kindLabel;
  final String title;
  final String href;

  /// `Started <d MMM yyyy>`, server-local.
  final String started;
  final String startedIso;

  /// The project's name, or `null` when the row has none.
  final String? project;
  final RunMetricCell interventions;
  final RunMetricCell time;
  final RunMetricCell tokens;
  final RunMetricCell usd;
}

/// The totals row's cells.
typedef RunMetricsTotalsView = ({String runs, String interventions, String time, String tokens, String usd});

/// A report shaped for the page: cards and totals over every row, and one page of rows.
final class RunMetricsView {
  const new({
    required this.countLabel,
    required this.cards,
    required this.rows,
    required this.totals,
    required this.page,
    required this.pageCount,
  });

  /// `<N> runs · <first day> – <last day>`.
  final String countLabel;
  final List<RunMetricCardView> cards;

  /// The rows of [page].
  final List<RunMetricsRowView> rows;
  final RunMetricsTotalsView totals;
  final int page;
  final int pageCount;
}

/// Shapes [report] for the page at [page], clamped to the last page; [projects] maps a project id to its name.
RunMetricsView runMetricsView(
  RunMetricsReport report, {
  Map<String, String> projects = const {},
  int page = 1,
  int pageSize = 25,
}) {
  final rows = report.rows;
  final totals = report.totals;
  final pageCount = rows.isEmpty ? 1 : (rows.length + pageSize - 1) ~/ pageSize;
  final current = page.clamp(1, pageCount);
  final noun = totals.runs == 1 ? 'run' : 'runs';
  return RunMetricsView(
    countLabel: '${totals.runs} $noun · ${_span(report.since, report.until)}',
    cards: _cards(report),
    rows: [for (final row in rows.skip((current - 1) * pageSize).take(pageSize)) _rowView(row, projects)],
    totals: (
      runs: 'Totals · ${totals.runs} $noun',
      interventions: _counted(_interventionsTotal(totals), totals.interventions.excluded),
      time: _counted(_timeTotal(totals), totals.duration.excluded),
      tokens: _counted(_tokensTotal(totals), totals.tokens.excluded),
      usd: _usdTotal(totals),
    ),
    page: current,
    pageCount: pageCount,
  );
}

List<RunMetricCardView> _cards(RunMetricsReport report) {
  final totals = report.totals;
  final rows = report.rows;
  final interventions = totals.interventions;
  final tokens = totals.tokens;
  final tokenSum = tokens.counted == 0 ? null : _tokenTotal(tokens.sum);
  RunMetricDefinitionView definition(String label, {bool named = false}) =>
      (label: named ? label : null, text: runMetricDefinitions[label]!);
  return [
    RunMetricCardView(
      label: _interventionsLabel,
      value: _interventionsTotal(totals),
      perRun: interventions.counted == 0
          ? null
          : '${(interventions.sum / interventions.counted).toStringAsFixed(1)} per run',
      lines: const [],
      definitions: [definition(_interventionsLabel)],
      excluded: _excluded(rows, (row) => row.interventions == null, _interventionsReason),
    ),
    RunMetricCardView(
      label: _timeLabel,
      value: _timeTotal(totals),
      perRun: switch (totals.meanDuration) {
        final Duration mean => '${formatRunDuration(mean)} per run',
        null => null,
      },
      lines: const [],
      definitions: [definition(_timeLabel)],
      excluded: _excluded(rows, (row) => row.duration == null, _timeReason),
    ),
    RunMetricCardView(
      label: _tokensLabel,
      value: tokenSum == null ? 'n/a' : formatCompactCount(tokenSum),
      perRun: tokenSum == null ? null : '${formatCompactCount((tokenSum / tokens.counted).round())} per run',
      lines: [
        if (tokenSum != null)
          'in ${formatCompactCount(tokens.sum.input)} · out ${formatCompactCount(tokens.sum.output)} · '
              'cache ${formatCompactCount(_cache(tokens.sum))}',
        'Estimated USD: ${_usdLine(totals)}',
      ],
      definitions: [definition(_tokensLabel), definition(_usdLabel, named: true)],
      excluded: _excluded(rows, (row) => row.tokens == null, _tokensReason),
    ),
  ];
}

const _interventionsLabel = 'Human interventions';
const _timeLabel = 'Start → accepted';
const _tokensLabel = 'Tokens';
const _usdLabel = 'Estimated USD';

RunMetricsRowView _rowView(RunMetricsRow row, Map<String, String> projects) {
  final id = Uri.encodeComponent(row.id);
  final tokens = row.tokens;
  return RunMetricsRowView(
    kindLabel: switch (row.kind) {
      .task => 'Task',
      .workflow => 'Workflow run',
      .promptJob => 'Scheduled run',
    },
    title: row.title,
    href: switch (row.kind) {
      .task => '/tasks/$id',
      .workflow => '/workflows/$id',
      .promptJob => '/scheduling',
    },
    started: 'Started ${formatDayMonthYear(row.createdAt)}',
    startedIso: row.createdAt.toUtc().toIso8601String(),
    project: switch (row.projectId) {
      // The implicit local project is no project, as the runs list reads it.
      null || '' || '_local' => null,
      final String projectId => projects[projectId] ?? projectId,
    },
    interventions: switch (row.interventions) {
      final int count => _value(formatNumber(count)),
      null => _notApplicable(row, _interventionsReason),
    },
    time: switch (row.duration) {
      final Duration duration => _value(formatRunDuration(duration)),
      null => _notApplicable(row, _timeReason),
    },
    tokens: tokens == null
        ? _notApplicable(row, _tokensReason)
        : _value(
            '${formatCompactCount(tokens.input)} / ${formatCompactCount(tokens.output)} / '
            '${formatCompactCount(_cache(tokens))}',
          ),
    usd: switch (row.usd) {
      null => (text: 'n/a', absent: true),
      (state: _, estimate: null) => _value('not reported'),
      (:final state, estimate: final double estimate) => _value(
        '${_dollars(estimate)}${state == RunUsdState.partial ? ' partial' : ''}',
      ),
    },
  );
}

RunMetricCell _value(String text) => (text: text, absent: false);

/// A scheduled run reads plain n/a where it has no such metric at all; every other n/a names its reason.
RunMetricCell _notApplicable(RunMetricsRow row, String Function(RunMetricsRow) reason) {
  final isScheduledGap = row.kind == .promptJob && reason(row) == _scheduled;
  return (text: isScheduledGap ? 'n/a' : 'n/a (${reason(row)})', absent: true);
}

const _scheduled = 'scheduled';

String _interventionsReason(RunMetricsRow row) => row.kind == .promptJob ? _scheduled : _statusWords(row.status);

String _timeReason(RunMetricsRow row) => switch ((row.kind, row.status)) {
  (.promptJob, _) => _scheduled,
  (.task, 'accepted') => 'no start recorded',
  (_, final status) => _statusWords(status),
};

String _tokensReason(RunMetricsRow row) => row.kind == .promptJob && row.status == 'running' ? 'running' : 'no turns';

/// A status name in words: `review` reads "in review", and a camel-case name splits into lower-case words.
String _statusWords(String status) => switch (status) {
  'review' => 'in review',
  _ => status.replaceAllMapped(RegExp('[A-Z]'), (match) => ' ${match[0]!.toLowerCase()}'),
};

/// `N excluded: a reason, b reason`, the reasons grouped by count, largest first, then alphabetical; `null` for none.
String? _excluded(
  List<RunMetricsRow> rows,
  bool Function(RunMetricsRow) isExcluded,
  String Function(RunMetricsRow) why,
) {
  final counts = <String, int>{};
  for (final row in rows.where(isExcluded)) {
    counts.update(why(row), (count) => count + 1, ifAbsent: () => 1);
  }
  final total = counts.values.fold(0, (sum, count) => sum + count);
  if (total == 0) return null;
  final reasons = counts.entries.toList()
    ..sort((a, b) => b.value != a.value ? b.value.compareTo(a.value) : a.key.compareTo(b.key));
  return '$total excluded: ${reasons.map((reason) => '${reason.value} ${reason.key}').join(', ')}';
}

String _interventionsTotal(RunMetricsTotals totals) =>
    totals.interventions.counted == 0 ? 'n/a' : formatNumber(totals.interventions.sum);

String _timeTotal(RunMetricsTotals totals) =>
    totals.duration.counted == 0 ? 'n/a' : formatRunDuration(totals.duration.sum);

String _tokensTotal(RunMetricsTotals totals) {
  if (totals.tokens.counted == 0) return 'n/a';
  final sum = totals.tokens.sum;
  return '${formatCompactCount(sum.input)} / ${formatCompactCount(sum.output)} / ${formatCompactCount(_cache(sum))}';
}

/// The report prices only rows with tokens, so with none counted its `reported` $0.00 is no figure at all.
String _usdTotal(RunMetricsTotals totals) {
  final (:state, :estimate) = totals.usd;
  if (totals.tokens.counted == 0) return 'n/a';
  if (estimate == null) return 'not reported';
  return '${_dollars(estimate)}${state == .partial ? ' partial' : ''}';
}

String _usdLine(RunMetricsTotals totals) {
  final (:state, :estimate) = totals.usd;
  final notReported = totals.usdNotReported;
  if (totals.tokens.counted == 0) return 'n/a';
  if (estimate == null) return 'not reported';
  if (state != .partial) return _dollars(estimate);
  if (notReported == 0) return '${_dollars(estimate)} (partial)';
  return '${_dollars(estimate)} (partial: $notReported ${notReported == 1 ? 'run' : 'runs'} not reported)';
}

String _counted(String total, int excluded) => excluded == 0 || total == 'n/a' ? total : '$total ($excluded excluded)';

int _cache(RunTokens tokens) => tokens.cacheRead + tokens.cacheWrite;

int _tokenTotal(RunTokens tokens) => tokens.input + tokens.output + _cache(tokens);

String _dollars(double estimate) => '\$${estimate.toStringAsFixed(2)}';

/// `21 Oct – 20 Nov 2026`: the first day drops its year when both share one.
String _span(DateTime since, DateTime until) {
  final first = since.toLocal();
  final last = until.toLocal();
  return '${formatDayMonthYear(first, withYear: first.year != last.year)} – ${formatDayMonthYear(last)}';
}

String? _present(String? value) => value == null || value.trim().isEmpty ? null : value.trim();

final _isoDayPattern = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$');

/// The local midnight starting [text]'s day, or `null` unless it is a real calendar day as `YYYY-MM-DD`.
DateTime? _parseDay(String text) {
  final match = _isoDayPattern.firstMatch(text);
  if (match == null) return null;
  final (year, month, day) = (int.parse(match[1]!), int.parse(match[2]!), int.parse(match[3]!));
  final date = DateTime(year, month, day);
  // DateTime rolls an out-of-range month or day over; a roll-over means the text named no such day.
  return date.year == year && date.month == month && date.day == day ? date : null;
}

String _isoDay(DateTime local) =>
    '${local.year.toString().padLeft(4, '0')}-${local.month.toString().padLeft(2, '0')}-'
    '${local.day.toString().padLeft(2, '0')}';

/// The same local wall-clock time [days] calendar days earlier, so a DST change in between moves no hour.
DateTime _daysBefore(DateTime local, int days) => DateTime(
  local.year,
  local.month,
  local.day - days,
  local.hour,
  local.minute,
  local.second,
  local.millisecond,
  local.microsecond,
);
