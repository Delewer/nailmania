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
the Windows .NET Framework already present on Windows 11. The client installer
uses the prebuilt artifact and verifies its SHA-256 instead of compiling source
on the shop PC.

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
safe local `dry-run` mode is used. The service loop sends HTTP only when
`transmitEnabled` is explicitly `true`; a missing setting defaults to `false`.

## First installation

1. In an elevated PowerShell window run `./install.ps1 -SkipSecretPrompt`. It
   installs the service **stopped and manual-start**, uses the virtual account
   `NT SERVICE\NailmaniaStockSync`, and protects
   `C:\ProgramData\Nailmania\StockSync` with restrictive ACLs. `-ValidateOnly`
   checks the package and planned paths without changing Windows.
2. With explicit owner approval, run `sql/grant-readonly.sql` in SSMS, then run
   `sql/audit-readonly.sql` and require `PASS`. These scripts change only
   security metadata, grant `SELECT` on exactly nine required columns, deny
   DML/EXECUTE across the database, and audit the service login's effective
   inherited permissions.
3. Test the real virtual service identity, not the elevated interactive user:
   run `./local-dry-run.ps1`. It starts
   `sc.exe start NailmaniaStockSync local-dry-run`, waits for the service to
   return to `Stopped`, and validates the newest
   `C:\ProgramData\Nailmania\StockSync\logs\stocksync-YYYYMMDD.log` entry.
   Require exactly one new `snapshot.dry_run` and no `snapshot.failed`. This
   one-shot mode performs SQL reads but cannot send HTTP, even if
   `transmitEnabled` is `true`.
4. Configure the HMAC secret with `& "$env:ProgramFiles\Nailmania Stock Sync\Nailmania.StockSync.exe" configure-secrets --config "$env:ProgramData\Nailmania\StockSync\config.json"`, then run the separately explicit network test with
   `sc.exe start NailmaniaStockSync server-dry-run-once`. Wait for
   `Stopped` again and require one new `snapshot.sent` entry. Review its server
   counts for received, matched, changed, unknown, inactive/deleted matches,
   missing active site products, and source values below website reservations.
5. Reconcile those counts with the physical shop and website. Only after the
   owner accepts them, change `transmitEnabled` to `true` and start the normal
   service loop. Until then leave the service stopped and manual-start.

Interactive `doctor`, `dry-run`, and `once` are useful for troubleshooting, but
they use the logged-in user's SQL token. They do not prove the permissions or
results of `NT SERVICE\NailmaniaStockSync` and are not substitutes for the two
service-identity one-shot checks above. `server-dry-run-once` is the only SCM
start argument that deliberately sends while `transmitEnabled` is `false`.

The service polls no faster than every 300 seconds while the endpoint is
dry-run-only. `uninstall.ps1` preserves encrypted secrets/config/logs unless the
explicit destructive `-RemoveData` switch is supplied.

## Updating an existing stopped service

Run these commands from the extracted update package in an elevated PowerShell
window:

```powershell
.\update.ps1 -ValidatePackageOnly
.\update.ps1 -ValidateOnly
.\update.ps1
```

The updater requires the exact stopped/manual service definition, verifies the
EXE and EXE.config hashes, preserves `config.json`, encrypted secrets, and logs,
and retains the previous binary pair under `Program Files` as a pending rollback.
It never starts the service.

Next run only the service-identity local test:

```powershell
.\local-dry-run.ps1
```

After the service returns to `Stopped`, require one new `snapshot.dry_run`, no
`snapshot.failed`, and no HTTP fields in the log. If accepted, remove the pending
rollback explicitly with `./rollback.ps1 -ConfirmUpdate`. If the test fails, run
`./rollback.ps1`; it restores the previous EXE and EXE.config while leaving the
service stopped and preserving all ProgramData files. A second update is refused
while a rollback decision is pending.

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
