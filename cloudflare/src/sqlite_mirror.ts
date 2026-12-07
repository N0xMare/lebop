/**
 * DO SQLite storage engine for `LebopWorkspaceDO` (and composable `createLebopRuntime`).
 *
 * Uses prefixed `lebop_*` tables so the runtime can either run in its own
 * dedicated `LebopWorkspaceDO` or be mounted inside a multi-purpose personal DO
 * without table name collisions.
 */

export const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export const MIN_LEASE_TTL_MS = 1_000;
export const MAX_LEASE_TTL_MS = 3_600_000;
export const DEFAULT_LEASE_TTL_MS = 300_000;

export interface SqlCursor {
  toArray(): Record<string, unknown>[];
}

export interface SqlStorageLike {
  exec(query: string, ...bindings: unknown[]): SqlCursor;
}

export interface EntityUpsertRow {
  kind: string;
  id: string;
  identifier?: string | null;
  team_key?: string | null;
  updated_at?: string | null;
  json_payload: string;
  nowMs?: number;
}

export interface LeaseResult {
  acquired: boolean;
  entity_id: string;
  holder_id: string;
  expires_at: number;
  current_holder?: string;
}

export interface MirrorEventRow {
  seq: number;
  event_type: string;
  entity_id: string | null;
  identifier: string | null;
  payload_json: string;
  created_at: number;
}

export interface ReviewRecord {
  review_id: string;
  content_hash: string;
  changes_json: string;
  status: string;
  created_at: number;
  applied_at: number | null;
}

export interface RateLimitRecord {
  state: Record<string, unknown>;
  updated_at: number;
}

const SCHEMA_VERSION = 1;
const MAX_EVENTS = 5_000;
const EVENT_PRUNE_INTERVAL = 100;
const MUTATION_PRUNE_INTERVAL_MS = 60_000;
const REVIEW_RETENTION_MS = 86_400_000;
const PENDING_REVIEW_RETENTION_MS = 7 * 86_400_000;
const MAX_REVIEWS = 500;
const UPSERT_BATCH_MAX = 14; // 14 * 7 columns = 98 bindings (< DO SQLite 100-variable bind limit)

function clampLeaseTtlMs(ttlMs: number): number {
  const safe = Number.isFinite(ttlMs) ? Math.floor(ttlMs) : DEFAULT_LEASE_TTL_MS;
  return Math.max(MIN_LEASE_TTL_MS, Math.min(safe, MAX_LEASE_TTL_MS));
}

export class LebopSqliteMirror {
  private readonly sql: SqlStorageLike;
  private readonly p: string;
  private lastPruneMs = 0;
  private eventInsertCount = 0;

  constructor(sql: SqlStorageLike, tablePrefix = "lebop_") {
    if (!/^[a-zA-Z0-9_]+$/.test(tablePrefix)) {
      throw new Error(`invalid tablePrefix: ${tablePrefix}`);
    }
    this.sql = sql;
    this.p = tablePrefix;
    this.ensureSchema();
  }

  private t(name: string): string {
    return `${this.p}${name}`;
  }

