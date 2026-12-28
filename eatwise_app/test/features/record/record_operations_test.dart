import 'dart:async';

import 'package:eatwise/features/record/presentation/record_operations.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('同一草稿去重，取消的中间草稿不能让后续写入越过首笔失败', () async {
    final queue = RecordSaveQueue();
    final gate = Completer<void>();
    final writes = <int>[];
    final first = expectLater(
      queue.submit(1, (_) async {
        await gate.future;
        writes.add(1);
        throw StateError('failed');
      }),
      throwsStateError,
    );
    await queue.submit(1, (_) async => fail('duplicate'));
    final second = queue.submit(2, (_) async {});
    final third = queue.submit(3, (previous) async {
      await previous;
      writes.add(3);
    });
    await pumpEventQueue();
    expect(writes, isEmpty);
    gate.complete();
    await Future.wait([first, second, third]);
    expect(writes, [1, 3]);
    for (final revision in [1, 2, 3]) {
      expect(queue.contains(revision), isFalse);
    }
  });
}
