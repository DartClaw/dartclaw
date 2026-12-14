// A one-unit budget must take the full pair to advance.
int safeUtf16BreakPoint(String text, int breakIndex) {
  if (breakIndex <= 0 || breakIndex >= text.length) return breakIndex;
  final before = text.codeUnitAt(breakIndex - 1);
  final after = text.codeUnitAt(breakIndex);
  final splitsSurrogatePair = before >= 0xD800 && before <= 0xDBFF && after >= 0xDC00 && after <= 0xDFFF;
  if (!splitsSurrogatePair) return breakIndex;
  return breakIndex == 1 ? breakIndex + 1 : breakIndex - 1;
}