  /**
   * Ensure idempotent DDL and gate one-time data migrations behind a prefixed `<prefix>meta`
   * `schema_version` entry. (Cloudflare DO SQLite forbids `PRAGMA user_version` via its SQLite
   * authorizer, and a prefixed table also preserves multi-tenant `tablePrefix` isolation.)
   */
  private ensureSchema(): void {
    this.sql.exec(`
      CREATE TABLE IF NOT EXISTS ${this.t("meta")} (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      );

      CREATE TABLE IF NOT EXISTS ${this.t("entities")} (
        kind TEXT NOT NULL,
        id TEXT NOT NULL,
        identifier TEXT,
        team_key TEXT,
        updated_at TEXT,
        json_payload TEXT NOT NULL,
        synced_at INTEGER NOT NULL,
        PRIMARY KEY (kind, id)
      );
      CREATE INDEX IF NOT EXISTS ${this.t("entities_ident_idx")}
        ON ${this.t("entities")} (kind, identifier);
      CREATE INDEX IF NOT EXISTS ${this.t("entities_team_idx")}
        ON ${this.t("entities")} (kind, team_key, updated_at);
      CREATE INDEX IF NOT EXISTS ${this.t("entities_kind_updated_idx")}
        ON ${this.t("entities")} (kind, updated_at DESC);
      CREATE INDEX IF NOT EXISTS ${this.t("entities_kind_synced_idx")}
        ON ${this.t("entities")} (kind, synced_at DESC);

      CREATE TABLE IF NOT EXISTS ${this.t("recent_mutations")} (
        fingerprint TEXT PRIMARY KEY,
        entity_id TEXT NOT NULL,
        expires_at INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS ${this.t("recent_mutations_exp_idx")}
        ON ${this.t("recent_mutations")} (expires_at);

      CREATE TABLE IF NOT EXISTS ${this.t("leases")} (
        entity_id TEXT PRIMARY KEY,
        holder_id TEXT NOT NULL,
        acquired_at INTEGER NOT NULL,
        expires_at INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS ${this.t("leases_exp_idx")}
        ON ${this.t("leases")} (expires_at);

      CREATE TABLE IF NOT EXISTS ${this.t("rate_limits")} (
        workspace TEXT PRIMARY KEY,
        json_state TEXT NOT NULL,
        updated_at INTEGER NOT NULL
      );

      CREATE TABLE IF NOT EXISTS ${this.t("events")} (
        seq INTEGER PRIMARY KEY AUTOINCREMENT,
        event_type TEXT NOT NULL,
        entity_id TEXT,
        identifier TEXT,
        payload_json TEXT NOT NULL,
        created_at INTEGER NOT NULL
      );

      CREATE TABLE IF NOT EXISTS ${this.t("reviews")} (
        review_id TEXT PRIMARY KEY,
        content_hash TEXT NOT NULL,
        changes_json TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'pending',
        created_at INTEGER NOT NULL,
        applied_at INTEGER
      );
      CREATE INDEX IF NOT EXISTS ${this.t("reviews_status_idx")}
        ON ${this.t("reviews")} (status);
      CREATE INDEX IF NOT EXISTS ${this.t("reviews_created_idx")}
        ON ${this.t("reviews")} (created_at DESC);

      CREATE TABLE IF NOT EXISTS ${this.t("kv_cache")} (
        cache_key TEXT PRIMARY KEY,
        tag TEXT NOT NULL,
        json_payload TEXT NOT NULL,
        expires_at INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS ${this.t("kv_cache_tag_idx")}
        ON ${this.t("kv_cache")} (tag);
      CREATE INDEX IF NOT EXISTS ${this.t("kv_cache_exp_idx")}
        ON ${this.t("kv_cache")} (expires_at);
    `);

    const currentVersion = this.getSchemaVersion();
    if (currentVersion < SCHEMA_VERSION) {
      if (currentVersion < 1) {
        this.sql.exec(`
          UPDATE ${this.t("entities")}
            SET identifier = UPPER(identifier)
            WHERE identifier IS NOT NULL AND identifier != UPPER(identifier)
        `);
      }
      this.sql.exec(
        `INSERT OR REPLACE INTO ${this.t("meta")} (key, value) VALUES ('schema_version', ?)`,
        String(SCHEMA_VERSION),
      );
    }
  }

  getSchemaVersion(): number {
    const row = this.sql
      .exec(`SELECT value FROM ${this.t("meta")} WHERE key = 'schema_version' LIMIT 1`)
      .toArray()[0];
    if (!row || typeof row.value !== "string") return 0;
    const n = Number(row.value);
    return Number.isFinite(n) ? n : 0;
  }

