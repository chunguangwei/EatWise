import 'dart:typed_data';

import 'package:eatwise/features/social/data/post_retry_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('重开编辑器，同一图片重传沿用原 URL 和请求，账号、头像和图片变化隔离，成功后可再次发布', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    Future<PostAttempt> attempt({
      String uid = 'A',
      int avatar = 1,
      int byte = 0,
      String url = '/old',
    }) => PostRetryStore(prefs).prepare(
      uid: uid,
      text: '私密草稿',
      anonymous: true,
      avatarId: avatar,
      imageUrl: url,
      photo: Uint8List.fromList([byte]),
    );
    final first = await attempt();
    expect(await attempt(url: '/new'), first);
    expect((await attempt(uid: 'B')).id, isNot(first.id));
    expect((await attempt(avatar: 2)).id, isNot(first.id));
    expect((await attempt(byte: 1)).id, isNot(first.id));
    expect(prefs.getKeys().map(prefs.get).join(), isNot(contains('私密草稿')));
    await PostRetryStore(prefs).resolve(first);
    expect((await attempt()).id, isNot(first.id));
  });
}
