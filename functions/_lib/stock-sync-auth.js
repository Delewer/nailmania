const encoder = new TextEncoder();

export const STOCK_SYNC_MAX_CLOCK_SKEW_SECONDS = 5 * 60;
export const STOCK_SYNC_SIGNATURE_VERSION = 'v1';

const LOCAL_STOCK_SYNC_SECRET = 'local-stock-sync-hmac-secret-only';
const UUID_V4 = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const AGENT_ID = /^[A-Za-z0-9][A-Za-z0-9._:-]{0,79}$/;
const HEX_SHA256 = /^[0-9a-f]{64}$/i;

export class StockSyncAuthError extends Error {
  constructor(code, message, status = 401) {
    super(message);
    this.name = 'StockSyncAuthError';
    this.code = code;
    this.status = status;
  }
}

const bytesToHex = (bytes) => [...bytes]
  .map((byte) => byte.toString(16).padStart(2, '0'))
  .join('');

const hexToBytes = (value) => {
  if (!HEX_SHA256.test(String(value || ''))) return null;
  const bytes = new Uint8Array(32);
  for (let index = 0; index < bytes.length; index += 1) {
    bytes[index] = Number.parseInt(value.slice(index * 2, index * 2 + 2), 16);
  }
  return bytes;
};

function stockSyncSecret(env) {
  const configured = String(env?.STOCK_SYNC_HMAC_SECRET || '').trim();
  if (configured.length >= 32) return configured;
  if (configured) {
    throw new StockSyncAuthError(
      'STOCK_SYNC_NOT_CONFIGURED',
      'Stock synchronization is not configured',
      503,
    );
  }
  if (env?.ENVIRONMENT === 'local') return LOCAL_STOCK_SYNC_SECRET;
  throw new StockSyncAuthError(
    'STOCK_SYNC_NOT_CONFIGURED',
    'Stock synchronization is not configured',
    503,
  );
}

function configuredAgentId(env) {
  const configured = String(env?.STOCK_SYNC_AGENT_ID || '').trim();
  if (AGENT_ID.test(configured)) return configured;
  if (env?.ENVIRONMENT === 'local' && !configured) return '';
  throw new StockSyncAuthError(
    'STOCK_SYNC_NOT_CONFIGURED',
    'Stock synchronization is not configured',
    503,
  );
}

export async function stockSyncBodyDigest(bodyBytes) {
  const digest = await crypto.subtle.digest('SHA-256', bodyBytes);
  return bytesToHex(new Uint8Array(digest));
}

export function stockSyncCanonical({ agentId, pathname, timestamp, nonce, bodyDigest }) {
  return [
    STOCK_SYNC_SIGNATURE_VERSION,
    agentId,
    'POST',
    pathname,
    timestamp,
    nonce,
    bodyDigest,
  ].join('\n');
}

// The X-NM-Stock-Signature header is the lowercase hexadecimal HMAC-SHA256
// of the canonical string. Keeping this helper public lets the Windows agent
// and endpoint share one byte-for-byte contract in tests.
export async function createStockSyncSignature({
  secret,
  agentId,
  pathname,
  timestamp,
  nonce,
  bodyBytes,
}) {
  const bodyDigest = await stockSyncBodyDigest(bodyBytes);
  const canonical = stockSyncCanonical({ agentId, pathname, timestamp, nonce, bodyDigest });
  const key = await crypto.subtle.importKey(
    'raw',
    encoder.encode(secret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const signature = await crypto.subtle.sign('HMAC', key, encoder.encode(canonical));
  return bytesToHex(new Uint8Array(signature));
}

const unauthorized = () => new StockSyncAuthError(
  'STOCK_SYNC_UNAUTHORIZED',
  'Stock synchronization authentication failed',
  401,
);

export async function authenticateStockSyncRequest({ request, env, bodyBytes, now = new Date() }) {
  const secret = stockSyncSecret(env);
  const expectedAgentId = configuredAgentId(env);
  const agentId = String(request.headers.get('x-nm-stock-agent') || '').trim();
  const timestamp = String(request.headers.get('x-nm-stock-timestamp') || '').trim();
  const nonce = String(request.headers.get('x-nm-stock-nonce') || '').trim().toLowerCase();
  const signatureHex = String(request.headers.get('x-nm-stock-signature') || '').trim().toLowerCase();
  const signature = hexToBytes(signatureHex);
  const pathname = new URL(request.url).pathname;

  if (request.method !== 'POST'
      || !AGENT_ID.test(agentId)
      || !/^[1-9]\d{9,10}$/.test(timestamp)
      || !UUID_V4.test(nonce)
      || !signature
      || (expectedAgentId && agentId !== expectedAgentId)) {
    throw unauthorized();
  }

  const bodyDigest = await stockSyncBodyDigest(bodyBytes);
  const canonical = stockSyncCanonical({ agentId, pathname, timestamp, nonce, bodyDigest });
  const key = await crypto.subtle.importKey(
    'raw',
    encoder.encode(secret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['verify'],
  );
  const valid = await crypto.subtle.verify('HMAC', key, signature, encoder.encode(canonical));
  if (!valid) throw unauthorized();

  const nowSeconds = Math.floor(new Date(now).getTime() / 1000);
  const requestSeconds = Number(timestamp);
  if (!Number.isFinite(nowSeconds)
      || Math.abs(nowSeconds - requestSeconds) > STOCK_SYNC_MAX_CLOCK_SKEW_SECONDS) {
    throw new StockSyncAuthError(
      'STOCK_SYNC_REQUEST_EXPIRED',
      'Stock synchronization request timestamp is outside the allowed window',
      401,
    );
  }

  return { agentId, timestamp: requestSeconds, nonce, bodyDigest };
}
