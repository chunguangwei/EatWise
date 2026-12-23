import 'dart:async';
import 'dart:convert';

import 'package:eatwise/features/onboarding/application/onboarding_controller.dart'
    show sharedPreferencesProvider;
import 'package:eatwise/features/streak/application/streak_controller.dart'
    show currentUserIdProvider, newClientRequestId;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 单条体重日志（yyyy-MM-dd 归属日 → 体重/体脂 + 同步元数据）。
///
/// 同步口径（阶段 C）：本地优先 + 登录态同步，两态（pending/synced，与饮水
/// 轻量同步一致，云端冲突单独处理）；
/// `clientRequestId` 为上行幂等键（同日覆写生成新键，重试复用），
/// `updatedAtUtc` 为下行 LWW 仲裁依据。
/// 删除（2026-09-29 拍板下行 tombstone）：已上行条目删除 = 置 `deleted`
/// tombstone 待上行 DELETE（`serverId` 定位），ack/404 后物理清除；
/// 未上行条目删除 = 直接物理移除。下行 tombstone 经 [WeightLogStore.mergeRemote]
/// 应用（本地 pending 条目不被删除——本机未同步写入优先）。
final class WeightLogEntry {
  const WeightLogEntry({
    required this.kg,
    required this.clientRequestId,
    required this.updatedAtUtc,
    this.bodyFatPct,
    this.synced = false,
    this.serverId,
    this.deleted = false,
    this.version,
    this.conflict = false,
    this.sentKeys = const [],
  });

  /// 体重（kg，一位小数）。
  final double kg;

  /// 体脂率（%，可空）。
  final double? bodyFatPct;

  /// 上行幂等键（UUIDv4，§2.2）。
  final String clientRequestId;

  /// 本地最后修改时间（UTC ISO8601，下行合并 LWW 依据）。
  final String updatedAtUtc;

  /// 是否已上行确认（false = pending 待推送）。
  final bool synced;

  /// 服务端主键（上行 POST 响应回填；删除上行 DELETE /weight-logs/:id 定位用）。
  final String? serverId;

  /// 本地 tombstone：已上行条目的删除标记（待上行 DELETE，ack 后物理清除）。
  final bool deleted;
  final int? version;
  final bool conflict;

  /// Requests dispatched without a confirmed server identity. Never resend
  /// deleted measurements just to discover whether the server accepted them.
  final List<String> sentKeys;

  /// Compare at the precision used by the editor and health imports.
  /// A deleted row must still be recreated, even with the same measurements.
  bool matchesMeasurement(double weight, double? fat) =>
      !deleted &&
      kg.toStringAsFixed(1) == weight.toStringAsFixed(1) &&
      bodyFatPct?.toStringAsFixed(1) == fat?.toStringAsFixed(1);

  WeightLogEntry copyWith({
    bool? synced,
    String? serverId,
    bool? deleted,
    int? version,
    bool? conflict,
    List<String>? sentKeys,
  }) {
    return WeightLogEntry(
      kg: kg,
      bodyFatPct: bodyFatPct,
      clientRequestId: clientRequestId,
      updatedAtUtc: updatedAtUtc,
      synced: synced ?? this.synced,
      serverId: serverId ?? this.serverId,
      version: version ?? this.version,
      conflict: conflict ?? this.conflict,
      deleted: deleted ?? this.deleted,
      sentKeys: sentKeys ?? this.sentKeys,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'kg': kg,
    if (bodyFatPct != null) 'bodyFatPct': bodyFatPct,
    'clientRequestId': clientRequestId,
    'updatedAtUtc': updatedAtUtc,
    'synced': synced,
    if (serverId != null) 'serverId': serverId,
    'deleted': deleted,
    if (version != null) 'version': version,
    if (conflict) 'conflict': true,
    if (sentKeys.isNotEmpty) 'sentKeys': sentKeys,
  };

  /// 容错解析（脏数据/缺字段返回 null，由调用方剔除）。
  static WeightLogEntry? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final kg = raw['kg'];
    final clientRequestId = raw['clientRequestId'];
    final updatedAtUtc = raw['updatedAtUtc'];
    if (kg is! num || clientRequestId is! String || updatedAtUtc is! String) {
      return null;
    }
    final bodyFatPct = raw['bodyFatPct'];
    return WeightLogEntry(
      kg: kg.toDouble(),
      bodyFatPct: bodyFatPct is num ? bodyFatPct.toDouble() : null,
      clientRequestId: clientRequestId,
      updatedAtUtc: updatedAtUtc,
      synced: raw['synced'] as bool? ?? false,
      serverId: raw['serverId'] as String?,
      version: raw['version'] as int?,
      conflict: raw['conflict'] == true,
      deleted: raw['deleted'] as bool? ?? false,
      sentKeys:
          (raw['sentKeys'] as List?)?.whereType<String>().toList() ?? const [],
    );
  }
}