  /** Prune expired mutations, KV cache rows, expired leases, and stale/excess reviews. */
  pruneExpired(nowMs = Date.now()): void {
    this.lastPruneMs = nowMs;
    this.sql.exec(`DELETE FROM ${this.t("recent_mutations")} WHERE expires_at <= ?`, nowMs);
    this.sql.exec(`DELETE FROM ${this.t("kv_cache")} WHERE expires_at <= ?`, nowMs);
    this.sql.exec(`DELETE FROM ${this.t("leases")} WHERE expires_at <= ?`, nowMs);
    this.sql.exec(
      `DELETE FROM ${this.t("reviews")} WHERE status != 'pending' AND created_at <= ?`,
      nowMs - REVIEW_RETENTION_MS,
    );
    this.sql.exec(
      `DELETE FROM ${this.t("reviews")} WHERE status = 'pending' AND created_at <= ?`,
      nowMs - PENDING_REVIEW_RETENTION_MS,
    );
    this.sql.exec(
      `DELETE FROM ${this.t("reviews")}
       WHERE review_id NOT IN (
         SELECT review_id FROM ${this.t("reviews")}
         ORDER BY created_at DESC
         LIMIT ${MAX_REVIEWS}
       )`,
    );
  }

  private maybePruneExpired(nowMs: number): void {
    if (nowMs - this.lastPruneMs >= MUTATION_PRUNE_INTERVAL_MS) {
      this.pruneExpired(nowMs);
    }
  }

  upsertEntity(row: EntityUpsertRow): void {
    const now = row.nowMs ?? Date.now();
    this.sql.exec(
      `INSERT INTO ${this.t("entities")} (kind, id, identifier, team_key, updated_at, json_payload, synced_at)
       VALUES (?, ?, ?, ?, ?, ?, ?)
       ON CONFLICT(kind, id) DO UPDATE SET
         identifier = excluded.identifier,
         team_key = excluded.team_key,
         updated_at = excluded.updated_at,
         json_payload = excluded.json_payload,
         synced_at = excluded.synced_at`,
      row.kind,
      row.id,
      row.identifier ? row.identifier.toUpperCase() : null,
      row.team_key ? row.team_key.toUpperCase() : null,
      row.updated_at ?? null,
      row.json_payload,
      now,
    );
  }

  /** Chunked multi-row upsert staying strictly under DO SQLite's 100-variable bind limit. */
  upsertEntities(rows: EntityUpsertRow[], nowMs?: number): number {
    if (rows.length === 0) return 0;
    const defaultNow = nowMs ?? Date.now();
    if (rows.length === 1) {
      const only = rows[0]!;
      this.upsertEntity(only.nowMs === undefined ? { ...only, nowMs: defaultNow } : only);
      return 1;
    }

    for (let offset = 0; offset < rows.length; offset += UPSERT_BATCH_MAX) {
      const chunk = rows.slice(offset, offset + UPSERT_BATCH_MAX);
      const placeholders = chunk.map(() => "(?, ?, ?, ?, ?, ?, ?)").join(", ");
      const bindings: unknown[] = [];
      for (const row of chunk) {
        bindings.push(
          row.kind,
          row.id,
          row.identifier ? row.identifier.toUpperCase() : null,
          row.team_key ? row.team_key.toUpperCase() : null,
          row.updated_at ?? null,
          row.json_payload,
          row.nowMs ?? defaultNow,
        );
      }
      this.sql.exec(
        `INSERT INTO ${this.t("entities")} (kind, id, identifier, team_key, updated_at, json_payload, synced_at)
         VALUES ${placeholders}
         ON CONFLICT(kind, id) DO UPDATE SET
           identifier = excluded.identifier,
           team_key = excluded.team_key,
           updated_at = excluded.updated_at,
           json_payload = excluded.json_payload,
           synced_at = excluded.synced_at`,
        ...bindings,
      );
    }
    return rows.length;
  }

