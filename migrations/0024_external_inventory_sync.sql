PRAGMA foreign_keys = ON;

-- Microinvest is the single authority for physical stock. A website order only
-- reserves units until the seller records its receipt in Microinvest; the
-- connector then observes that physical decrease. No website sale adjustment
-- is stored here, which prevents the same order from being subtracted twice.
CREATE TABLE inventory_sources (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'uninitialized'
    CHECK (status IN ('uninitialized', 'fresh', 'stale', 'error', 'disabled')),
  last_snapshot_id TEXT,
  last_payload_sha256 TEXT
    CHECK (last_payload_sha256 IS NULL OR (length(last_payload_sha256) = 64 AND last_payload_sha256 NOT GLOB '*[^0-9a-f]*')),
  last_observed_at TEXT,
  last_received_at TEXT,
  last_success_at TEXT,
  expires_at TEXT,
  last_item_count INTEGER NOT NULL DEFAULT 0 CHECK (last_item_count >= 0),
  last_matched_count INTEGER NOT NULL DEFAULT 0 CHECK (last_matched_count >= 0),
  last_changed_count INTEGER NOT NULL DEFAULT 0 CHECK (last_changed_count >= 0),
  last_error_code TEXT NOT NULL DEFAULT '',
  created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
  updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
);

INSERT INTO inventory_sources (id, name)
VALUES ('microinvest', 'Microinvest Warehouse Pro');

CREATE TABLE inventory_source_products (
  source_id TEXT NOT NULL REFERENCES inventory_sources(id) ON UPDATE CASCADE ON DELETE RESTRICT,
  source_sku TEXT NOT NULL COLLATE NOCASE
    CHECK (source_sku = trim(source_sku) AND length(source_sku) BETWEEN 1 AND 80),
  product_id INTEGER NOT NULL UNIQUE REFERENCES products(id) ON DELETE RESTRICT,
  reported_on_hand INTEGER NOT NULL
    CHECK (typeof(reported_on_hand) = 'integer' AND reported_on_hand >= 0),
  last_snapshot_id TEXT NOT NULL,
  last_observed_at TEXT NOT NULL,
  created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
  updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
  PRIMARY KEY (source_id, source_sku)
);

CREATE INDEX idx_inventory_source_products_source_product
ON inventory_source_products(source_id, product_id);

-- All stock consumers can use this view without treating inventory.on_hand as
-- authoritative for mapped products. The base column remains a shadow value so
-- the legacy reserved <= on_hand constraint continues to protect open orders.
CREATE VIEW inventory_effective AS
SELECT
  inventory.product_id,
  inventory.warehouse_id,
  CASE
    WHEN source_product.product_id IS NULL THEN inventory.on_hand
    ELSE source_product.reported_on_hand
  END AS on_hand,
  inventory.reserved,
  CASE
    WHEN source_product.product_id IS NULL
      THEN MAX(0, inventory.on_hand - inventory.reserved)
    WHEN inventory_source.status = 'fresh'
      AND inventory_source.expires_at IS NOT NULL
      AND inventory_source.expires_at > strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
      AND source_product.last_snapshot_id = inventory_source.last_snapshot_id
      THEN MAX(0, source_product.reported_on_hand - inventory.reserved)
    ELSE 0
  END AS available,
  inventory.on_hand AS shadow_on_hand,
  source_product.source_id,
  source_product.source_sku,
  source_product.reported_on_hand,
  CASE
    WHEN source_product.product_id IS NULL THEN 1
    WHEN inventory_source.status = 'fresh'
      AND inventory_source.expires_at IS NOT NULL
      AND inventory_source.expires_at > strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
      AND source_product.last_snapshot_id = inventory_source.last_snapshot_id
      THEN 1
    ELSE 0
  END AS source_fresh,
  inventory.updated_at
FROM inventory
LEFT JOIN inventory_source_products AS source_product
  ON source_product.product_id = inventory.product_id
