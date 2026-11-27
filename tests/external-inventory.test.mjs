import test from 'node:test';
import assert from 'node:assert/strict';
import {
  calculateExternalInventory,
  externalInventoryAvailableSql,
  externalInventoryCutover,
  externalInventoryEffectiveOnHandSql,
  externalInventoryJoinsSql,
  externalInventoryShadowOnHandSql,
  isExternalInventorySourceFresh,
} from '../functions/_lib/external-inventory.js';
import { fullSchema } from './helpers/full-schema.mjs';
import { SqliteD1 } from './helpers/sqlite-d1.mjs';

test('cutover reports the exact visible change instead of hiding it in a permanent adjustment', () => {
  assert.deepEqual(externalInventoryCutover({
    currentOnHand: 8,
    reportedOnHand: 11,
    reserved: 2,
  }), {
    reportedOnHand: 11,
    reserved: 2,
    effectiveOnHand: 11,
    shadowOnHand: 11,
    available: 9,
    reservedShortfall: 0,
    previousOnHand: 8,
    cutoverDelta: 3,
  });
});

test('a Microinvest receipt is the only permanent online-order stock decrease', () => {
  const beforeReceipt = calculateExternalInventory({ reportedOnHand: 10, reserved: 2 });
  const afterReceipt = calculateExternalInventory({ reportedOnHand: 8, reserved: 2 });
  const completed = calculateExternalInventory({ reportedOnHand: 8, reserved: 0 });

  assert.equal(beforeReceipt.available, 8);
  assert.equal(afterReceipt.available, 6);
  assert.equal(completed.available, 8);
});

test('website reservation is temporary and never changes source on-hand', () => {
  const reserved = calculateExternalInventory({ reportedOnHand: 10, reserved: 2 });
  const cancelled = calculateExternalInventory({ reportedOnHand: 10, reserved: 0 });
  assert.deepEqual(
    { effective: reserved.effectiveOnHand, available: reserved.available },
    { effective: 10, available: 8 },
  );
  assert.equal(cancelled.available, 10);
});

test('effective stock clamps at zero while the shadow row still protects reservations', () => {
  assert.deepEqual(calculateExternalInventory({
    reportedOnHand: 1,
    reserved: 2,
  }), {
    reportedOnHand: 1,
    reserved: 2,
    effectiveOnHand: 1,
    shadowOnHand: 2,
    available: 0,
    reservedShortfall: 1,
  });
});

test('external inventory math rejects fractional, negative physical and unsafe values', () => {
  assert.throws(() => calculateExternalInventory({ reportedOnHand: -1 }), /reportedOnHand/);
  assert.throws(() => calculateExternalInventory({ reportedOnHand: 1.5 }), /reportedOnHand/);
  assert.throws(() => externalInventoryCutover({ currentOnHand: 1, reportedOnHand: 1, reserved: 2 }), /lower than reserved/);
});

test('freshness requires both fresh status and an expiry strictly in the future', () => {
  const now = new Date('2026-11-27T12:00:00.000Z');
  assert.equal(isExternalInventorySourceFresh({ status: 'fresh', expiresAt: '2026-11-27T12:05:00.000Z' }, now), true);
  assert.equal(isExternalInventorySourceFresh({ status: 'fresh', expiresAt: now.toISOString() }, now), false);
  assert.equal(isExternalInventorySourceFresh({ status: 'error', expiresAt: '2026-11-27T12:05:00.000Z' }, now), false);
  assert.equal(isExternalInventorySourceFresh({ status: 'fresh', expiresAt: 'invalid' }, now), false);
});