  removeEntity(kind: string, id: string): void {
    this.sql.exec(`DELETE FROM ${this.t("entities")} WHERE kind = ? AND id = ?`, kind, id);
  }

  removeEntityByIdentifier(kind: string, identifier: string): void {
    this.sql.exec(
      `DELETE FROM ${this.t("entities")} WHERE kind = ? AND identifier = ?`,
      kind,
      identifier.toUpperCase(),
    );
  }

  getIssue(idOrIdentifier: string): Record<string, unknown> | null {
    const rows = UUID_RE.test(idOrIdentifier)
      ? this.sql
          .exec(
            `SELECT json_payload FROM ${this.t("entities")}
             WHERE kind = 'issue' AND id = ?
             LIMIT 1`,
            idOrIdentifier,
          )
          .toArray()
      : this.sql
          .exec(
            `SELECT json_payload FROM ${this.t("entities")}
             WHERE kind = 'issue' AND identifier = ?
             LIMIT 1`,
            idOrIdentifier.toUpperCase(),
          )
          .toArray();
    const first = rows[0];
    if (!first || typeof first.json_payload !== "string") return null;
    return JSON.parse(first.json_payload) as Record<string, unknown>;
  }

  /** Fast indexed identifier -> UUID lookup for DO-side pre-resolution (skips 1 GraphQL RTT). */
  resolveIssueUuid(identifier: string): string | null {
    if (UUID_RE.test(identifier)) return identifier;
    const row = this.sql
      .exec(
        `SELECT id FROM ${this.t("entities")}
         WHERE kind = 'issue' AND identifier = ?
         LIMIT 1`,
        identifier.toUpperCase(),
      )
      .toArray()[0];
    return row && typeof row.id === "string" && row.id.length > 0 ? row.id : null;
  }

  /** Fast multi-issue lookup returning a Map keyed by each requested input string that matched. */
  getIssuesBatch(idOrIdentifiers: string[]): Map<string, Record<string, unknown>> {
    const result = new Map<string, Record<string, unknown>>();
    if (idOrIdentifiers.length === 0) return result;

    const uuids: string[] = [];
    const idents: string[] = [];
    const uuidInputs = new Map<string, string[]>();
    const identInputs = new Map<string, string[]>();

    for (const raw of idOrIdentifiers) {
      if (!raw) continue;
      if (UUID_RE.test(raw)) {
        const lower = raw.toLowerCase();
        let list = uuidInputs.get(lower);
        if (!list) {
          list = [];
          uuidInputs.set(lower, list);
          uuids.push(raw);
          if (lower !== raw) uuids.push(lower);
        }
        list.push(raw);
      } else {
        const upper = raw.toUpperCase();
        let list = identInputs.get(upper);
        if (!list) {
          list = [];
          identInputs.set(upper, list);
          idents.push(upper);
        }
        list.push(raw);
      }
    }

    const BATCH_MAX = 40;
    for (let offset = 0; offset < uuids.length; offset += BATCH_MAX) {
      const chunk = uuids.slice(offset, offset + BATCH_MAX);
      const placeholders = chunk.map(() => "?").join(", ");
      const rows = this.sql
        .exec(
          `SELECT id, json_payload FROM ${this.t("entities")}
           WHERE kind = 'issue' AND id IN (${placeholders})`,
          ...chunk,
        )
        .toArray();
      for (const row of rows) {
        if (typeof row.id === "string" && typeof row.json_payload === "string") {
          const parsed = JSON.parse(row.json_payload) as Record<string, unknown>;
          const inputs = uuidInputs.get(row.id.toLowerCase());
          if (inputs) {
            for (const orig of inputs) result.set(orig, parsed);
          } else {
            result.set(row.id, parsed);
          }
        }
      }
    }

    for (let offset = 0; offset < idents.length; offset += BATCH_MAX) {
      const chunk = idents.slice(offset, offset + BATCH_MAX);
      const placeholders = chunk.map(() => "?").join(", ");
      const rows = this.sql
        .exec(
          `SELECT identifier, json_payload FROM ${this.t("entities")}
           WHERE kind = 'issue' AND identifier IN (${placeholders})`,
          ...chunk,
        )
        .toArray();
      for (const row of rows) {
        if (typeof row.identifier === "string" && typeof row.json_payload === "string") {
          const parsed = JSON.parse(row.json_payload) as Record<string, unknown>;
          const inputs = identInputs.get(row.identifier.toUpperCase());
          if (inputs) {
            for (const orig of inputs) result.set(orig, parsed);
          } else {
            result.set(row.identifier, parsed);
          }
        }
      }
    }

    return result;
  }