/// 体重日志（阶段 C：本地优先 SharedPreferences + 登录态后台推拉）。
///
/// record 模块体重录入入口（M3 功能点 4）写入本存储，M6 趋势与成长轨迹
/// 经 [WeightLogStore.loadRange] 直接消费。同日重复记录取最新（覆写）。
///
/// 存储按用户隔离（key 含 userId，与写入侧 currentUserIdProvider 同口径）；
/// v1 全局键（`reports.weightLogs.v1`）在首次读取时一次性迁移进当前用户
/// 命名空间（迁移产物全部 pending，登录后随同步上行）。
class WeightLogStore {
  WeightLogStore(SharedPreferences prefs, {this.userId = 'anonymous'})
    : readFn = prefs.getString,
      writeFn = prefs.setString,
      deleteFn = prefs.remove;

  WeightLogStore._({
    required this.userId,
    required this.readFn,
    required this.writeFn,
    required this.deleteFn,
  });

  /// 内存兜底：SharedPreferences 未装配（测试/预览）时降级，进程内有效。
  factory WeightLogStore.inMemory({String userId = 'anonymous'}) {
    final box = <String, String>{};
    return WeightLogStore._(
      userId: userId,
      readFn: (String key) => box[key],
      writeFn: (String key, String value) async {
        box[key] = value;
        return true;
      },
      deleteFn: (String key) async {
        box.remove(key);
        return true;
      },
    );
  }

  static const String _legacyKey = 'reports.weightLogs.v1';
  static const String _keyPrefix = 'reports.weightLogs.v2.';

  /// 归属用户（未登录 anonymous，与记录仓储口径一致）。
  final String userId;

  final String? Function(String key) readFn;
  final Future<bool> Function(String key, String value) writeFn;
  final Future<bool> Function(String key) deleteFn;

  final StreamController<int> _revisionController =
      StreamController<int>.broadcast(sync: true);
  int _revision = 0;

  int get revision => _revision;
  Stream<int> get changes => _revisionController.stream;

  void _notifyChanged() {
    _revision += 1;
    if (!_revisionController.isClosed) _revisionController.add(_revision);
  }

  Future<void> close() => _revisionController.close();

  String get _key => '$_keyPrefix$userId';

