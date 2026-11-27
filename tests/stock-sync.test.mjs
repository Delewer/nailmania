import test from 'node:test';
import assert from 'node:assert/strict';
import { createHmac } from 'node:crypto';
import { createStockSyncSignature, stockSyncCanonical } from '../functions/_lib/stock-sync-auth.js';
import { onRequestPost } from '../functions/api/internal/stock-sync.js';
import { SqliteD1 } from './helpers/sqlite-d1.mjs';

const schema = `
  CREATE TABLE products (
    id INTEGER PRIMARY KEY,
    catalog_key TEXT NOT NULL UNIQUE,
    sku TEXT NOT NULL COLLATE NOCASE UNIQUE,
    is_active INTEGER NOT NULL DEFAULT 1,
    deleted_at TEXT
  );
  CREATE TABLE inventory (
    product_id INTEGER NOT NULL,
    warehouse_id INTEGER NOT NULL,
    on_hand INTEGER NOT NULL,
    reserved INTEGER NOT NULL,
    PRIMARY KEY (product_id, warehouse_id)
  );
`;
const secret = 'stock-sync-test-secret-at-least-32-bytes';
const agentId = 'microinvest-magazin-1';
const sourceId = 'microinvest';
const pathname = '/api/internal/stock-sync';

test('stock sync canonical HMAC stays byte-compatible with the Windows connector', () => {
  const canonical = stockSyncCanonical({
    agentId,
    pathname,
    timestamp: '1795780800',
    nonce: '12345678-1234-4123-8123-123456789abc',
    bodyDigest: 'a'.repeat(64),
  });
  assert.equal(
    createHmac('sha256', secret).update(canonical, 'utf8').digest('hex'),
    '085038628484e7d6af98012858829c5d3fbd6d1cc6a51b54322e8dca4b8894cd',
  );
});

function setup() {
  const db = new SqliteD1(schema);
  const product = db.sqlite.prepare('INSERT INTO products (id, catalog_key, sku) VALUES (?, ?, ?)');
  const inventory = db.sqlite.prepare('INSERT INTO inventory (product_id, warehouse_id, on_hand, reserved) VALUES (?, 1, ?, ?)');
  product.run(1, 'T0001', 'T0001'); inventory.run(1, 5, 2);
  product.run(2, 'T0002', 'T0002'); inventory.run(2, 0, 0);
  product.run(3, 'T0003', 'T0003'); inventory.run(3, 4, 0);
  return db;
}

async function signedContext(db, body, options = {}) {
  const raw = JSON.stringify(body);
  const bodyBytes = new TextEncoder().encode(raw);
  const timestamp = String(options.timestamp || Math.floor(Date.now() / 1000));
  const nonce = options.nonce || crypto.randomUUID();
  const signature = await createStockSyncSignature({
    secret: options.secret || secret,
    agentId,
    pathname,
    timestamp,
    nonce,
    bodyBytes,
  });
  return {
    env: {
      DB: db,
      ENVIRONMENT: 'production',
      STOCK_SYNC_HMAC_SECRET: secret,
      STOCK_SYNC_AGENT_ID: agentId,
      STOCK_SYNC_SOURCE_ID: sourceId,
    },
    request: new Request(`https://nailmania.example${pathname}`, {
      method: 'POST',
      headers: {
        'content-type': 'application/json',
        'x-nm-stock-agent': agentId,
        'x-nm-stock-timestamp': timestamp,
        'x-nm-stock-nonce': nonce,
        'x-nm-stock-signature': options.signature || signature,
      },
      body: raw,
    }),
  };
}

const snapshot = (overrides = {}) => ({
  version: 1,
  sourceId,
  snapshotId: crypto.randomUUID(),
  observedAt: new Date().toISOString(),
  mode: 'dry-run',
  items: [
    { sku: 'T0001', stock: 3 },
    { sku: 't0002', stock: 0 },
    { sku: 'EXTERNAL-1', stock: 8 },
  ],
  ...overrides,
});

test('signed dry-run compares source stock without mutating inventory', async (t) => {
  const db = setup();
  t.after(() => db.close());
  const before = db.sqlite.prepare('SELECT product_id, on_hand, reserved FROM inventory ORDER BY product_id').all();
  const response = await onRequestPost(await signedContext(db, snapshot()));
  assert.equal(response.status, 200);
  const payload = await response.json();
  assert.equal(payload.applied, false);
  assert.deepEqual(payload.counts, {
    received: 3,
    matched: 2,
    changed: 1,
    unchanged: 1,
    unknown: 1,
    inactiveOrDeletedMatches: 0,
    missingActiveSiteProducts: 1,
    belowReserved: 0,
  });
  assert.equal(payload.samples.changed[0].cutoverOnHandDelta, -2);
  assert.deepEqual(db.sqlite.prepare('SELECT product_id, on_hand, reserved FROM inventory ORDER BY product_id').all(), before);
});

