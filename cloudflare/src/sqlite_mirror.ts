/**
 * DO SQLite storage engine for `LebopWorkspaceDO` (and composable `createLebopRuntime`).
 *
 * Uses prefixed `lebop_*` tables so the runtime can either run in its own
 * dedicated `LebopWorkspaceDO` or be mounted inside a multi-purpose personal DO
 * without table name collisions.
 */

export interface SqlCursor {
  toArray(): Record<string, unknown>[];
}

export interface SqlStorageLike {
  exec(query: string, ...bindings: unknown[]): SqlCursor;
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

export class LebopSqliteMirror {
  private readonly sql: SqlStorageLike;
  private readonly p: string;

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

  private ensureSchema(): void {
    this.sql.exec(`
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

      CREATE TABLE IF NOT EXISTS ${this.t("recent_mutations")} (
        fingerprint TEXT PRIMARY KEY,
        entity_id TEXT NOT NULL,
        expires_at INTEGER NOT NULL
      );

      CREATE TABLE IF NOT EXISTS ${this.t("leases")} (
        entity_id TEXT PRIMARY KEY,
        holder_id TEXT NOT NULL,
        acquired_at INTEGER NOT NULL,
        expires_at INTEGER NOT NULL
      );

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
    `);
  }

  upsertEntity(row: {
    kind: string;
    id: string;
    identifier?: string | null;
    team_key?: string | null;
    updated_at?: string | null;
    json_payload: string;
    nowMs?: number;
  }): void {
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
      row.identifier ?? null,
      row.team_key ? row.team_key.toUpperCase() : null,
      row.updated_at ?? null,
      row.json_payload,
      now,
    );
  }

  removeEntity(kind: string, id: string): void {
    this.sql.exec(`DELETE FROM ${this.t("entities")} WHERE kind = ? AND id = ?`, kind, id);
  }

  removeEntityByIdentifier(kind: string, identifier: string): void {
    this.sql.exec(
      `DELETE FROM ${this.t("entities")} WHERE kind = ? AND UPPER(identifier) = ?`,
      kind,
      identifier.toUpperCase(),
    );
  }

  getIssue(idOrIdentifier: string): Record<string, unknown> | null {
    const upper = idOrIdentifier.toUpperCase();
    const rows = this.sql
      .exec(
        `SELECT json_payload FROM ${this.t("entities")}
         WHERE kind = 'issue' AND (id = ? OR UPPER(identifier) = ?)
         LIMIT 1`,
        idOrIdentifier,
        upper,
      )
      .toArray();
    const first = rows[0];
    if (!first || typeof first.json_payload !== "string") return null;
    return JSON.parse(first.json_payload) as Record<string, unknown>;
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
    this.sql.exec(`DELETE FROM ${this.t("recent_mutations")} WHERE expires_at <= ?`, nowMs);
    this.sql.exec(
      `INSERT OR REPLACE INTO ${this.t("recent_mutations")} (fingerprint, entity_id, expires_at) VALUES (?, ?, ?)`,
      fingerprint,
      entityId,
      nowMs + ttlMs,
    );
  }

  /** Returns true if this webhook fingerprint matches our own recent mutation (and consumes it). */
  consumeSelfEcho(fingerprint: string, nowMs = Date.now()): boolean {
    this.sql.exec(`DELETE FROM ${this.t("recent_mutations")} WHERE expires_at <= ?`, nowMs);
    const rows = this.sql
      .exec(
        `SELECT fingerprint FROM ${this.t("recent_mutations")} WHERE fingerprint = ? LIMIT 1`,
        fingerprint,
      )
      .toArray();
    if (rows.length === 0) return false;
    this.sql.exec(`DELETE FROM ${this.t("recent_mutations")} WHERE fingerprint = ?`, fingerprint);
    return true;
  }

  /** Atomic single-threaded DO SQLite lease acquisition (prevents multi-session race conditions). */
  claimLease(entityId: string, holderId: string, ttlMs = 300_000, nowMs = Date.now()): LeaseResult {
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

    const expiresAt = nowMs + ttlMs;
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
    this.sql.exec(
      `UPDATE ${this.t("reviews")} SET status = 'applied', applied_at = ? WHERE review_id = ?`,
      nowMs,
      reviewId,
    );
  }

  stats(): { entities: number; active_leases: number; events: number; pending_reviews: number } {
    const now = Date.now();
    const e = Number(
      this.sql.exec(`SELECT COUNT(*) AS c FROM ${this.t("entities")}`).toArray()[0]?.c ?? 0,
    );
    const l = Number(
      this.sql
        .exec(`SELECT COUNT(*) AS c FROM ${this.t("leases")} WHERE expires_at > ?`, now)
        .toArray()[0]?.c ?? 0,
    );
    const ev = Number(
      this.sql.exec(`SELECT COUNT(*) AS c FROM ${this.t("events")}`).toArray()[0]?.c ?? 0,
    );
    const rv = Number(
      this.sql
        .exec(`SELECT COUNT(*) AS c FROM ${this.t("reviews")} WHERE status = 'pending'`)
        .toArray()[0]?.c ?? 0,
    );
    return { entities: e, active_leases: l, events: ev, pending_reviews: rv };
  }
}
