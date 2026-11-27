import { authenticateStockSyncRequest } from '../../_lib/stock-sync-auth.js';
import { buildStockDryRun, normalizeStockSnapshot } from '../../_lib/stock-sync.js';
import {
  handleApiError,
  json,
  parseJsonBytes,
  readBoundedBytes,
  requireDatabase,
  requireJsonContentType,
} from '../../_lib/http.js';

export const STOCK_SYNC_MAX_BODY_BYTES = 768 * 1024;

export async function onRequestPost(context) {
  try {
    requireJsonContentType(context.request);
    const bodyBytes = await readBoundedBytes(context.request, { maxBytes: STOCK_SYNC_MAX_BODY_BYTES });
    const auth = await authenticateStockSyncRequest({
      request: context.request,
      env: context.env,
      bodyBytes,
    });
    const body = parseJsonBytes(bodyBytes, {
      requireObject: true,
      invalidMessage: 'Stock snapshot body must be valid JSON',
    });
    const snapshot = normalizeStockSnapshot(body, {
      expectedSourceId: String(context.env?.STOCK_SYNC_SOURCE_ID || 'microinvest'),
    });
    const db = requireDatabase(context.env);
    const dryRun = await buildStockDryRun(db, snapshot);
    return json({
      ok: true,
      applied: false,
      mode: 'dry-run',
      snapshot: {
        id: snapshot.snapshotId,
        sourceId: snapshot.sourceId,
        observedAt: snapshot.observedAt,
        digest: auth.bodyDigest,
      },
      ...dryRun,
    }, 200, { 'cache-control': 'no-store' });
  } catch (error) {
    return handleApiError(error);
  }
}

