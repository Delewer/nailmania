const SKU_PATTERN = /^[A-Z0-9][A-Z0-9._-]{0,79}$/;
const ID_PATTERN = /^[A-Za-z0-9][A-Za-z0-9._:-]{0,79}$/;
const UUID_V4 = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

export const STOCK_SYNC_MAX_ITEMS = 5000;
export const STOCK_SYNC_QUERY_CHUNK_SIZE = 90;
export const STOCK_SYNC_SAMPLE_LIMIT = 20;

export class StockSyncError extends Error {
  constructor(code, message, status = 422, details) {
    super(message);
    this.name = 'StockSyncError';
    this.code = code;
    this.status = status;
    this.details = details;
  }
}

const normalizedSku = (value) => String(value ?? '')
  .normalize('NFKC')
  .trim()
  .toUpperCase();

const isoDate = (value, field) => {
  const text = String(value || '').trim();
  const parsed = new Date(text);
  if (!text || Number.isNaN(parsed.getTime()) || parsed.toISOString() !== text) {
    throw new StockSyncError('INVALID_STOCK_SNAPSHOT', `${field} must be an ISO-8601 UTC timestamp`, 422, { field });
  }
  return parsed;
};

export function normalizeStockSnapshot(value, { expectedSourceId, now = new Date() } = {}) {
  if (!value || Array.isArray(value) || typeof value !== 'object') {
    throw new StockSyncError('INVALID_STOCK_SNAPSHOT', 'Stock snapshot must be a JSON object');
  }
  if (value.version !== 1) {
    throw new StockSyncError('UNSUPPORTED_STOCK_SNAPSHOT', 'Stock snapshot version is not supported', 422, { field: 'version' });
  }
  const sourceId = typeof value.sourceId === 'string' ? value.sourceId.trim() : '';
  if (!ID_PATTERN.test(sourceId) || (expectedSourceId && sourceId !== expectedSourceId)) {
    throw new StockSyncError('INVALID_STOCK_SNAPSHOT', 'sourceId is not configured for this endpoint', 422, { field: 'sourceId' });
  }
  const snapshotId = typeof value.snapshotId === 'string' ? value.snapshotId.trim().toLowerCase() : '';
  if (!UUID_V4.test(snapshotId)) {
    throw new StockSyncError('INVALID_STOCK_SNAPSHOT', 'snapshotId must be a UUID v4', 422, { field: 'snapshotId' });
  }
  const mode = typeof value.mode === 'string' ? value.mode.trim() : '';
  if (mode !== 'dry-run') {
    throw new StockSyncError(
      'STOCK_SYNC_APPLY_DISABLED',
      'Stock synchronization apply mode is not enabled yet',
      409,
      { mode: mode || null },
    );
  }
  const observedAt = isoDate(value.observedAt, 'observedAt');
  const current = new Date(now);
  if (Number.isNaN(current.getTime())) throw new TypeError('normalizeStockSnapshot requires a valid now value');
  const ageMs = current.getTime() - observedAt.getTime();
  if (ageMs < -5 * 60 * 1000 || ageMs > 60 * 60 * 1000) {
    throw new StockSyncError(
      'STALE_STOCK_SNAPSHOT',
      'Stock snapshot observation time is outside the allowed window',
      409,
      { observedAt: observedAt.toISOString() },
    );
  }
  if (!Array.isArray(value.items) || value.items.length < 1 || value.items.length > STOCK_SYNC_MAX_ITEMS) {
    throw new StockSyncError(
      'INVALID_STOCK_ITEMS',
      `Stock snapshot must contain from 1 to ${STOCK_SYNC_MAX_ITEMS} items`,
      422,
      { field: 'items' },
    );
  }

  const seen = new Set();
  const items = value.items.map((entry, index) => {
    const sku = typeof entry?.sku === 'string' ? normalizedSku(entry.sku) : '';
    if (!SKU_PATTERN.test(sku)) {
      throw new StockSyncError('INVALID_STOCK_ITEM', 'Every stock item needs a valid SKU', 422, { index, field: 'sku' });
    }
    if (seen.has(sku)) {
      throw new StockSyncError('DUPLICATE_STOCK_SKU', 'A stock snapshot may contain each SKU only once', 422, { index, sku });
    }
    seen.add(sku);
    const stock = entry?.stock;
    if (typeof stock !== 'number' || !Number.isSafeInteger(stock) || stock < 0 || stock > 1_000_000) {
      throw new StockSyncError(
        'INVALID_STOCK_ITEM',
        'Every stock quantity must be an integer from 0 to 1000000',
        422,
        { index, sku, field: 'stock' },
      );
    }
    return { sku, stock };
  }).sort((left, right) => left.sku.localeCompare(right.sku, 'en'));

  return {
    version: 1,
    sourceId,
    snapshotId,
    observedAt: observedAt.toISOString(),
    mode,
    items,
  };
}