  listIssues(teamKey?: string, limit = 50): Record<string, unknown>[] {
    const rows = teamKey
      ? this.sql
          .exec(
            `SELECT json_payload FROM ${this.t("entities")}
             WHERE kind = 'issue' AND team_key = ?
             ORDER BY updated_at DESC LIMIT ?`,
            teamKey.toUpperCase(),
            limit,
          )
          .toArray()
      : this.sql
          .exec(
            `SELECT json_payload FROM ${this.t("entities")}
             WHERE kind = 'issue'
             ORDER BY updated_at DESC LIMIT ?`,
            limit,
          )
          .toArray();
    return rows
      .filter((r) => typeof r.json_payload === "string")
      .map((r) => JSON.parse(r.json_payload as string) as Record<string, unknown>);
  }

  /** Record a recent agent mutation fingerprint for self-echo webhook suppression. */
  recordMutationFingerprint(
    entityId: string,
    fingerprint: string,
    ttlMs = 120_000,
    nowMs = Date.now(),
  ): void {
    this.maybePruneExpired(nowMs);
    this.sql.exec(
      `INSERT OR REPLACE INTO ${this.t("recent_mutations")} (fingerprint, entity_id, expires_at) VALUES (?, ?, ?)`,
      fingerprint,
      entityId,
      nowMs + ttlMs,
    );
  }

  /** Returns true if this webhook fingerprint matches our own recent mutation (and consumes it). */
  consumeSelfEcho(fingerprint: string, nowMs = Date.now()): boolean {
    const row = this.sql
      .exec(
        `SELECT expires_at FROM ${this.t("recent_mutations")} WHERE fingerprint = ? LIMIT 1`,
        fingerprint,
      )
      .toArray()[0];
    if (!row) return false;
    this.sql.exec(`DELETE FROM ${this.t("recent_mutations")} WHERE fingerprint = ?`, fingerprint);
    this.maybePruneExpired(nowMs);
    return Number(row.expires_at ?? 0) > nowMs;
  }

  /** Metadata / TTL KV cache read (zero writes on miss/expiry). */
  getCache(key: string, nowMs = Date.now()): Record<string, unknown> | null {
    const row = this.sql
      .exec(
        `SELECT json_payload, expires_at FROM ${this.t("kv_cache")} WHERE cache_key = ? LIMIT 1`,
        key,
      )
      .toArray()[0];
    if (!row || typeof row.json_payload !== "string") return null;
    if (Number(row.expires_at ?? 0) <= nowMs) return null;
    try {
      return JSON.parse(row.json_payload) as Record<string, unknown>;
    } catch {
      return null;
    }
  }

  setCache(
    key: string,
    tag: string,
    payload: Record<string, unknown>,
    ttlMs: number,
    nowMs = Date.now(),
  ): void {
    this.maybePruneExpired(nowMs);
    this.sql.exec(
      `INSERT OR REPLACE INTO ${this.t("kv_cache")} (cache_key, tag, json_payload, expires_at)
       VALUES (?, ?, ?, ?)`,
      key,
      tag,
      JSON.stringify(payload),
      nowMs + ttlMs,
    );
  }

