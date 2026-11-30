/*
  Metadata-only effective-permission audit. Run after grant-readonly.sql.
  It impersonates the service login but performs no test DML and changes no data.

  Start in NAIL: the deliberately restricted login has no user/guest context in
  master, while server-level permission functions still work from NAIL.
  After PASS, the required local-dry-run service one-shot repeats these checks
  on the service's real Windows token before any network transmission.
*/
USE [NAIL];
SET NOCOUNT ON;

BEGIN TRY
  EXECUTE AS LOGIN = N'NT SERVICE\NailmaniaStockSync';

  IF DB_NAME() <> N'NAIL'
     OR USER_NAME() <> N'NT SERVICE\NailmaniaStockSync'
    THROW 51100, N'Unexpected database or user context.', 1;

  IF EXISTS (
    SELECT 1
    FROM (VALUES
      (N'sysadmin'),
      (N'securityadmin'),
      (N'serveradmin'),
      (N'setupadmin'),
      (N'processadmin'),
      (N'diskadmin'),
      (N'dbcreator'),
      (N'bulkadmin')
    ) AS role_check(role_name)
    WHERE COALESCE(IS_SRVROLEMEMBER(role_check.role_name), 1) <> 0
  ) OR COALESCE(HAS_PERMS_BY_NAME(NULL, NULL, N'CONTROL SERVER'), 1) <> 0
    THROW 51101, N'Unexpected effective server privilege.', 1;

  -- Windows service tokens normally contain Windows groups such as SERVICE or
  -- Authenticated Users. Those paths are evaluated by the effective-permission
  -- checks below; only an additional server-role token is itself disallowed.
  IF EXISTS (
    SELECT 1
    FROM sys.login_token
    WHERE type = N'SERVER ROLE'
      AND name <> N'public'
  )
    THROW 51109, N'Unexpected server role in the effective login token.', 1;

  -- CONNECT SQL and VIEW ANY DATABASE are the normal public-role baseline.
  -- Database visibility is not database access; the latter is checked below.
  IF EXISTS (
    SELECT 1
    FROM sys.fn_my_permissions(NULL, N'SERVER')
    WHERE permission_name NOT IN (N'CONNECT SQL', N'VIEW ANY DATABASE')
  )
    THROW 51110, N'Unexpected effective server permission.', 1;

  IF EXISTS (
    SELECT 1
    FROM sys.server_principals AS principal_info
    WHERE principal_info.type IN (N'S', N'U', N'G', N'C', N'K')
      AND principal_info.sid <> SUSER_SID()
      AND HAS_PERMS_BY_NAME(principal_info.name, N'LOGIN', N'IMPERSONATE') = 1
  )
    THROW 51115, N'Unexpected permission to impersonate another login.', 1;

  IF EXISTS (
    SELECT 1
    FROM sys.databases
    WHERE database_id > 4
      AND name <> N'NAIL'
      AND HAS_DBACCESS(name) = 1
  )
    THROW 51102, N'Service login can access another user database.', 1;

  IF EXISTS (
    SELECT 1
    FROM (VALUES
      (N'db_owner'),
      (N'db_accessadmin'),
      (N'db_securityadmin'),
      (N'db_ddladmin'),
      (N'db_backupoperator'),
      (N'db_datareader'),
      (N'db_datawriter'),
      (N'db_denydatareader'),
      (N'db_denydatawriter')
    ) AS role_check(role_name)
    WHERE COALESCE(IS_MEMBER(role_check.role_name), 1) <> 0
  )
    THROW 51103, N'Unexpected effective database role.', 1;

  -- Reject custom/application database roles. Windows-group and certificate
  -- tokens may be inherent to the Windows identity; their effective rights are
  -- still constrained by the scope checks below.
  IF EXISTS (
    SELECT 1
    FROM sys.user_token
    WHERE type IN (N'ROLE', N'DATABASE ROLE', N'APPLICATION ROLE')
      AND name <> N'public'
  )
    THROW 51111, N'Unexpected role in the effective database token.', 1;

  IF COALESCE(HAS_PERMS_BY_NAME(DB_NAME(), N'DATABASE', N'CONTROL'), 1) <> 0
     OR COALESCE(HAS_PERMS_BY_NAME(DB_NAME(), N'DATABASE', N'ALTER'), 1) <> 0
     OR COALESCE(HAS_PERMS_BY_NAME(DB_NAME(), N'DATABASE', N'TAKE OWNERSHIP'), 1) <> 0
     OR COALESCE(HAS_PERMS_BY_NAME(DB_NAME(), N'DATABASE', N'CREATE TABLE'), 1) <> 0
     OR COALESCE(HAS_PERMS_BY_NAME(DB_NAME(), N'DATABASE', N'CREATE VIEW'), 1) <> 0
     OR COALESCE(HAS_PERMS_BY_NAME(DB_NAME(), N'DATABASE', N'CREATE PROCEDURE'), 1) <> 0
     OR COALESCE(HAS_PERMS_BY_NAME(DB_NAME(), N'DATABASE', N'CREATE FUNCTION'), 1) <> 0
     OR COALESCE(HAS_PERMS_BY_NAME(DB_NAME(), N'DATABASE', N'SELECT'), 1) <> 0
     OR COALESCE(HAS_PERMS_BY_NAME(DB_NAME(), N'DATABASE', N'INSERT'), 1) <> 0
     OR COALESCE(HAS_PERMS_BY_NAME(DB_NAME(), N'DATABASE', N'UPDATE'), 1) <> 0
     OR COALESCE(HAS_PERMS_BY_NAME(DB_NAME(), N'DATABASE', N'DELETE'), 1) <> 0
     OR COALESCE(HAS_PERMS_BY_NAME(DB_NAME(), N'DATABASE', N'EXECUTE'), 1) <> 0
    THROW 51104, N'Unexpected effective database permission.', 1;

  -- Public normally contributes CONNECT and, on supported SQL Server
  -- versions, the two metadata-only Always Encrypted definition permissions.
  -- Everything else at database scope fails closed, including future/new
  -- ALTER/CREATE/IMPERSONATE permissions and privileges from custom roles.
  IF EXISTS (
    SELECT 1
    FROM sys.fn_my_permissions(NULL, N'DATABASE')
    WHERE permission_name NOT IN (
      N'CONNECT',
      N'VIEW ANY COLUMN ENCRYPTION KEY DEFINITION',
      N'VIEW ANY COLUMN MASTER KEY DEFINITION'
    )
  )
    THROW 51112, N'Unexpected effective database-scope permission.', 1;

  IF EXISTS (
    SELECT 1
    FROM sys.database_principals AS principal_info
    WHERE principal_info.type IN (N'S', N'U', N'G', N'C', N'K', N'E', N'X')
      AND principal_info.sid <> SUSER_SID()
      AND HAS_PERMS_BY_NAME(principal_info.name, N'USER', N'IMPERSONATE') = 1
  )
    THROW 51116, N'Unexpected permission to impersonate another database user.', 1;

  -- Column SELECT does not require a schema permission. Any effective
  -- permission on a user schema is therefore unnecessary and unsafe: ALTER
  -- on a schema, for example, can permit destructive DDL despite DML DENYs.
  IF EXISTS (
    SELECT 1
    FROM sys.schemas AS schema_info
    CROSS APPLY sys.fn_my_permissions(QUOTENAME(schema_info.name), N'SCHEMA') AS permission_info
    WHERE schema_info.name NOT IN (N'sys', N'INFORMATION_SCHEMA')
  )
    THROW 51113, N'Unexpected effective schema permission.', 1;

  DECLARE @required_selects int = (
    SELECT SUM(CASE WHEN allowed = 1 THEN 1 ELSE 0 END)
    FROM (VALUES
      (HAS_PERMS_BY_NAME(N'dbo.Goods', N'OBJECT', N'SELECT', N'ID', N'COLUMN')),
      (HAS_PERMS_BY_NAME(N'dbo.Goods', N'OBJECT', N'SELECT', N'Code', N'COLUMN')),
      (HAS_PERMS_BY_NAME(N'dbo.Goods', N'OBJECT', N'SELECT', N'Deleted', N'COLUMN')),
      (HAS_PERMS_BY_NAME(N'dbo.Store', N'OBJECT', N'SELECT', N'ObjectID', N'COLUMN')),
      (HAS_PERMS_BY_NAME(N'dbo.Store', N'OBJECT', N'SELECT', N'GoodID', N'COLUMN')),
      (HAS_PERMS_BY_NAME(N'dbo.Store', N'OBJECT', N'SELECT', N'Qtty', N'COLUMN')),
      (HAS_PERMS_BY_NAME(N'dbo.Objects', N'OBJECT', N'SELECT', N'ID', N'COLUMN')),
      (HAS_PERMS_BY_NAME(N'dbo.Objects', N'OBJECT', N'SELECT', N'Name', N'COLUMN')),
      (HAS_PERMS_BY_NAME(N'dbo.Objects', N'OBJECT', N'SELECT', N'Deleted', N'COLUMN'))
    ) AS permission_check(allowed)
  );

  IF @required_selects <> 9
    THROW 51105, N'Required column SELECT is missing.', 1;

  IF EXISTS (
    SELECT 1
    FROM sys.objects AS object_info
    JOIN sys.schemas AS schema_info
      ON schema_info.schema_id = object_info.schema_id
    JOIN sys.columns AS column_info
      ON column_info.object_id = object_info.object_id
    WHERE object_info.is_ms_shipped = 0
      AND object_info.type IN (N'U', N'V')
      AND HAS_PERMS_BY_NAME(
            QUOTENAME(schema_info.name) + N'.' + QUOTENAME(object_info.name),
            N'OBJECT', N'SELECT', column_info.name, N'COLUMN'
          ) = 1
      AND NOT (
        (schema_info.name = N'dbo' AND object_info.name = N'Goods'
          AND column_info.name IN (N'ID', N'Code', N'Deleted'))
        OR (schema_info.name = N'dbo' AND object_info.name = N'Store'
          AND column_info.name IN (N'ObjectID', N'GoodID', N'Qtty'))
        OR (schema_info.name = N'dbo' AND object_info.name = N'Objects'
          AND column_info.name IN (N'ID', N'Name', N'Deleted'))
      )
  )
    THROW 51106, N'Unexpected effective SELECT outside the allowlist.', 1;

  IF EXISTS (
    SELECT 1
    FROM sys.objects AS object_info
    JOIN sys.schemas AS schema_info
      ON schema_info.schema_id = object_info.schema_id
    JOIN sys.columns AS column_info
      ON column_info.object_id = object_info.object_id
    WHERE object_info.is_ms_shipped = 0
      AND object_info.type IN (N'U', N'V')
      AND (
        HAS_PERMS_BY_NAME(
          QUOTENAME(schema_info.name) + N'.' + QUOTENAME(object_info.name),
          N'OBJECT', N'UPDATE', column_info.name, N'COLUMN'
        ) = 1
        OR HAS_PERMS_BY_NAME(
          QUOTENAME(schema_info.name) + N'.' + QUOTENAME(object_info.name),
          N'OBJECT', N'REFERENCES', column_info.name, N'COLUMN'
        ) = 1
        OR HAS_PERMS_BY_NAME(
          QUOTENAME(schema_info.name) + N'.' + QUOTENAME(object_info.name),
          N'OBJECT', N'UNMASK', column_info.name, N'COLUMN'
        ) = 1
      )
  )
    THROW 51117, N'Unexpected effective non-allowlisted column permission.', 1;

  -- For tables/views, SELECT is checked column-by-column above. SELECT on any
  -- other user object (for example a function or synonym), or any non-SELECT
  -- object permission such as ALTER, CONTROL, EXECUTE, REFERENCES, or DML, is
  -- outside the connector allowlist.
  IF EXISTS (
    SELECT 1
    FROM sys.objects AS object_info
    JOIN sys.schemas AS schema_info
      ON schema_info.schema_id = object_info.schema_id
    CROSS APPLY sys.fn_my_permissions(
      QUOTENAME(schema_info.name) + N'.' + QUOTENAME(object_info.name),
      N'OBJECT'
    ) AS permission_info
    WHERE object_info.is_ms_shipped = 0
      AND (
        permission_info.permission_name <> N'SELECT'
        OR object_info.type NOT IN (N'U', N'V')
      )
  )
    THROW 51114, N'Unexpected effective object permission.', 1;

  IF EXISTS (
    SELECT 1
    FROM sys.objects AS object_info
    JOIN sys.schemas AS schema_info
      ON schema_info.schema_id = object_info.schema_id
    CROSS APPLY (VALUES
      (HAS_PERMS_BY_NAME(
        QUOTENAME(schema_info.name) + N'.' + QUOTENAME(object_info.name),
        N'OBJECT', N'INSERT')),
      (HAS_PERMS_BY_NAME(
        QUOTENAME(schema_info.name) + N'.' + QUOTENAME(object_info.name),
        N'OBJECT', N'UPDATE')),
      (HAS_PERMS_BY_NAME(
        QUOTENAME(schema_info.name) + N'.' + QUOTENAME(object_info.name),
        N'OBJECT', N'DELETE'))
    ) AS permission_check(allowed)
    WHERE object_info.is_ms_shipped = 0
      AND object_info.type IN (N'U', N'V')
      AND permission_check.allowed = 1
  )
    THROW 51107, N'Unexpected effective DML permission.', 1;

  IF EXISTS (
    SELECT 1
    FROM sys.objects AS object_info
    JOIN sys.schemas AS schema_info
      ON schema_info.schema_id = object_info.schema_id
    WHERE object_info.is_ms_shipped = 0
      AND object_info.type IN (N'P', N'PC', N'FN', N'IF', N'TF', N'FS', N'FT')
      AND HAS_PERMS_BY_NAME(
            QUOTENAME(schema_info.name) + N'.' + QUOTENAME(object_info.name),
            N'OBJECT', N'EXECUTE'
          ) = 1
  )
    THROW 51108, N'Unexpected effective EXECUTE permission.', 1;

  REVERT;
  SELECT N'PASS' AS hardened_readonly_audit,
         N'only 9 columns readable; no other database, schema, or object rights' AS result;
END TRY
BEGIN CATCH
  IF SUSER_SNAME() = N'NT SERVICE\NailmaniaStockSync'
    REVERT;
  THROW;
END CATCH;