const chunks = (items, size) => {
  const result = [];
  for (let offset = 0; offset < items.length; offset += size) result.push(items.slice(offset, offset + size));
  return result;
};

export async function buildStockDryRun(db, snapshot) {
  const productRows = [];
  for (const group of chunks(snapshot.items, STOCK_SYNC_QUERY_CHUNK_SIZE)) {
    const placeholders = group.map(() => '?').join(', ');
    const result = await db.prepare(`
      SELECT p.id, p.sku, p.catalog_key, p.is_active, p.deleted_at,
             COALESCE(i.on_hand, 0) AS on_hand,
             COALESCE(i.reserved, 0) AS reserved
      FROM products p
      LEFT JOIN inventory i ON i.product_id = p.id AND i.warehouse_id = 1
      WHERE p.sku COLLATE NOCASE IN (${placeholders})
    `).bind(...group.map((item) => item.sku)).all();
    productRows.push(...(result.results || []));
  }

  const bySku = new Map(productRows.map((row) => [normalizedSku(row.sku), row]));
  const incoming = new Set(snapshot.items.map((item) => item.sku));
  const unknown = [];
  const changed = [];
  const belowReserved = [];
  const inactiveOrDeleted = [];
  let matched = 0;
  let unchanged = 0;
  let inactiveOrDeletedMatches = 0;
  for (const item of snapshot.items) {
    const row = bySku.get(item.sku);
    if (!row) {
      if (unknown.length < STOCK_SYNC_SAMPLE_LIMIT) unknown.push(item.sku);
      continue;
    }
    matched += 1;
    if (Number(row.is_active) !== 1 || row.deleted_at) {
      inactiveOrDeletedMatches += 1;
      if (inactiveOrDeleted.length < STOCK_SYNC_SAMPLE_LIMIT) inactiveOrDeleted.push(item.sku);
    }
    const onHand = Number(row.on_hand || 0);
    const reserved = Number(row.reserved || 0);
    if (item.stock === onHand) unchanged += 1;
    else if (changed.length < STOCK_SYNC_SAMPLE_LIMIT) {
      changed.push({
        sku: item.sku,
        siteOnHand: onHand,
        sourceOnHand: item.stock,
        cutoverOnHandDelta: item.stock - onHand,
      });
    }
    if (item.stock < reserved && belowReserved.length < STOCK_SYNC_SAMPLE_LIMIT) {
      belowReserved.push({ sku: item.sku, sourceOnHand: item.stock, reserved });
    }
  }

  const activeResult = await db.prepare(`
    SELECT sku FROM products
    WHERE is_active = 1 AND deleted_at IS NULL AND TRIM(sku) <> ''
    ORDER BY sku COLLATE NOCASE
  `).all();
  const missing = [];
  let missingCount = 0;
  for (const row of activeResult.results || []) {
    const sku = normalizedSku(row.sku);
    if (!incoming.has(sku)) {
      missingCount += 1;
      if (missing.length < STOCK_SYNC_SAMPLE_LIMIT) missing.push(sku);
    }
  }

  return {
    counts: {
      received: snapshot.items.length,
      matched,
      changed: matched - unchanged,
      unchanged,
      unknown: snapshot.items.length - matched,
      inactiveOrDeletedMatches,
      missingActiveSiteProducts: missingCount,
      belowReserved: snapshot.items.filter((item) => {
        const row = bySku.get(item.sku);
        return row && item.stock < Number(row.reserved || 0);
      }).length,
    },
    samples: { unknown, inactiveOrDeleted, missing, changed, belowReserved },
  };
}