test('SQL fragments keep manual stock and fail closed for stale mapped stock', () => {
  assert.equal(
    externalInventoryEffectiveOnHandSql('mapping'),
    'mapping.reported_on_hand',
  );
  assert.equal(
    externalInventoryShadowOnHandSql({ inventoryAlias: 'inv', mappingAlias: 'mapping' }),
    'MAX(COALESCE(inv.reserved, 0), mapping.reported_on_hand)',
  );
  const available = externalInventoryAvailableSql({
    inventoryAlias: 'inv', mappingAlias: 'mapping', sourceAlias: 'source', nowSql: '?',
  });
  assert.match(available, /mapping\.product_id IS NULL[\s\S]*inv\.on_hand/);
  assert.match(available, /source\.status = 'fresh'/);
  assert.match(available, /source\.expires_at > \?/);
  assert.match(available, /mapping\.last_snapshot_id = source\.last_snapshot_id/);
  assert.match(available, /ELSE 0/);
  assert.equal(
    externalInventoryJoinsSql({ productAlias: 'product', mappingAlias: 'mapping', sourceAlias: 'source' }),
    'LEFT JOIN inventory_source_products mapping ON mapping.product_id = product.id\n  LEFT JOIN inventory_sources source ON source.id = mapping.source_id',
  );
  assert.throws(() => externalInventoryEffectiveOnHandSql('mapping; DROP TABLE inventory'), /SQL identifier/);
});

test('migration seeds the source and enforces stable case-insensitive one-product mappings', (t) => {
  const db = new SqliteD1(fullSchema);
  t.after(() => db.close());
  db.sqlite.exec(`
    INSERT INTO categories (id, slug, name_ro) VALUES ('cat', 'cat', 'Categorie');
    INSERT INTO products (id, catalog_key, sku, slug, category_id, name_ro, price)
    VALUES (1, 'SKU-1', 'SKU-1', 'sku-1', 'cat', 'Produs 1', 10),
           (2, 'SKU-2', 'SKU-2', 'sku-2', 'cat', 'Produs 2', 20);
    INSERT INTO inventory (product_id, warehouse_id, on_hand, reserved)
    VALUES (1, 1, 8, 2), (2, 1, 4, 0);
  `);

  assert.deepEqual(
    { ...db.sqlite.prepare("SELECT id, status, last_item_count FROM inventory_sources WHERE id = 'microinvest'").get() },
    { id: 'microinvest', status: 'uninitialized', last_item_count: 0 },
  );
  db.sqlite.prepare(`
    INSERT INTO inventory_source_products (
      source_id, source_sku, product_id, reported_on_hand,
      last_snapshot_id, last_observed_at
    ) VALUES ('microinvest', 'SKU-1', 1, 11, 'snapshot-1', '2026-11-27T12:00:00.000Z')
  `).run();
  assert.throws(() => db.sqlite.prepare(`
    INSERT INTO inventory_source_products (
      source_id, source_sku, product_id, reported_on_hand, last_snapshot_id, last_observed_at
    ) VALUES ('microinvest', 'sku-1', 2, 4, 'snapshot-2', '2026-11-27T12:01:00.000Z')
  `).run(), /UNIQUE constraint failed/);
  assert.throws(() => db.sqlite.prepare(`
    INSERT INTO inventory_source_products (
      source_id, source_sku, product_id, reported_on_hand, last_snapshot_id, last_observed_at
    ) VALUES ('microinvest', ' SKU-2 ', 2, 4, 'snapshot-2', '2026-11-27T12:01:00.000Z')
  `).run(), /CHECK constraint failed/);
  assert.throws(() => db.sqlite.prepare(`
    INSERT INTO inventory_source_products (
      source_id, source_sku, product_id, reported_on_hand, last_snapshot_id, last_observed_at
    ) VALUES ('microinvest', 'SKU-2', 2, 1.5, 'snapshot-2', '2026-11-27T12:01:00.000Z')
  `).run(), /CHECK constraint failed/);

  const availableSql = externalInventoryAvailableSql({
    inventoryAlias: 'inventory', mappingAlias: 'source_product', sourceAlias: 'inventory_source', nowSql: '?',
  });
  const joinsSql = externalInventoryJoinsSql({
    productAlias: 'product', mappingAlias: 'source_product', sourceAlias: 'inventory_source',
  });
  const availability = db.sqlite.prepare(`
    SELECT product.id, ${availableSql} AS available
    FROM products product
    JOIN inventory inventory ON inventory.product_id = product.id AND inventory.warehouse_id = 1
    ${joinsSql}
    ORDER BY product.id
  `);
  assert.deepEqual(
    availability.all('2026-11-27T12:00:00.000Z').map((row) => ({ ...row })),
    [{ id: 1, available: 0 }, { id: 2, available: 4 }],
  );
  db.sqlite.exec(`
    UPDATE inventory_sources
    SET status = 'fresh', expires_at = '2026-11-27T12:05:00.000Z', last_snapshot_id = 'snapshot-1'
    WHERE id = 'microinvest'
  `);
  assert.deepEqual(
    availability.all('2026-11-27T12:00:00.000Z').map((row) => ({ ...row })),
    [{ id: 1, available: 9 }, { id: 2, available: 4 }],
  );

  db.sqlite.exec(`
    UPDATE inventory_sources
    SET expires_at = '2999-01-01T00:00:00.000Z'
    WHERE id = 'microinvest';
    UPDATE inventory SET reserved = 3 WHERE product_id = 1 AND warehouse_id = 1;
  `);
  assert.deepEqual(
    { ...db.sqlite.prepare('SELECT on_hand, reserved, available, shadow_on_hand, source_fresh FROM inventory_effective WHERE product_id = 1').get() },
    { on_hand: 11, reserved: 3, available: 8, shadow_on_hand: 11, source_fresh: 1 },
  );
  db.sqlite.exec("UPDATE inventory_sources SET status = 'stale' WHERE id = 'microinvest'");
  assert.throws(
    () => db.sqlite.exec('UPDATE inventory SET reserved = 4 WHERE product_id = 1 AND warehouse_id = 1'),
    /external inventory unavailable/,
  );
  db.sqlite.exec('UPDATE inventory SET reserved = 1 WHERE product_id = 2 AND warehouse_id = 1');
  assert.deepEqual(
    { ...db.sqlite.prepare('SELECT available, source_fresh FROM inventory_effective WHERE product_id = 2').get() },
    { available: 3, source_fresh: 1 },
  );

  db.sqlite.exec("INSERT INTO inventory_sources (id, name) VALUES ('second', 'Second source')");
  assert.throws(() => db.sqlite.prepare(`
    INSERT INTO inventory_source_products (
      source_id, source_sku, product_id, reported_on_hand, last_snapshot_id, last_observed_at
    ) VALUES ('second', 'OTHER', 1, 8, 'snapshot-3', '2026-11-27T12:02:00.000Z')
  `).run(), /UNIQUE constraint failed/);
});

