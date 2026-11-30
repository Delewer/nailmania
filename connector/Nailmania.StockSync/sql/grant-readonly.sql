/*
  Run only after explicit approval. This changes SQL security metadata but never
  modifies Microinvest business data. Install the stopped Windows service first.

  The server-login phase is intentionally separate from the database transaction:
  a login created inside a transaction cannot be used until that transaction is
  committed. If the database phase fails, it rolls back without granting NAIL
  access; the harmless server login can be reused on the next run.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

USE [master];
DECLARE @principal sysname = N'NT SERVICE\NailmaniaStockSync';

IF DB_ID(N'NAIL') IS NULL
  THROW 51000, N'Database NAIL not found.', 1;

IF SUSER_ID(@principal) IS NULL
  CREATE LOGIN [NT SERVICE\NailmaniaStockSync] FROM WINDOWS;

IF NOT EXISTS (
  SELECT 1
  FROM sys.server_principals
  WHERE name = @principal
    AND type = N'U'
    AND is_disabled = 0
)
  THROW 51001, N'Existing principal is not an enabled Windows login.', 1;

IF EXISTS (
  SELECT 1
  FROM sys.server_role_members AS rm
  JOIN sys.server_principals AS member
    ON member.principal_id = rm.member_principal_id
  WHERE member.name = @principal
) OR EXISTS (
  SELECT 1
  FROM sys.server_permissions AS permission
  JOIN sys.server_principals AS grantee
    ON grantee.principal_id = permission.grantee_principal_id
  WHERE grantee.name = @principal
)
  THROW 51002, N'Login has an unexpected server role or direct server permission.', 1;

IF EXISTS (
  SELECT 1
  FROM sys.databases
  WHERE name = N'NAIL'
    AND owner_sid = SUSER_SID(@principal)
)
  THROW 51003, N'Service login must not own NAIL.', 1;
GO

USE [NAIL];
SET NOCOUNT ON;
SET XACT_ABORT ON;
DECLARE @principal sysname = N'NT SERVICE\NailmaniaStockSync';

BEGIN TRY
  BEGIN TRANSACTION;

  IF USER_ID(@principal) IS NULL
    CREATE USER [NT SERVICE\NailmaniaStockSync]
      FOR LOGIN [NT SERVICE\NailmaniaStockSync];

  IF NOT EXISTS (
    SELECT 1
    FROM sys.database_principals
    WHERE name = @principal
      AND type = N'U'
      AND sid = SUSER_SID(@principal)
  )
    THROW 51004, N'Database user type or SID does not match the login.', 1;

  IF EXISTS (
    SELECT 1
    FROM sys.database_role_members AS rm
    JOIN sys.database_principals AS member
      ON member.principal_id = rm.member_principal_id
    WHERE member.name = @principal
  )
    THROW 51005, N'Database user has an unexpected role.', 1;

  GRANT CONNECT TO [NT SERVICE\NailmaniaStockSync];

  -- Database-wide deny wins over grants inherited from Windows groups/roles
  -- (except sysadmin/owner, which the preflight and audit reject).
  DENY INSERT, UPDATE, DELETE TO [NT SERVICE\NailmaniaStockSync];
  DENY EXECUTE TO [NT SERVICE\NailmaniaStockSync];

  GRANT SELECT ON OBJECT::dbo.Goods
    (ID, Code, Deleted) TO [NT SERVICE\NailmaniaStockSync];
  GRANT SELECT ON OBJECT::dbo.Store
    (ObjectID, GoodID, Qtty) TO [NT SERVICE\NailmaniaStockSync];
  GRANT SELECT ON OBJECT::dbo.Objects
    (ID, Name, Deleted) TO [NT SERVICE\NailmaniaStockSync];

  -- Fail closed unless the direct ACL is exactly five database permissions
  -- plus the nine approved column SELECT grants.
  DECLARE @expected TABLE (
    class int NOT NULL,
    major_id int NOT NULL,
    minor_id int NOT NULL,
    permission_name nvarchar(128) NOT NULL,
    state char(1) NOT NULL,
    PRIMARY KEY (class, major_id, minor_id, permission_name)
  );

  INSERT @expected (class, major_id, minor_id, permission_name, state)
  VALUES
    (0, 0, 0, N'CONNECT', N'G'),
    (0, 0, 0, N'INSERT', N'D'),
    (0, 0, 0, N'UPDATE', N'D'),
    (0, 0, 0, N'DELETE', N'D'),
    (0, 0, 0, N'EXECUTE', N'D');

  INSERT @expected (class, major_id, minor_id, permission_name, state)
  SELECT 1, object_info.object_id, column_info.column_id, N'SELECT', N'G'
  FROM (VALUES
    (N'dbo', N'Goods', N'ID'),
    (N'dbo', N'Goods', N'Code'),
    (N'dbo', N'Goods', N'Deleted'),
    (N'dbo', N'Store', N'ObjectID'),
    (N'dbo', N'Store', N'GoodID'),
    (N'dbo', N'Store', N'Qtty'),
    (N'dbo', N'Objects', N'ID'),
    (N'dbo', N'Objects', N'Name'),
    (N'dbo', N'Objects', N'Deleted')
  ) AS required(schema_name, object_name, column_name)
  JOIN sys.schemas AS schema_info
    ON schema_info.name = required.schema_name
  JOIN sys.objects AS object_info
    ON object_info.schema_id = schema_info.schema_id
   AND object_info.name = required.object_name
   AND object_info.type = N'U'
  JOIN sys.columns AS column_info
    ON column_info.object_id = object_info.object_id
   AND column_info.name = required.column_name;

  IF (SELECT COUNT(*) FROM @expected) <> 14
    THROW 51006, N'Required table or column set changed.', 1;

  IF EXISTS (
    SELECT class, major_id, minor_id, permission_name, state
    FROM sys.database_permissions
    WHERE grantee_principal_id = USER_ID(@principal)
    EXCEPT
    SELECT class, major_id, minor_id, permission_name, state
    FROM @expected
  ) OR EXISTS (
    SELECT class, major_id, minor_id, permission_name, state
    FROM @expected
    EXCEPT
    SELECT class, major_id, minor_id, permission_name, state
    FROM sys.database_permissions
    WHERE grantee_principal_id = USER_ID(@principal)
  )
    THROW 51007, N'Direct ACL is not exactly the hardened allowlist.', 1;

  COMMIT TRANSACTION;

  SELECT @principal AS principal,
         N'permissions_configured' AS result,
         N'9 columns readable; database DML and EXECUTE denied' AS permission_summary;
END TRY
BEGIN CATCH
  IF XACT_STATE() <> 0
    ROLLBACK TRANSACTION;
  THROW;
END CATCH;