  invalidateCacheTag(tag: string): void {
    this.sql.exec(`DELETE FROM ${this.t("kv_cache")} WHERE tag = ?`, tag);
  }

  invalidateCacheKey(key: string): void {
    this.sql.exec(`DELETE FROM ${this.t("kv_cache")} WHERE cache_key = ?`, key);
  }

  clearCache(): void {
    this.sql.exec(`DELETE FROM ${this.t("kv_cache")}`);
  }

  /** Atomic single-threaded DO SQLite lease acquisition (prevents multi-session race conditions). */
  claimLease(
    entityId: string,
    holderId: string,
    ttlMs = DEFAULT_LEASE_TTL_MS,
    nowMs = Date.now(),
  ): LeaseResult {
    const existing = this.sql
      .exec(
        `SELECT holder_id, expires_at FROM ${this.t("leases")} WHERE entity_id = ? LIMIT 1`,
        entityId,
      )
      .toArray()[0];

    if (
      existing &&
      typeof existing.expires_at === "number" &&
      existing.expires_at > nowMs &&
      existing.holder_id !== holderId
    ) {
      return {
        acquired: false,
        entity_id: entityId,
        holder_id: holderId,
        expires_at: existing.expires_at,
        current_holder: String(existing.holder_id),
      };
    }

    this.maybePruneExpired(nowMs);
    const clampedTtlMs = clampLeaseTtlMs(ttlMs);
    const expiresAt = nowMs + clampedTtlMs;
    this.sql.exec(
      `INSERT INTO ${this.t("leases")} (entity_id, holder_id, acquired_at, expires_at)
       VALUES (?, ?, ?, ?)
       ON CONFLICT(entity_id) DO UPDATE SET
         holder_id = excluded.holder_id,
         acquired_at = excluded.acquired_at,
         expires_at = excluded.expires_at`,
      entityId,
      holderId,
      nowMs,
      expiresAt,
    );
    return { acquired: true, entity_id: entityId, holder_id: holderId, expires_at: expiresAt };
  }

  releaseLease(entityId: string, holderId: string): boolean {
    const existing = this.sql
      .exec(`SELECT holder_id FROM ${this.t("leases")} WHERE entity_id = ? LIMIT 1`, entityId)
      .toArray()[0];
    if (!existing || existing.holder_id !== holderId) return false;
    this.sql.exec(`DELETE FROM ${this.t("leases")} WHERE entity_id = ?`, entityId);
    return true;
  }

  recordRateLimit(workspace: string, meta: unknown, nowMs = Date.now()): void {
    if (!meta) return;
    this.sql.exec(
      `INSERT OR REPLACE INTO ${this.t("rate_limits")} (workspace, json_state, updated_at) VALUES (?, ?, ?)`,
      workspace,
      JSON.stringify(meta),
      nowMs,
    );
  }

  getRateLimit(workspace: string): RateLimitRecord | null {
    const row = this.sql
      .exec(
        `SELECT json_state, updated_at FROM ${this.t("rate_limits")} WHERE workspace = ? LIMIT 1`,
        workspace,
      )
      .toArray()[0];
    if (!row || typeof row.json_state !== "string") return null;
    try {
      const parsed = JSON.parse(row.json_state);
      if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return null;
      return {
        state: parsed as Record<string, unknown>,
        updated_at: Number(row.updated_at ?? 0),
      };
    } catch {
      return null;
    }
  }

  appendEvent(
    eventType: string,
    entityId: string | null,
    identifier: string | null,
    payload: unknown,
    nowMs = Date.now(),
  ): void {
    this.sql.exec(
      `INSERT INTO ${this.t("events")} (event_type, entity_id, identifier, payload_json, created_at)
       VALUES (?, ?, ?, ?, ?)`,
      eventType,
      entityId,
      identifier,
      JSON.stringify(payload),
      nowMs,
    );
    this.eventInsertCount += 1;
    if (this.eventInsertCount >= EVENT_PRUNE_INTERVAL) {
      this.eventInsertCount = 0;
      this.sql.exec(
        `DELETE FROM ${this.t("events")}
         WHERE seq <= (
           SELECT seq FROM ${this.t("events")}
           ORDER BY seq DESC
           LIMIT 1 OFFSET ${MAX_EVENTS}
         )`,
      );
    }
  }

