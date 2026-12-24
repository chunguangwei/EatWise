import 'package:eatwise/features/record/domain/record_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('plain decimal grams and inclusive limits', () {
    for (final text in [
      '1.',
      '1. ',
      '0.',
      '5000.',
      '1e3',
      '+23',
      '12,5',
      '1.2.3',
      'NaN',
      'Infinity',
      '1 200',
      '12g',
      '.',
      '-5',
    ]) {
      expect(hasFoodAmountFormatError(text), isTrue, reason: text);
      expect(parseFoodAmount(text), isNull);
    }
    for (final text in ['0', '0.09', '5000.01', '9' * 400]) {
      expect(hasFoodAmountFormatError(text), isFalse);
      expect(parseFoodAmount(text), isNull);
    }
    expect(parseFoodAmount(' .1 '), .1);
    expect(parseFoodAmount('5000.00'), 5000);
    expect(parseFoodAmount('012.50'), 12.5);
  });
  test('summary rounds independently of editing and persistence', () {
    for (final row in {
      0.1: '0.1',
      12.59: '12.59',
      12.3456789: '12.35',
      10.001: '10',
      100.0: '100',
      5000.0: '5000',
    }.entries) {
      expect(formatEntryGrams(row.key), row.value);
      expect(parseFoodAmount(editableGrams(row.key)), row.key);
    }
  });
}
