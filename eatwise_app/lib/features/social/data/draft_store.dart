import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:sqlite3/sqlite3.dart';

typedef PostDraft = ({
  String text,
  Uint8List? photo,
  String? url,
  bool anonymous,
  int avatar,
  bool uncertain,
  bool composing,
});

final draftPathProvider = Provider<String?>((_) => null);
final draftStoreProvider = Provider((ref) {
  final store = DraftStore(ref.watch(draftPathProvider));
  ref.onDispose(store.close);
  return store;
});

/// Private local drafts. No network or automatic publication.
class DraftStore {
  DraftStore(this.path);
  final String? path;
  Database? _database;
  final _cache = <String, PostDraft>{};
  final changes = StreamController<String>.broadcast();
  static const retention = Duration(days: 7);
  Database get _db {
    final existing = _database;
    if (existing != null) return existing;
    final db = path == null ? sqlite3.openInMemory() : sqlite3.open(path!);
    try {
      db.execute(
        'CREATE TABLE IF NOT EXISTS drafts(uid TEXT PRIMARY KEY, body TEXT NOT NULL, photo BLOB, url TEXT, anonymous INTEGER, avatar INTEGER, uncertain INTEGER, updated INTEGER)',
      );
      if (!db
          .select('PRAGMA table_info(drafts)')
          .any((row) => row['name'] == 'composing')) {
        db.execute(
          'ALTER TABLE drafts ADD COLUMN composing INTEGER NOT NULL DEFAULT 0',
        );
      }
      _database = db;
      return db;
    } on Object {
      db.close();
      rethrow;
    }
  }

  void prune() {
    final cutoff = DateTime.now().subtract(retention).millisecondsSinceEpoch;
    _db.execute('DELETE FROM drafts WHERE updated <= ?', [cutoff]);
    if (_db.updatedRows > 0) {
      final active = _db
          .select('SELECT uid FROM drafts')
          .map((r) => r['uid'])
          .toSet();
      _cache.removeWhere((uid, _) => !active.contains(uid));
    }
  }

  bool has(String uid) {
    if (uid == 'anonymous') return false;
    try {
      prune();
      return _db.select('SELECT 1 FROM drafts WHERE uid=?', [uid]).isNotEmpty;
    } on Object {
      return _cache.containsKey(uid);
    }
  }

  DateTime? updated(String uid) {
    if (!has(uid)) return null;
    final value = _db.select('SELECT updated FROM drafts WHERE uid=?', [
      uid,
    ]).firstOrNull?['updated'];
    return value is int ? DateTime.fromMillisecondsSinceEpoch(value) : null;
  }

  PostDraft? read(String uid) {
    if (uid == 'anonymous') return null;
    prune();
    if (_cache.containsKey(uid)) return _cache[uid];
    final row = _db.select('SELECT * FROM drafts WHERE uid=?', [
      uid,
    ]).firstOrNull;
    if (row == null) return null;
    return _cache[uid] = (
      text: row['body'] as String,
      photo: row['photo'] as Uint8List?,
      url: row['url'] as String?,
      anonymous: row['anonymous'] == 1,
      avatar: row['avatar'] as int,
      uncertain: row['uncertain'] == 1,
      composing: row['composing'] == 1,
    );
  }

  void save(String uid, PostDraft draft) {
    if (uid == 'anonymous') return;
    final previous = _cache[uid];
    if (previous == draft) return;
    final values = [
      draft.text,
      draft.url,
      draft.anonymous ? 1 : 0,
      draft.avatar,
      draft.uncertain ? 1 : 0,
      draft.composing ? 1 : 0,
      DateTime.now().millisecondsSinceEpoch,
      uid,
    ];
    if (previous != null && identical(previous.photo, draft.photo)) {
      _db.execute(
        'UPDATE drafts SET body=?,url=?,anonymous=?,avatar=?,uncertain=?,composing=?,updated=? WHERE uid=?',
        values,
      );
    } else {
      _db.execute(
        'INSERT OR REPLACE INTO drafts(body,url,anonymous,avatar,uncertain,composing,updated,uid,photo) VALUES(?,?,?,?,?,?,?,?,?)',
        [...values, draft.photo],
      );
    }
    _cache[uid] = draft;
    if (previous == null) changes.add(uid);
  }

  void remove(String uid) {
    if (uid == 'anonymous') return;
    _db.execute('DELETE FROM drafts WHERE uid=?', [uid]);
    _cache.remove(uid);
    changes.add(uid);
  }

  void close() {
    _database?.close();
    _database = null;
    unawaited(changes.close());
  }
}
