export const MICROINVEST_SOURCE_ID = 'microinvest';
// Three connector intervals: a single delayed poll must not make the whole
// mapped catalog briefly unavailable, while a stopped connector still fails
// closed within a bounded time.
export const DEFAULT_EXTERNAL_INVENTORY_MAX_AGE_SECONDS = 15 * 60;
export const EXTERNAL_INVENTORY_NOW_SQL = "strftime('%Y-%m-%dT%H:%M:%fZ', 'now')";

const safeInteger = (value, field, { min = Number.MIN_SAFE_INTEGER } = {}) => {
  const parsed = Number(value);
  if (!Number.isSafeInteger(parsed) || parsed < min) {
    throw new TypeError(`${field} must be a safe integer${min === 0 ? ' greater than or equal to zero' : ''}`);
  }
  return parsed;
};

const safeAdd = (left, right, field) => {
  const value = left + right;
  if (!Number.isSafeInteger(value)) throw new RangeError(`${field} exceeds the safe integer range`);
  return value;
};

const sqlAlias = (value, field) => {
  const alias = String(value || '');
  if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(alias)) throw new TypeError(`${field} must be a SQL identifier`);
  return alias;
};

export function calculateExternalInventory({ reportedOnHand, reserved = 0 }) {
  const reported = safeInteger(reportedOnHand, 'reportedOnHand', { min: 0 });
  const reservedUnits = safeInteger(reserved, 'reserved', { min: 0 });
  return {
    reportedOnHand: reported,
    reserved: reservedUnits,
    effectiveOnHand: reported,
    shadowOnHand: Math.max(reservedUnits, reported),
    available: Math.max(0, reported - reservedUnits),
    reservedShortfall: Math.max(0, reservedUnits - reported),
  };
}

export function externalInventoryCutover({ currentOnHand, reportedOnHand, reserved = 0 }) {
  const current = safeInteger(currentOnHand, 'currentOnHand', { min: 0 });
  const reported = safeInteger(reportedOnHand, 'reportedOnHand', { min: 0 });
  const reservedUnits = safeInteger(reserved, 'reserved', { min: 0 });
  if (current < reservedUnits) throw new RangeError('currentOnHand cannot be lower than reserved');
  return {
    ...calculateExternalInventory({ reportedOnHand: reported, reserved: reservedUnits }),
    previousOnHand: current,
    cutoverDelta: safeAdd(reported, -current, 'reportedOnHand - currentOnHand'),
  };
}

export function isExternalInventorySourceFresh(source, now = new Date()) {
  if (String(source?.status || '') !== 'fresh') return false;
  const expiresAt = Date.parse(String(source?.expiresAt ?? source?.expires_at ?? ''));
  const nowTime = now instanceof Date ? now.getTime() : new Date(now).getTime();
  return Number.isFinite(expiresAt) && Number.isFinite(nowTime) && expiresAt > nowTime;
}

export function externalInventoryEffectiveOnHandSql(mappingAlias = 'source_product') {
  const mapping = sqlAlias(mappingAlias, 'mappingAlias');
  return `${mapping}.reported_on_hand`;
}

export function externalInventoryShadowOnHandSql({
  inventoryAlias = 'i',
  mappingAlias = 'source_product',
} = {}) {
  const inventory = sqlAlias(inventoryAlias, 'inventoryAlias');
  const effective = externalInventoryEffectiveOnHandSql(mappingAlias);
  return `MAX(COALESCE(${inventory}.reserved, 0), ${effective})`;
}

export function externalInventoryAvailableSql({
  inventoryAlias = 'i',
  mappingAlias = 'source_product',
  sourceAlias = 'inventory_source',
  nowSql = EXTERNAL_INVENTORY_NOW_SQL,
} = {}) {
  const inventory = sqlAlias(inventoryAlias, 'inventoryAlias');
  const mapping = sqlAlias(mappingAlias, 'mappingAlias');
  const source = sqlAlias(sourceAlias, 'sourceAlias');
  const effective = externalInventoryEffectiveOnHandSql(mapping);
  return `CASE
    WHEN ${mapping}.product_id IS NULL
      THEN MAX(0, COALESCE(${inventory}.on_hand, 0) - COALESCE(${inventory}.reserved, 0))
    WHEN ${source}.status = 'fresh'
      AND ${source}.expires_at IS NOT NULL
      AND ${source}.expires_at > ${nowSql}
      AND ${mapping}.last_snapshot_id = ${source}.last_snapshot_id
      THEN MAX(0, ${effective} - COALESCE(${inventory}.reserved, 0))
    ELSE 0
  END`;
}

export function externalInventoryJoinsSql({
  productAlias = 'p',
  mappingAlias = 'source_product',
  sourceAlias = 'inventory_source',
} = {}) {
  const product = sqlAlias(productAlias, 'productAlias');
  const mapping = sqlAlias(mappingAlias, 'mappingAlias');
  const source = sqlAlias(sourceAlias, 'sourceAlias');
  return `LEFT JOIN inventory_source_products ${mapping} ON ${mapping}.product_id = ${product}.id
  LEFT JOIN inventory_sources ${source} ON ${source}.id = ${mapping}.source_id`;
}