test('dry-run reports existing inactive or deleted SKU matches as anomalies', async (t) => {
  const db = setup();
  t.after(() => db.close());
  db.sqlite.prepare('UPDATE products SET is_active = 0 WHERE id = 1').run();
  const response = await onRequestPost(await signedContext(db, snapshot({
    items: [{ sku: 'T0001', stock: 5 }],
  })));
  assert.equal(response.status, 200);
  const payload = await response.json();
  assert.equal(payload.counts.matched, 1);
  assert.equal(payload.counts.inactiveOrDeletedMatches, 1);
  assert.deepEqual(payload.samples.inactiveOrDeleted, ['T0001']);
});

test('stock sync rejects a changed body signature and an expired request', async (t) => {
  const db = setup();
  t.after(() => db.close());
  const invalid = await onRequestPost(await signedContext(db, snapshot(), { signature: '0'.repeat(64) }));
  assert.equal(invalid.status, 401);
  assert.equal((await invalid.json()).error.code, 'STOCK_SYNC_UNAUTHORIZED');

  const expired = await onRequestPost(await signedContext(db, snapshot(), {
    timestamp: Math.floor(Date.now() / 1000) - 301,
  }));
  assert.equal(expired.status, 401);
  assert.equal((await expired.json()).error.code, 'STOCK_SYNC_REQUEST_EXPIRED');
});

test('stock sync rejects duplicate, fractional and apply payloads before database changes', async (t) => {
  const db = setup();
  t.after(() => db.close());
  const duplicate = snapshot({ items: [{ sku: 'T0001', stock: 2 }, { sku: 't0001', stock: 2 }] });
  let response = await onRequestPost(await signedContext(db, duplicate));
  assert.equal(response.status, 422);
  assert.equal((await response.json()).error.code, 'DUPLICATE_STOCK_SKU');

  response = await onRequestPost(await signedContext(db, snapshot({ items: [{ sku: 'T0001', stock: 1.5 }] })));
  assert.equal(response.status, 422);
  assert.equal((await response.json()).error.code, 'INVALID_STOCK_ITEM');

  response = await onRequestPost(await signedContext(db, snapshot({ mode: 'apply' })));
  assert.equal(response.status, 409);
  assert.equal((await response.json()).error.code, 'STOCK_SYNC_APPLY_DISABLED');
  assert.equal(db.sqlite.prepare('SELECT on_hand FROM inventory WHERE product_id = 1').get().on_hand, 5);
});

test('stock sync never coerces signed payload fields into quantities or protocol values', async (t) => {
  const db = setup();
  t.after(() => db.close());
  for (const stock of [null, false, true, '0', '7']) {
    const response = await onRequestPost(await signedContext(db, snapshot({
      items: [{ sku: 'T0001', stock }],
    })));
    assert.equal(response.status, 422, `stock=${JSON.stringify(stock)}`);
    assert.equal((await response.json()).error.code, 'INVALID_STOCK_ITEM');
  }

  const response = await onRequestPost(await signedContext(db, snapshot({ version: '1' })));
  assert.equal(response.status, 422);
  assert.equal((await response.json()).error.code, 'UNSUPPORTED_STOCK_SNAPSHOT');
});

test('production stock sync fails closed when its secret or exact agent is not configured', async (t) => {
  const db = setup();
  t.after(() => db.close());

  const missingAgent = await signedContext(db, snapshot());
  delete missingAgent.env.STOCK_SYNC_AGENT_ID;
  let response = await onRequestPost(missingAgent);
  assert.equal(response.status, 503);
  assert.equal((await response.json()).error.code, 'STOCK_SYNC_NOT_CONFIGURED');

  const missingSecret = await signedContext(db, snapshot());
  delete missingSecret.env.STOCK_SYNC_HMAC_SECRET;
  response = await onRequestPost(missingSecret);
  assert.equal(response.status, 503);
  assert.equal((await response.json()).error.code, 'STOCK_SYNC_NOT_CONFIGURED');

  const wrongAgent = await signedContext(db, snapshot());
  wrongAgent.env.STOCK_SYNC_AGENT_ID = 'different-agent';
  response = await onRequestPost(wrongAgent);
  assert.equal(response.status, 401);
  assert.equal((await response.json()).error.code, 'STOCK_SYNC_UNAUTHORIZED');
});