test('sync run audit constraints reject invalid digests, counts and summaries', (t) => {
  const db = new SqliteD1(fullSchema);
  t.after(() => db.close());
  const base = `
    INSERT INTO inventory_sync_runs (
      source_id, snapshot_id, mode, status, payload_sha256,
      observed_at, item_count, summary_json
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
  `;
  db.sqlite.prepare(base).run(
    'microinvest', 'snapshot-ok', 'dry_run', 'validated', 'a'.repeat(64),
    '2026-11-27T12:00:00.000Z', 2937, '{"matched":1200}',
  );
  assert.throws(() => db.sqlite.prepare(base).run(
    'microinvest', 'snapshot-bad-digest', 'apply', 'applied', 'XYZ',
    '2026-11-27T12:00:00.000Z', 1, '{}',
  ), /CHECK constraint failed/);
  assert.throws(() => db.sqlite.prepare(base).run(
    'microinvest', 'snapshot-bad-summary', 'apply', 'applied', 'b'.repeat(64),
    '2026-11-27T12:00:00.000Z', 1, '{',
  ), /CHECK constraint failed/);
  assert.throws(() => db.sqlite.prepare(base).run(
    'microinvest', 'snapshot-bad-count', 'apply', 'applied', 'c'.repeat(64),
    '2026-11-27T12:00:00.000Z', -1, '{}',
  ), /CHECK constraint failed/);
});

