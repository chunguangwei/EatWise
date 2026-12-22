import { Inject, Injectable } from '@nestjs/common';
import { err } from '../common/errors/business.exception';
import { WeightLogEntity } from '../common/store/data-store';
import { STORE_DRIVER, StoreDriver } from '../common/store/store-driver';
import { newId, payloadHash } from '../common/utils/id.util';
import { isValidDateStr } from '../common/utils/time.util';
import { CreateWeightLogDto } from './weight.dto';

/**
 * 体重记录（阶段 C 体重管理闭环）：幂等 upsert（同 userId+date 覆写，
 * clientRequestId 重放返回首次结果，同键不同体 409）+ 区间查询 + 软删。
 * 鉴权走全局 JwtAuthGuard，口径与 WaterLog 一致。
 */
@Injectable()
export class WeightService {
  constructor(@Inject(STORE_DRIVER) private readonly driver: StoreDriver) {}

  /** POST /v1/weight-logs：幂等 upsert（同日覆写取最新） */
  async upsert(userId: string, dto: CreateWeightLogDto) {
    if (!isValidDateStr(dto.date)) throw err.validation({ date: 'invalid date' });
    const endpoint = 'POST /weight-logs';
    const bodyFatPct = dto.bodyFatPct ?? null;
    const digest = (row: Pick<WeightLogEntity, 'date' | 'weightKg' | 'bodyFatPct'>) =>
      payloadHash([row.date, row.weightKg, row.bodyFatPct]);
    const hash = digest({ ...dto, bodyFatPct });
    return this.driver.runInTransaction(['weight:' + userId], async (tx) => {
      const receipt = await tx.findIdempotencyRecord(userId, endpoint, dto.clientRequestId);
      if (receipt) {
        if (receipt.payloadHash !== hash) throw err.payloadMismatch();
        return receipt.responseBody as ReturnType<WeightService['view']>;
      }
      const remember = async (row: WeightLogEntity) => {
        const responseBody = this.view(row);
        await tx.saveIdempotencyRecord({
          userId,
          clientRequestId: row.clientRequestId,
          endpoint,
          payloadHash: digest(row),
          responseBody,
          createdAt: new Date(),
        });
        return responseBody;
      };
      const dup = await tx.findWeightLogByClientRequestId(userId, dto.clientRequestId);
      if (dup) {
        if (digest(dup) !== hash) throw err.payloadMismatch();
        return remember(dup);
      }
      const now = new Date();
      const existing = await tx.findWeightLogByUserAndDate(userId, dto.date);
      if (dto.baseVersion != null || dto.baseId != null) {
        if (
          dto.baseVersion !== (existing?.version ?? 0) ||
          (dto.baseId ?? null) !== (existing?.id ?? null)
        )
          throw err.conflict();
      }
      if (existing) {
        // Backfill the last pre-upgrade request before replacing its key.
        if (!(await tx.findIdempotencyRecord(userId, endpoint, existing.clientRequestId)))
          await remember(existing);
        const updated = {
          ...existing,
          clientRequestId: dto.clientRequestId,
          weightKg: dto.weightKg,
          bodyFatPct,
          version: existing.version + 1,
          updatedAt: now,
        };
        await tx.saveWeightLog(updated);
        return remember(updated);
      }
      const log: WeightLogEntity = {
        id: newId(),
        userId,
        clientRequestId: dto.clientRequestId,
        date: dto.date,
        weightKg: dto.weightKg,
        bodyFatPct,
        version: 1,
        createdAt: now,
        updatedAt: now,
        deletedAt: null,
      };
      await tx.saveWeightLog(log);
      return remember(log);
    });
  }

  /** GET /v1/weight-logs?from&to：区间查询（含端点，date 升序）+
   * 区间 tombstone（2026-09-29 拍板下行删除传播：他端删除的日期以
   * {id,date,deletedAt} 随行下发，客户端据以移除本地对应日条目；
   * 同日「先删后补」新旧两行并存时客户端先应用 tombstone 再合并 logs）。 */
  async list(userId: string, from: string | undefined, to: string | undefined) {
    const effectiveFrom = from ?? '1970-01-01';
    const effectiveTo = to ?? new Date().toISOString().slice(0, 10);
    if (!isValidDateStr(effectiveFrom)) throw err.validation({ from: 'invalid date' });
    if (!isValidDateStr(effectiveTo)) throw err.validation({ to: 'invalid date' });
    if (effectiveFrom > effectiveTo) throw err.validation({ from: 'from must be <= to' });
    const rows = await this.driver.findWeightLogsByUserRange(userId, effectiveFrom, effectiveTo);
    const tombstones = await this.driver.findWeightLogTombstonesByUserRange(
      userId,
      effectiveFrom,
      effectiveTo,
    );
    return {
      logs: rows.map((e) => this.view(e)),
      tombstones: tombstones.map((e) => ({
        id: e.id,
        date: e.date,
        deletedAt: e.deletedAt!.toISOString(),
      })),
    };
  }

  /** DELETE /v1/weight-logs/:id：软删 tombstone（重复删除幂等；他人记录 404） */
  async remove(userId: string, id: string, baseVersion?: number) {
    return this.driver.runInTransaction(['weight:' + userId], async (tx) => {
      const log = await tx.findWeightLogById(id);
      if (!log || log.userId !== userId) throw err.notFound();
      if (!log.deletedAt) {
        if (baseVersion != null && baseVersion !== log.version) throw err.conflict();
        log.deletedAt = new Date();
        log.version += 1;
        log.updatedAt = new Date();
        await tx.saveWeightLog(log);
      }
      return this.view(log);
    });
  }

  private view(e: WeightLogEntity) {
    return {
      id: e.id,
      clientRequestId: e.clientRequestId,
      date: e.date,
      weightKg: e.weightKg,
      bodyFatPct: e.bodyFatPct,
      version: e.version,
      createdAt: e.createdAt.toISOString(),
      updatedAt: e.updatedAt.toISOString(),
      ...(e.deletedAt ? { deletedAt: e.deletedAt.toISOString() } : {}),
    };
  }
}