LEFT JOIN inventory_sources AS inventory_source
  ON inventory_source.id = source_product.source_id;

-- The connector never writes Microinvest; its signed payload can only reach
-- this website database through the guarded endpoint. This trigger protects
-- reservation transactions: mapped stock fails closed when the source is stale
-- or no longer sufficient.
CREATE TRIGGER inventory_external_reservation_guard
BEFORE UPDATE OF reserved ON inventory
WHEN NEW.warehouse_id = 1
  AND NEW.reserved > OLD.reserved
  AND EXISTS (
    SELECT 1 FROM inventory_source_products
    WHERE product_id = NEW.product_id
  )
  AND NOT EXISTS (
    SELECT 1
    FROM inventory_source_products AS source_product
    JOIN inventory_sources AS inventory_source
      ON inventory_source.id = source_product.source_id
    WHERE source_product.product_id = NEW.product_id
      AND inventory_source.status = 'fresh'
      AND inventory_source.expires_at IS NOT NULL
      AND inventory_source.expires_at > strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
      AND source_product.last_snapshot_id = inventory_source.last_snapshot_id
      AND source_product.reported_on_hand >= NEW.reserved
  )
BEGIN
  SELECT RAISE(ABORT, 'external inventory unavailable');
END;

CREATE TRIGGER inventory_external_reservation_shadow
AFTER UPDATE OF reserved ON inventory
WHEN NEW.warehouse_id = 1
  AND EXISTS (
    SELECT 1 FROM inventory_source_products
    WHERE product_id = NEW.product_id
  )
BEGIN
  UPDATE inventory
  SET on_hand = MAX(
        NEW.reserved,
        (SELECT reported_on_hand FROM inventory_source_products WHERE product_id = NEW.product_id)
      ),
      updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
  WHERE product_id = NEW.product_id AND warehouse_id = NEW.warehouse_id;
END;

CREATE TABLE inventory_sync_runs (
  source_id TEXT NOT NULL REFERENCES inventory_sources(id) ON UPDATE CASCADE ON DELETE RESTRICT,
  snapshot_id TEXT NOT NULL,
  mode TEXT NOT NULL CHECK (mode IN ('dry_run', 'apply')),
  status TEXT NOT NULL CHECK (status IN ('received', 'validated', 'applied', 'rejected', 'failed')),
  payload_sha256 TEXT NOT NULL
    CHECK (length(payload_sha256) = 64 AND payload_sha256 NOT GLOB '*[^0-9a-f]*'),
  plan_sha256 TEXT
    CHECK (plan_sha256 IS NULL OR (length(plan_sha256) = 64 AND plan_sha256 NOT GLOB '*[^0-9a-f]*')),
  observed_at TEXT NOT NULL,
  received_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
  completed_at TEXT,
  item_count INTEGER NOT NULL CHECK (typeof(item_count) = 'integer' AND item_count >= 0),
  matched_count INTEGER NOT NULL DEFAULT 0 CHECK (typeof(matched_count) = 'integer' AND matched_count >= 0),
  changed_count INTEGER NOT NULL DEFAULT 0 CHECK (typeof(changed_count) = 'integer' AND changed_count >= 0),
  unknown_count INTEGER NOT NULL DEFAULT 0 CHECK (typeof(unknown_count) = 'integer' AND unknown_count >= 0),
  missing_count INTEGER NOT NULL DEFAULT 0 CHECK (typeof(missing_count) = 'integer' AND missing_count >= 0),
  anomaly_count INTEGER NOT NULL DEFAULT 0 CHECK (typeof(anomaly_count) = 'integer' AND anomaly_count >= 0),
  summary_json TEXT NOT NULL DEFAULT '{}' CHECK (json_valid(summary_json)),
  PRIMARY KEY (source_id, snapshot_id, mode)
);

CREATE INDEX idx_inventory_sync_runs_source_received
ON inventory_sync_runs(source_id, received_at DESC, snapshot_id);

