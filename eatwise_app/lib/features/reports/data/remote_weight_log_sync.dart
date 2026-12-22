import 'package:dio/dio.dart';
import 'package:eatwise/core/network/api_exception.dart';
import 'package:eatwise/core/network/session_lease.dart';
import 'package:eatwise/features/record/data/water_log_repository.dart'
    show localDateKey;
import 'package:eatwise/features/reports/application/weight_log_store.dart';

/// 体重记录远端同步（阶段 C：本地优先 + 登录态后台推拉，两态 pending/synced，
/// 与 RemoteWaterLogSync 同口径，冲突交由用户确认）。
///
/// 上行：逐条 POST /v1/weight-logs（服务端幂等 upsert：同 userId+date 覆写，
/// clientRequestId 重放返回首次结果），成功 → [WeightLogStore.markSynced]
/// （回填 serverId 供删除定位）；删除（2026-09-29 拍板）：tombstone 逐条
/// DELETE /v1/weight-logs/:id，ack/404 → 本地物理清除。
/// 下行：GET /v1/weight-logs?from&to 全量区间（logs + tombstones）→
/// [WeightLogStore.mergeRemote] LWW 合并 + tombstone 删除传播。
/// 失败保持 pending 下轮重试（T5 保数据），401/匿名由调用方守门。
final class RemoteWeightLogSync {
  RemoteWeightLogSync({
    required this.dio,
    this.allowed,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  /// 已装配 dio（鉴权拦截器随登录态附加 token）。
  final Dio dio;
  final bool Function()? allowed;
  ApiException? lastFailure;
  bool _canProceed() {
    checkActiveSession();
    return allowed?.call() ?? true;
  }

  Future<WeightLogEntry?> latest(WeightLogStore store, String day) =>
      withApiSession(dio, () async {
        if (!_canProceed()) throw const SessionChangedException();
        final result = await dio.get<Map<String, dynamic>>(
          '/weight-logs',
          queryParameters: {'from': day, 'to': day},
        );
        if (!_canProceed()) throw const SessionChangedException();
        final rows = result.data!['logs'] as List;
        if (rows.isEmpty) return null;
        final row = rows.single as Map;
        if (row['date'] != day ||
            row['id'] is! String ||
            row['version'] is! int ||
            (row['version'] as int) < 1) {
          throw const FormatException();
        }
        return WeightLogEntry(
          kg: (row['weightKg'] as num).toDouble(),
          bodyFatPct: (row['bodyFatPct'] as num?)?.toDouble(),
          clientRequestId: row['clientRequestId'] as String,
          updatedAtUtc: row['updatedAt'] as String,
          serverId: row['id'] as String,
          version: row['version'] as int,
          synced: true,
        );
      }, userId: store.userId);
  final DateTime Function() _now;

  bool _online = true;

  /// 最近一次请求结果推断的在线状态（与 RemoteRecordSync 同口径）。
  bool get isOnline => _online;

  /// 一轮完整同步：先上行删除（tombstone），再上行 pending，最后下行合并。
  Future<void> sync(WeightLogStore store) =>
      withApiSession(dio, () => _sync(store), userId: store.userId);

  Future<void> _sync(WeightLogStore store) async {
    // An empty deletion queue cannot update a previous offline result.
    lastFailure = null;
    _online = true;
    await pushDeletions(store);
    if (!_canProceed()) return;
    if (!_online) return; // 上行已判离线：后续跳过，下轮重试
    await pushPending(store);
    if (!_canProceed()) return;
    if (!_online) return; // 上行已判离线：下行跳过，下轮重试
    await pullDown(store);
  }

  /// 上行该用户全部待删除体重记录（tombstone，按日期升序）：
  /// DELETE /v1/weight-logs/:id（幂等，重复删除 200；他人/缺行 404）。
  /// ack 或 404（服务端本无此行/已被删）→ 本地物理清除。
  Future<void> pushDeletions(WeightLogStore store) =>
      withApiSession(dio, () => _pushDeletions(store), userId: store.userId);

  Future<void> _pushDeletions(WeightLogStore store) async {
    for (final entry in store.pendingDeletions()) {
      if (!_canProceed()) return;
      final date = entry.key;
      final row = entry.value;
      if (store.entryForDay(date)?.deleted != true ||
          store.entryForDay(date)?.clientRequestId != row.clientRequestId) {
        continue;
      }
      try {
        var serverId = row.serverId;
        var version = row.version;
        if (row.sentKeys.isNotEmpty) {
          // Resolve an unknown acknowledgement by request identity, never
          // delete a different device's replacement just because dates match.
          final result = await dio.get<Map<String, dynamic>>(
            '/weight-logs',
            queryParameters: {'from': date, 'to': date},
          );
          if (!_canProceed()) return;
          final logs = result.data?['logs'];
          if (logs is! List) continue;
          final current = store.entryForDay(date);
          if (current == null ||
              !current.deleted ||
              current.clientRequestId != row.clientRequestId) {
            continue;
          }
          if (logs.isEmpty) {
            await store.purgeDeleted(date, row.clientRequestId);
            continue;
          }
          final remote = logs.first;
          if (logs.length != 1 ||
              remote is! Map ||
              remote['date'] != date ||
              remote['id'] is! String ||
              remote['clientRequestId'] is! String) {
            continue;
          }
          if (remote['id'] != serverId &&
              !row.sentKeys.contains(remote['clientRequestId'])) {
            await store.purgeDeleted(date, row.clientRequestId);
            continue;
          }
          if (row.sentKeys.contains(remote['clientRequestId'])) {
            version = remote['version'] as int?;
          }
          serverId = remote['id'] as String;
        }
        if (serverId == null || serverId.isEmpty) continue;
        if (version == null || version < 1) {
          await store.flagConflict(date, row.clientRequestId);
          continue;
        }
        if (!_canProceed()) return;
        await dio.delete<Map<String, dynamic>>(
          '/weight-logs/$serverId',
          queryParameters: {'baseVersion': version},
        );
        if (!_canProceed()) return;
        _online = true;
        await store.purgeDeleted(date, entry.value.clientRequestId);
      } on DioException catch (e) {
        if (!_canProceed()) return;
        final error = toApiException(e);
        lastFailure = error;
        if (error is SessionChangedException) throw error;
        if (error is NetworkApiException || error is TimeoutApiException) {
          _online = false;
          return; // 离线：整批保持 tombstone，下轮 syncNow 重试
        }
        if (error is BusinessApiException &&
            error.httpStatus == 404 &&
            error.code == 'NOT_FOUND' &&
            e.requestOptions.method == 'DELETE') {
          // 服务端本无此行（已被删/从未上行成功）：tombstone 无意义，本地清除。
          await store.purgeDeleted(date, entry.value.clientRequestId);
        }
        if (error.code == 'CONFLICT') {
          await store.flagConflict(date, row.clientRequestId);
        }
        // 其余 4xx/5xx：本条保持 tombstone 下轮重试，继续后续条目。
      }
    }
  }

  /// 上行该用户全部 pending 体重记录（按日期升序，同日覆写服务端收敛）。
  Future<void> pushPending(WeightLogStore store) =>
      withApiSession(dio, () => _pushPending(store), userId: store.userId);

  Future<void> _pushPending(WeightLogStore store) async {
    for (final entry in store.pendingEntries()) {
      if (!_canProceed()) return;
      final date = entry.key;
      final log = entry.value;
      if (log.serverId != null && log.version == null) {
        await store.flagConflict(date, log.clientRequestId);
        continue;
      }
      if (!await store.prepareUpload(date, log.clientRequestId)) continue;
      if (!_canProceed()) return;
      try {
        final response = await dio.post<Map<String, dynamic>>(
          '/weight-logs',
          data: <String, dynamic>{
            'baseVersion': log.version ?? 0,
            if (log.serverId != null) 'baseId': log.serverId,
            'clientRequestId': log.clientRequestId,
            'date': date,
            'weightKg': log.kg,
            'bodyFatPct': log.bodyFatPct,
          },
        );
        if (!_canProceed()) return;
        _online = true;
        final id = response.data?['id'];
        if (id is! String || id.isEmpty) continue;
        final version = response.data?['version'];
        if (version is! int || version < 1) continue;
        await store.markSynced(
          date,
          log.clientRequestId,
          serverId: id,
          version: version,
        );
      } on DioException catch (e) {
        if (!_canProceed()) return;
        final error = toApiException(e);
        lastFailure = error;
        if (error is SessionChangedException) throw error;
        if (error is NetworkApiException || error is TimeoutApiException) {
          _online = false;
          return; // 离线：整批保持 pending，下轮 syncNow 重试
        }
        if (error.code == 'CONFLICT') {
          await store.flagConflict(date, log.clientRequestId);
        }
        // 4xx/5xx：本条保持 pending 下轮重试，继续后续条目（不阻塞整批）。
      }
    }
  }

  /// 下行区间合并（缺省全量：1970-01-01 ～ 本地今天）：logs LWW 合并 +
  /// tombstones 删除传播（2026-09-29 拍板：他端删除不再被拉回）。
  Future<void> pullDown(
    WeightLogStore store, {
    String from = '1970-01-01',
    String? to,
  }) => withApiSession(
    dio,
    () => _pullDown(store, from: from, to: to),
    userId: store.userId,
  );

  Future<void> _pullDown(
    WeightLogStore store, {
    required String from,
    String? to,
  }) async {
    if (!_canProceed()) return;
    final effectiveTo = to ?? localDateKey(_now());
    try {
      final response = await dio.get<Map<String, dynamic>>(
        '/weight-logs',
        queryParameters: <String, dynamic>{'from': from, 'to': effectiveTo},
      );
      if (!_canProceed()) return;
      _online = true;
      final data = response.data ?? const <String, dynamic>{};
      final versions = <String, int>{};
      final logs = (data['logs'] as List<dynamic>? ?? const <dynamic>[])
          .cast<Map<String, dynamic>>()
          .map((raw) {
            if (raw['version'] is int && raw['date'] is String) {
              versions[raw['date'] as String] = raw['version'] as int;
            }
            return (
              date: raw['date'] as String? ?? '',
              kg: (raw['weightKg'] as num?)?.toDouble() ?? 0,
              bodyFatPct: (raw['bodyFatPct'] as num?)?.toDouble(),
              updatedAtUtc: raw['updatedAt'] as String? ?? '',
              serverId: raw['id'] as String?,
            );
          })
          .where((entry) => entry.date.isNotEmpty && entry.kg > 0);
      final tombstones =
          (data['tombstones'] as List<dynamic>? ?? const <dynamic>[])
              .cast<Map<String, dynamic>>()
              .map((raw) {
                return (
                  id: raw['id'] as String? ?? '',
                  date: raw['date'] as String? ?? '',
                );
              })
              .where((entry) => entry.date.isNotEmpty);
      await store.mergeRemote(
        logs.toList(),
        versions: versions,
        tombstones: tombstones,
      );
    } on DioException catch (e) {
      if (!_canProceed()) return;
      final error = toApiException(e);
      lastFailure = error;
      if (error is SessionChangedException) throw error;
      if (error is NetworkApiException || error is TimeoutApiException) {
        _online = false;
      }
      // 下行失败：保持现状，下轮 syncNow 重试（§4.2）。
    }
  }
}
