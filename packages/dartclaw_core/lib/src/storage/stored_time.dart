/// UTC ISO-8601 with a fixed six-digit fraction, so text order is time order.
///
/// `DateTime.toIso8601String` drops the microseconds when they are zero, which would sort `.123Z` after `.123456Z`.
String storedUtcTime(DateTime time) {
  final utc = time.toUtc();
  final fraction = (utc.millisecond * 1000 + utc.microsecond).toString().padLeft(6, '0');
  return '${utc.toIso8601String().substring(0, 19)}.${fraction}Z';
}
