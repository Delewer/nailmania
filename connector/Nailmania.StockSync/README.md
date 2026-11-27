# Nailmania Stock Sync

Windows service that reads physical stock from the local Microinvest `NAIL`
database and sends a signed **server-side dry-run** to Nailmania. It never
writes to Microinvest. Apply mode is intentionally absent until the website's
external-stock reconciliation is separately approved and released.

## Read-only source

The only business-data query is parameterized and uses `ObjectID = 2`:

```sql
SELECT g.ID, g.Code, COALESCE(SUM(s.Qtty), 0)
FROM dbo.Goods AS g
LEFT JOIN dbo.Store AS s ON s.GoodID = g.ID AND s.ObjectID = @objectId
WHERE ISNULL(g.Deleted, 0) = 0
GROUP BY g.ID, g.Code;
```

Before every snapshot the connector also verifies that object 2 exists, is not
deleted, and is named `MAGAZIN`. Blank, duplicate, malformed, fractional,
negative, or over-1,000,000 quantities reject the complete snapshot.

## Build and test

No NuGet/runtime installation is required on the shop PC. The executable uses
the Windows .NET Framework already present on Windows 11.

```powershell
./build.ps1
./test.ps1
```

Artifacts are written to the ignored `artifacts` directory. `self-test` covers
normalization, fail-closed validation, DPAPI, stock-only serialization, UUIDv4,
and a fixed HMAC vector shared with the JavaScript endpoint.

## Commands

```text
Nailmania.StockSync.exe dry-run             local SQL read; no HTTP
Nailmania.StockSync.exe doctor              SELECT/read-only permission check
Nailmania.StockSync.exe once                one signed server dry-run POST
Nailmania.StockSync.exe service             Windows Service loop (5 min minimum)
Nailmania.StockSync.exe configure-secrets   hidden prompt + DPAPI LocalMachine
Nailmania.StockSync.exe self-test            offline tests
```

Every command except `self-test` accepts `--config PATH`. With no command the
safe local `dry-run` mode is used.

## First installation

1. In an elevated PowerShell window run `./install.ps1`. It installs the service
   **stopped**, uses the virtual account `NT SERVICE\NailmaniaStockSync`, and
   protects `C:\ProgramData\Nailmania\StockSync` with restrictive ACLs.
2. With explicit owner approval, run `sql/grant-readonly.sql` in SSMS. It changes
   only security metadata and grants column-level `SELECT`; DML/EXECUTE are
   explicitly denied.
3. Run `doctor`. It must report `Database write permission: NONE`.
4. Run the default local `dry-run` and inspect its row/anomaly counts.
5. Run `once`. Review server counts for received, matched, changed, unknown,
   inactive/deleted matches, missing active site products, and source values
   below website reservations.
6. Only after those counts are accepted, start `NailmaniaStockSync`.

The service polls no faster than every 300 seconds while the endpoint is
dry-run-only. `uninstall.ps1` preserves encrypted secrets/config/logs unless the
explicit destructive `-RemoveData` switch is supplied.

## Secrets and protocol

The SQL password is unnecessary in the recommended integrated-security setup.
The HMAC secret is entered locally, encrypted with DPAPI LocalMachine, and kept
outside Git. Secrets never appear in command-line arguments or logs.

Request headers:

```text
X-NM-Stock-Agent: microinvest-magazin-1
X-NM-Stock-Timestamp: <Unix seconds>
X-NM-Stock-Nonce: <UUID v4 with hyphens>
X-NM-Stock-Signature: <lowercase HMAC-SHA256 hex>
```

Canonical signature input:

```text
v1\n<agent-id>\nPOST\n<pathname>\n<timestamp>\n<nonce>\n<body-sha256-hex>
```

The payload contains only protocol metadata and `{sku, stock}` items. Product
names, SQL credentials, connection strings, and customer information are never
transmitted.
