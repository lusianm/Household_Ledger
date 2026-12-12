import 'value.dart';

typedef RecurringOccurrence = ({String ruleId, Json revision, String on});

String occurrenceKey(String ruleId, String on) => '$ruleId/$on';

String recurrenceLabel(Json revision) => switch (revision['cycle']) {
  'monthly' => '매월 ${revision['anchor_day']}일',
  'yearly' => '매년 ${revision['anchor_month']}월 ${revision['anchor_day']}일',
  _ =>
    '${revision['interval']}${switch (revision['interval_unit']) {
      'month' => '개월',
      'week' => '주',
      _ => '일',
    }}마다',
};

String periodStart(String period) =>
    period.length == 4 ? '$period-01-01' : '$period-01';

String periodEnd(String period) {
  if (period.length == 4) return '$period-12-31';
  final start = date(periodStart(period));
  return day(DateTime.utc(start.year, start.month + 1, 0));
}

// Start at the nearest cycle so short intervals can also be queried for old rules.
Iterable<String> recurrenceDates(
  Json revision,
  String from,
  String until,
) sync* {
  final start = date(revision['start'] as String);
  final lower = date(from);
  final last = date(until);
  if (last.isBefore(lower)) return;
  final cycle = revision['cycle'];
  final unit = revision['interval_unit'];
  if (cycle == 'custom' && unit != 'month') {
    final step = (revision['interval'] as int) * (unit == 'week' ? 7 : 1);
    final delta = lower.difference(start).inDays;
    final first = delta >= 0 ? (delta + step - 1) ~/ step : delta ~/ step;
    for (
      var offset = first * step;
      offset <= last.difference(start).inDays;
      offset += step
    ) {
      yield day(start.add(Duration(days: offset)));
    }
    return;
  }
  final anchor = cycle == 'yearly'
      ? DateTime.utc(start.year, revision['anchor_month'] as int)
      : DateTime.utc(start.year, start.month);
  final step = cycle == 'yearly'
      ? 12
      : cycle == 'custom'
      ? revision['interval'] as int
      : 1;
  final firstMonth =
      (lower.year - anchor.year) * 12 + lower.month - anchor.month;
  final lastMonth = (last.year - anchor.year) * 12 + last.month - anchor.month;
  final first = firstMonth >= 0
      ? (firstMonth + step - 1) ~/ step
      : firstMonth ~/ step;
  for (var offset = first * step; offset <= lastMonth; offset += step) {
    final month = DateTime.utc(anchor.year, anchor.month + offset);
    final on = occurrenceDate(
      month.year,
      month.month,
      revision['anchor_day'] as int,
    );
    if (on.compareTo(from) >= 0 && on.compareTo(until) <= 0) yield on;
  }
}