  drainEvents(sinceSeq = 0, limit = 100): MirrorEventRow[] {
    return this.sql
      .exec(
        `SELECT seq, event_type, entity_id, identifier, payload_json, created_at
         FROM ${this.t("events")}
         WHERE seq > ?
         ORDER BY seq ASC
         LIMIT ?`,
        sinceSeq,
        limit,
      )
      .toArray() as unknown as MirrorEventRow[];
  }

  listMirrorSnapshots(
    limit = 50,
  ): Array<{ identifier: string; updated_at: string; local_modified: boolean }> {
    const rows = this.sql
      .exec(
        `SELECT identifier, updated_at FROM ${this.t("entities")}
         WHERE kind = 'issue' AND identifier IS NOT NULL
         ORDER BY synced_at DESC LIMIT ?`,
        limit,
      )
      .toArray();
    return rows
      .filter((r) => typeof r.identifier === "string")
      .map((r) => ({
        identifier: String(r.identifier),
        updated_at: typeof r.updated_at === "string" ? r.updated_at : "",
        local_modified: false,
      }));
  }

  saveReview(reviewId: string, contentHash: string, changesJson: string, nowMs = Date.now()): void {
    this.maybePruneExpired(nowMs);
    this.sql.exec(
      `INSERT OR REPLACE INTO ${this.t("reviews")} (review_id, content_hash, changes_json, status, created_at, applied_at)
       VALUES (?, ?, ?, 'pending', ?, NULL)`,
      reviewId,
      contentHash,
      changesJson,
      nowMs,
    );
  }

  getReview(reviewId: string): ReviewRecord | null {
    const row = this.sql
      .exec(
        `SELECT review_id, content_hash, changes_json, status, created_at, applied_at
         FROM ${this.t("reviews")} WHERE review_id = ? LIMIT 1`,
        reviewId,
      )
      .toArray()[0];
    if (!row || typeof row.review_id !== "string") return null;
    return {
      review_id: row.review_id,
      content_hash: String(row.content_hash ?? ""),
      changes_json: String(row.changes_json ?? "[]"),
      status: String(row.status ?? "pending"),
      created_at: Number(row.created_at ?? 0),
      applied_at: row.applied_at == null ? null : Number(row.applied_at),
    };
  }

  markReviewApplied(reviewId: string, nowMs = Date.now()): void {
    this.maybePruneExpired(nowMs);
    this.sql.exec(
      `UPDATE ${this.t("reviews")} SET status = 'applied', applied_at = ? WHERE review_id = ?`,
      nowMs,
      reviewId,
    );
  }

  stats(nowMs = Date.now()): {
    entities: number;
    active_leases: number;
    events: number;
    pending_reviews: number;
  } {
    const row = this.sql
      .exec(
        `SELECT
           (SELECT COUNT(*) FROM ${this.t("entities")}) AS e,
           (SELECT COUNT(*) FROM ${this.t("leases")} WHERE expires_at > ?) AS l,
           (SELECT COUNT(*) FROM ${this.t("events")}) AS ev,
           (SELECT COUNT(*) FROM ${this.t("reviews")} WHERE status = 'pending') AS rv`,
        nowMs,
      )
      .toArray()[0];
    return {
      entities: Number(row?.e ?? 0),
      active_leases: Number(row?.l ?? 0),
      events: Number(row?.ev ?? 0),
      pending_reviews: Number(row?.rv ?? 0),
    };
  }
}