  Map<String, WeightLogEntry> _loadAll() {
    final raw = readFn(_key);
    if (raw == null || raw.isEmpty) return _migrateLegacy();
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, WeightLogEntry>{};
      final result = <String, WeightLogEntry>{};
      for (final entry in decoded.entries) {
        final parsed = WeightLogEntry.fromJson(entry.value);
        if (parsed != null) result[entry.key.toString()] = parsed;
      }
      return result;
    } on FormatException {
      return <String, WeightLogEntry>{};
    }
  }

  /// v1 全局键一次性迁移（yyyy-MM-dd → kg 纯值映射升级为带同步元数据的条目，
  /// 迁移后全部 pending 待上行）。迁移完成即删旧键，仅生效一次。
  Map<String, WeightLogEntry> _migrateLegacy() {
    final legacyRaw = readFn(_legacyKey);
    if (legacyRaw == null || legacyRaw.isEmpty) {
      return <String, WeightLogEntry>{};
    }
    final migrated = <String, WeightLogEntry>{};
    try {
      final decoded = jsonDecode(legacyRaw);
      if (decoded is Map) {
        final nowIso = DateTime.now().toUtc().toIso8601String();
        for (final entry in decoded.entries) {
          if (entry.value is num) {
            migrated[entry.key.toString()] = WeightLogEntry(
              kg: (entry.value as num).toDouble(),
              clientRequestId: newClientRequestId(),
              updatedAtUtc: nowIso,
            );
          }
        }
      }
    } on FormatException {
      return <String, WeightLogEntry>{};
    }
    // 同步写穿 SharedPreferences 内存缓存（setString 返回前已生效），
    // 后续读取不再走迁移分支。
    writeFn(_key, jsonEncode(migrated));
    deleteFn(_legacyKey);
    return migrated;
  }

  /// 登录换挂（审计#1 匿名数据迁移）：把 anonymous 命名空间条目并入
  /// [userId] 命名空间后删除匿名键。合并口径：同日以已登录侧为准
  /// （uid 侧条目可能已同步/更新过，匿名期旧值不覆盖）；匿名独有日期
  /// 原样并入（保留各自 synced 标记，pending 随同步上行）。
  /// 返回并入条数（0 = 无匿名数据，调用方幂等标记照常落）。
  static int migrateAnonymous(SharedPreferences prefs, String userId) {
    final anonKey =
        '$_keyPrefix'
        'anonymous';
    final raw = prefs.getString(anonKey);
    if (raw == null || raw.isEmpty) return 0;
    final merged = <String, Object?>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        for (final entry in decoded.entries) {
          final parsed = WeightLogEntry.fromJson(entry.value);
          // 匿名侧无法解析的脏条目直接丢弃（连同旧键一起消失）。
          if (parsed != null) merged[entry.key.toString()] = parsed.toJson();
        }
      }
    } on FormatException {
      prefs.remove(anonKey);
      return 0;
    }
    final targetKey = '$_keyPrefix$userId';
    final own = <String, Object?>{};
    final ownRaw = prefs.getString(targetKey);
    if (ownRaw != null && ownRaw.isNotEmpty) {
      try {
        final decodedOwn = jsonDecode(ownRaw);
        if (decodedOwn is Map) {
          for (final entry in decodedOwn.entries) {
            final parsed = WeightLogEntry.fromJson(entry.value);
            if (parsed != null) {
              own[entry.key.toString()] = parsed.toJson();
            }
          }
        }
      } on FormatException {
        // uid 侧损坏：按空表处理（匿名条目并入即成新基线）。
      }
    }
    var moved = 0;
    merged.forEach((String date, Object? entry) {
      if (own.containsKey(date)) return; // 同日以已登录侧为准
      own[date] = entry;
      moved++;
    });
    // 写穿 SharedPreferences 内存缓存（setString 返回前已生效），与
    // _migrateLegacy 同法 fire-and-forget。
    prefs.setString(targetKey, jsonEncode(own));
    prefs.remove(anonKey);
    return moved;
  }

  /// 读取 [fromDate]～[toDate]（yyyy-MM-dd，含端点）的体重记录。
  Map<String, double> loadRange(String fromDate, String toDate) {
    return <String, double>{
      for (final entry in loadEntries(fromDate, toDate).entries)
        entry.key: entry.value.kg,
    };
  }

  /// 全部记录条数（P3 体重曲线解锁钩子：趋势图遮罩按总条数判定，与窗口无关；
  /// 排除删除待上行的 tombstone）。
  int recordCount() =>
      _loadAll().values.where((entry) => !entry.deleted).length;

  /// 读取 [fromDate]～[toDate]（含端点）的完整条目（含体脂/同步元数据；
  /// 排除删除待上行的 tombstone——撤销即时生效口径）。
  Map<String, WeightLogEntry> loadEntries(String fromDate, String toDate) {
    final all = _loadAll();
    return <String, WeightLogEntry>{
      for (final entry in all.entries)
        if (entry.key.compareTo(fromDate) >= 0 &&
            entry.key.compareTo(toDate) <= 0 &&
            !entry.value.deleted)
          entry.key: entry.value,
    };
  }

  WeightLogEntry? entryForDay(String date) => _loadAll()[date];

  Future<void> _persist(
    Map<String, WeightLogEntry> all, {
    bool notify = true,
  }) async {
    if (!await writeFn(_key, jsonEncode(all))) {
      throw StateError('Weight log write failed');
    }
    if (notify) _notifyChanged();
  }

  Future<bool> prepareUpload(String date, String key) async {
    final all = _loadAll();
    final row = all[date];
    if (row == null ||
        row.deleted ||
        row.synced ||
        row.clientRequestId != key) {
      return false;
    }
    if (!row.sentKeys.contains(key)) {
      all[date] = row.copyWith(sentKeys: [...row.sentKeys, key]);
      await _persist(all, notify: false);
    }
    final current = entryForDay(date);
    return current != null &&
        !current.deleted &&
        !current.synced &&
        current.clientRequestId == key;
  }

  /// 写入某日体重（同日复写取最新；生成新幂等键并置 pending 待上行；
  /// 保留原服务端身份和未确认请求，允许离线覆写后删除）。
  Future<void> save(String localDate, double kg, {double? bodyFatPct}) async {
    final all = _loadAll();
    final previous = all[localDate];
    if (previous?.matchesMeasurement(kg, bodyFatPct) == true) return;
    all[localDate] = WeightLogEntry(
      serverId: previous?.serverId,
      version: previous?.version,
      conflict: previous?.conflict ?? false,
      sentKeys: previous?.sentKeys ?? const [],
      kg: kg,
      bodyFatPct: bodyFatPct,
      clientRequestId: newClientRequestId(),
      updatedAtUtc: DateTime.now().toUtc().toIso8601String(),
    );
    await _persist(all);
  }

  /// 删除某日体重（2026-09-29 拍板下行 tombstone）：已上行条目置 tombstone
  /// 待上行 DELETE；未上行条目直接物理移除。返回是否删除成功（无条目 false）。
  Future<bool> remove(String localDate) async {
    final all = _loadAll();
    final entry = all[localDate];
    if (entry == null || entry.deleted) return false;
    if (entry.conflict || entry.serverId != null || entry.sentKeys.isNotEmpty) {
      // 保留 tombstone 待上行 DELETE；synced=false 兼作下行合并的
      // 「本地未同步优先」守卫（mergeRemote 不覆盖/不复活）。
      all[localDate] = entry.copyWith(deleted: true, synced: false);
    } else {
      all.remove(localDate);
    }
    await _persist(all);
    return true;
  }

  List<MapEntry<String, WeightLogEntry>> conflicts() =>
      _loadAll().entries.where((e) => e.value.conflict).toList()
        ..sort((a, b) => a.key.compareTo(b.key));

  Future<void> flagConflict(String day, String key) async {
    final all = _loadAll();
    final row = all[day];
    if (row == null ||
        row.synced ||
        row.clientRequestId != key ||
        row.conflict) {
      return;
    }
    all[day] = row.copyWith(conflict: true);
    await _persist(all);
  }

  Future<bool> resolve(
    String day,
    WeightLogEntry expected,
    WeightLogEntry? cloud, {
    required bool useLocal,
  }) async {
    final all = _loadAll();
    final local = all[day];
    if (local == null ||
        !local.conflict ||
        local.clientRequestId != expected.clientRequestId ||
        local.deleted != expected.deleted) {
      return false;
    }
    if (useLocal && !(local.deleted && cloud == null)) {
      all[day] = WeightLogEntry(
        kg: local.kg,
        bodyFatPct: local.bodyFatPct,
        deleted: local.deleted,
        clientRequestId: newClientRequestId(),
        updatedAtUtc: DateTime.now().toUtc().toIso8601String(),
        serverId: cloud?.serverId,
        version: cloud?.version,
      );
    } else if (cloud == null) {
      all.remove(day);
    } else {
      all[day] = cloud;
    }
    await _persist(all);
    return true;
  }

  bool get hasPending => _loadAll().values.any(
    (entry) => !entry.conflict && (!entry.synced || entry.deleted),
  );

  /// 全部待上行条目（pending 新建/覆写，按日期升序；删除待上行走
  /// [pendingDeletions]，不在本队列）。
  List<MapEntry<String, WeightLogEntry>> pendingEntries() {
    final rows =
        _loadAll().entries
            .where(
              (entry) =>
                  !entry.value.conflict &&
                  !entry.value.synced &&
                  !entry.value.deleted,
            )
            .toList()
          ..sort((a, b) => a.key.compareTo(b.key));
    return rows;
  }

  /// 全部待上行删除（tombstone，按日期升序）。
  List<MapEntry<String, WeightLogEntry>> pendingDeletions() {
    final rows =
        _loadAll().entries
            .where((entry) => !entry.value.conflict && entry.value.deleted)
            .toList()
          ..sort((a, b) => a.key.compareTo(b.key));
    return rows;
  }

  /// 上行 DELETE ack/404 后物理清除 tombstone。
  Future<void> purgeDeleted(String localDate, String clientRequestId) async {
    final all = _loadAll();
    final entry = all[localDate];
    if (entry == null ||
        !entry.deleted ||
        entry.clientRequestId != clientRequestId) {
      return;
    }
    if (all.remove(localDate) != null) {
      await _persist(all);
    }
  }

  /// 上行成功回填：仅当当前条目仍是该次上行的幂等键（同日已再覆写时不误标）。
  Future<void> markSynced(
    String localDate,
    String clientRequestId, {
    String? serverId,
    int? version,
  }) async {
    final all = _loadAll();
    final entry = all[localDate];
    if (entry == null) return;
    final same = entry.clientRequestId == clientRequestId;
    if (!same &&
        (!entry.sentKeys.contains(clientRequestId) || serverId == null)) {
      return;
    }
    all[localDate] = entry.copyWith(
      synced: same && !entry.deleted,
      version: version,
      serverId: serverId,
      sentKeys: same
          ? const []
          : entry.sentKeys.where((k) => k != clientRequestId).toList(),
    );
    await _persist(all);
  }

  /// 下行合并（LWW）：本地 pending 条目不动（上行后服务端同日覆写收敛）；
  /// 其余按 updatedAt 取新，远端较新则覆盖并置 synced。
  /// [tombstones]（2026-09-29 拍板删除传播）**先于** logs 应用：同日
  /// 「先删后补」场景服务端 tombstone（旧行）与活跃行（新行）并存，
  /// 先删后合并保证终态 = 新值。tombstone 仅移除本地已 synced 条目——
  /// 本地未同步写入（含删除待上行）优先，不被远端删除覆盖。
  Future<void> mergeRemote(
    Iterable<
      ({
        String date,
        double kg,
        double? bodyFatPct,
        String updatedAtUtc,
        String? serverId,
      })
    >
    remote, {
    Map<String, int> versions = const {},
    Iterable<({String id, String date})> tombstones = const [],
  }) async {
    final all = _loadAll();
    var changed = false;
    for (final tomb in tombstones) {
      final local = all[tomb.date];
      if (local != null &&
          local.synced &&
          (local.serverId == null || local.serverId == tomb.id)) {
        all.remove(tomb.date);
        changed = true;
      }
    }
    for (final entry in remote) {
      final local = all[entry.date];
      if (local != null && !local.synced) continue; // 本地待上行优先
      final version = versions[entry.date];
      if (local != null &&
          (version == null
              ? local.updatedAtUtc.compareTo(entry.updatedAtUtc) >= 0
              : local.serverId == entry.serverId &&
                    (local.version ?? 0) >= version)) {
        continue; // 本地不旧于远端
      }
      all[entry.date] = WeightLogEntry(
        kg: entry.kg,
        bodyFatPct: entry.bodyFatPct,
        clientRequestId: newClientRequestId(),
        updatedAtUtc: entry.updatedAtUtc,
        synced: true,
        serverId: entry.serverId,
        version: version,
      );
      changed = true;
    }
    if (changed) {
      await _persist(all);
    }
  }
}

