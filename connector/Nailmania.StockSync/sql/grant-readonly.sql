/*
  Run only after explicit approval. This changes SQL security metadata but never
  modifies Microinvest business data. Install the stopped Windows service first.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

USE [master];
IF SUSER_ID(N'NT SERVICE\NailmaniaStockSync') IS NULL
  CREATE LOGIN [NT SERVICE\NailmaniaStockSync] FROM WINDOWS;

USE [NAIL];
IF USER_ID(N'NT SERVICE\NailmaniaStockSync') IS NULL
  CREATE USER [NT SERVICE\NailmaniaStockSync] FOR LOGIN [NT SERVICE\NailmaniaStockSync];

GRANT CONNECT TO [NT SERVICE\NailmaniaStockSync];
GRANT SELECT ON OBJECT::dbo.Goods (ID, Code, Deleted) TO [NT SERVICE\NailmaniaStockSync];
GRANT SELECT ON OBJECT::dbo.Store (ObjectID, GoodID, Qtty) TO [NT SERVICE\NailmaniaStockSync];
GRANT SELECT ON OBJECT::dbo.Objects (ID, Name, Deleted) TO [NT SERVICE\NailmaniaStockSync];
DENY INSERT, UPDATE, DELETE ON OBJECT::dbo.Goods TO [NT SERVICE\NailmaniaStockSync];
DENY INSERT, UPDATE, DELETE ON OBJECT::dbo.Store TO [NT SERVICE\NailmaniaStockSync];
DENY INSERT, UPDATE, DELETE ON OBJECT::dbo.Objects TO [NT SERVICE\NailmaniaStockSync];
DENY EXECUTE TO [NT SERVICE\NailmaniaStockSync];

SELECT N'NT SERVICE\NailmaniaStockSync' AS principal,
       N'column-level SELECT only; DML and EXECUTE denied' AS permission_summary;
