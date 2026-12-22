import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:eatwise/core/utils/client_request_id.dart';
import 'package:eatwise/features/onboarding/application/onboarding_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

final postRetryStoreProvider = Provider<PostRetryStore>((ref) {
  try {
    return PostRetryStore(ref.watch(sharedPreferencesProvider));
  } on UnimplementedError {
    return PostRetryStore(null);
  }
});

typedef PostAttempt = ({String key, String id, String? imageUrl});

/// Persist before sending. Never store text or photo bytes and never auto-post.
/// Re-selecting identical bytes after reopening yields a new upload URL. Replay
/// the original one because the server checks it against the request ID.
final class PostRetryStore {
  PostRetryStore(this._prefs);
  final SharedPreferences? _prefs;
  final _memory = <String, List<String>>{};
  static const _prefix = 'post.retry.v1.';
  List<String>? _read(String key) => _prefs?.getStringList(key) ?? _memory[key];

  Future<PostAttempt> prepare({
    required String uid,
    required String text,
    required bool anonymous,
    required int? avatarId,
    required String? imageUrl,
    required Uint8List? photo,
  }) async {
    final fingerprint = jsonEncode([
      uid,
      text.trim(),
      anonymous,
      avatarId,
      if (imageUrl != null)
        photo == null ? imageUrl : sha256.convert(photo).toString(),
    ]);
    final key = '$_prefix${sha256.convert(utf8.encode(fingerprint))}';
    final prefs = _prefs;
    final now = DateTime.now().millisecondsSinceEpoch;
    final previous = _read(key);
    if (previous != null &&
        previous.length == 3 &&
        (int.tryParse(previous[0]) ?? 0) > now) {
      return (
        key: key,
        id: previous[1],
        imageUrl: previous[2].isEmpty ? null : previous[2],
      );
    }
    final id = newClientRequestId();
    final data = [
      '${now + const Duration(days: 7).inMilliseconds}',
      id,
      imageUrl ?? '',
    ];
    if (prefs == null) {
      _memory[key] = data;
    } else {
      final expired = prefs
          .getKeys()
          .where(
            (k) =>
                k.startsWith(_prefix) &&
                k != key &&
                (int.tryParse(_read(k)?.firstOrNull ?? '') ?? 0) <= now,
          )
          .toList();
      if (!await prefs.setStringList(key, data)) {
        throw StateError('Retry storage unavailable');
      }
      for (final k in expired) {
        if ((int.tryParse(_read(k)?.firstOrNull ?? '') ?? 0) <= now) {
          await prefs.remove(k);
        }
      }
    }
    return (key: key, id: id, imageUrl: imageUrl);
  }

  Future<void> resolve(PostAttempt attempt) async {
    if (_read(attempt.key)?.elementAtOrNull(1) != attempt.id) return;
    _memory.remove(attempt.key);
    await _prefs?.remove(attempt.key);
  }
}