/// 体重日志装配（按当前用户隔离，与写入侧 currentUserIdProvider 同口径）。
///
/// SharedPreferences 未注入（测试/预览）时降级内存实现，与
/// `analytics_providers` 的兜底口径一致；生产由 main() 注入后自然生效。
final Provider<WeightLogStore> weightLogStoreProvider =
    Provider<WeightLogStore>((ref) {
      final store = () {
        try {
          return WeightLogStore(
            ref.watch(sharedPreferencesProvider),
            userId: ref.watch(currentUserIdProvider),
          );
        } on Object {
          return WeightLogStore.inMemory();
        }
      }();
      ref.onDispose(() => unawaited(store.close()));
      return store;
    });

/// 本地保存/删除与远端合并共用的体重变更信号。初始值同步可读，
/// 后续每次实际落库递增；报告与首页 FutureProvider 以此重取。
final StateNotifierProvider<WeightLogRevisionController, int>
weightLogRevisionProvider =
    StateNotifierProvider<WeightLogRevisionController, int>((ref) {
      return WeightLogRevisionController(ref.watch(weightLogStoreProvider));
    });

final weightPendingProvider = Provider<bool>((ref) {
  ref.watch(weightLogRevisionProvider);
  return ref.watch(weightLogStoreProvider).hasPending;
});

final class WeightLogRevisionController extends StateNotifier<int> {
  WeightLogRevisionController(WeightLogStore store) : super(store.revision) {
    _subscription = store.changes.listen((revision) {
      if (mounted) state = revision;
    });
  }

  late final StreamSubscription<int> _subscription;

  @override
  void dispose() {
    unawaited(_subscription.cancel());
    super.dispose();
  }
}
