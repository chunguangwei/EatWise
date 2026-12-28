import 'dart:io';
import 'dart:typed_data';

import 'package:eatwise/features/social/data/draft_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  late String path;
  final photo = Uint8List.fromList([4, 3, 2, 1]);
  PostDraft draft(String text) => (
    text: text,
    photo: photo,
    url: '/v1/uploads/demo',
    anonymous: true,
    avatar: 3,
    uncertain: true,
    composing: true,
  );
  setUp(() {
    final dir = Directory.systemTemp.createTempSync('compose-test');
    addTearDown(() => dir.deleteSync(recursive: true));
    path = '${dir.path}/draft.db';
  });
  test('旧版草稿无拼音状态列，升级保留原文且默认已确认', () {
    sqlite3.open(path)
      ..execute(
        'CREATE TABLE drafts(uid TEXT PRIMARY KEY, body TEXT NOT NULL, photo BLOB, url TEXT, anonymous INTEGER, avatar INTEGER, uncertain INTEGER, updated INTEGER)',
      )
      ..execute('INSERT INTO drafts VALUES(?,?,NULL,NULL,0,0,0,?)', [
        'A',
        '旧内容',
        DateTime.now().millisecondsSinceEpoch,
      ])
      ..close();
    final store = DraftStore(path);
    addTearDown(store.close);
    expect(store.read('A')!.text, '旧内容');
    expect(store.read('A')!.composing, isFalse);
  });
  test('多次编辑后关闭数据库重开，图片、回执状态、匿名头像和账号隔离', () {
    DraftStore(path)
      ..save('a', draft('old'))
      ..save('a', draft('新文字'))
      ..save('b', draft('B'))
      ..save('anonymous', draft('guest'))
      ..close();
    final store = DraftStore(path);
    addTearDown(store.close);
    final restored = store.read('a')!;
    expect(restored.text, '新文字');
    expect(restored.photo, photo);
    expect(restored.url, '/v1/uploads/demo');
    expect(restored.anonymous, isTrue);
    expect(restored.avatar, 3);
    expect(restored.uncertain, isTrue);
    expect(restored.composing, isTrue);
    expect(store.updated('a'), isNotNull);
    expect(store.has('anonymous'), isFalse);
    expect(store.read('b')!.text, 'B');
    store.remove('a');
    final reopened = DraftStore(path);
    addTearDown(reopened.close);
    expect(reopened.read('a'), isNull);
    expect(reopened.has('b'), isTrue);
  });
  test('过期清理包含图片，保留其他账号有效草稿', () {
    final store = DraftStore(path);
    addTearDown(store.close);
    store.save('a', draft('expired'));
    store.save('b', draft('valid'));
    sqlite3.open(path)
      ..execute("UPDATE drafts SET updated=0 WHERE uid='a'")
      ..close();
    expect(store.read('a'), isNull);
    expect(store.read('b')!.text, 'valid');
  });
}
