/// Keep a positive trace amount distinguishable from a true zero.
String formatNutrientValue(double value) {
  if (value > 0 && value < .05) return '<0.1';
  final tenths = (value * 10).round();
  return tenths % 10 == 0
      ? (tenths ~/ 10).toString()
      : (tenths / 10).toStringAsFixed(1);
}
