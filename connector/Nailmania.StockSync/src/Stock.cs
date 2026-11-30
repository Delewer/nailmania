using System;
using System.Collections.Generic;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;

namespace Nailmania.StockSync
{
    internal sealed class RawStockRow
    {
        public int SourceGoodId;
        public string Sku;
        public double Quantity;
    }

    [System.Runtime.Serialization.DataContract]
    internal sealed class StockItem
    {
        [System.Runtime.Serialization.DataMember(Name = "sku", Order = 1)] public string Sku { get; set; }
        [System.Runtime.Serialization.DataMember(Name = "stock", Order = 2)] public int Stock { get; set; }
    }

    internal sealed class Snapshot
    {
        public List<StockItem> Items;
        public string SnapshotHash;
        public int ZeroCount;
        public int PositiveCount;
    }

    internal sealed class StockValidationException : Exception
    {
        public StockValidationException(string message) : base(message) { }
    }

    internal static class StockValidator
    {
        private const double Tolerance = 0.000001d;
        private static readonly Regex SkuPattern = new Regex("^[A-Z0-9][A-Z0-9._-]{0,79}$", RegexOptions.CultureInvariant);

        public static Snapshot Validate(IList<RawStockRow> rows, int maxRows)
        {
            if (rows == null || rows.Count == 0) throw new StockValidationException("source snapshot is empty");
            if (rows.Count > maxRows) throw new StockValidationException("source snapshot exceeds maxRows");
            Dictionary<string, int> seen = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
            List<StockItem> items = new List<StockItem>(rows.Count);
            int zero = 0;
            int positive = 0;
            for (int index = 0; index < rows.Count; index++)
            {
                RawStockRow row = rows[index];
                string sku = (row.Sku ?? string.Empty).Normalize(NormalizationForm.FormKC).Trim().ToUpperInvariant();
                if (sku.Length == 0) throw new StockValidationException("blank SKU at source row " + (index + 1).ToString(CultureInfo.InvariantCulture));
                if (!SkuPattern.IsMatch(sku)) throw new StockValidationException("SKU does not match the endpoint contract");
                if (seen.ContainsKey(sku)) throw new StockValidationException("duplicate SKU in source snapshot");
                seen.Add(sku, row.SourceGoodId);
                if (double.IsNaN(row.Quantity) || double.IsInfinity(row.Quantity)) throw new StockValidationException("non-finite quantity in source snapshot");
                if (row.Quantity < -Tolerance) throw new StockValidationException("negative quantity in source snapshot");
                double rounded = Math.Round(row.Quantity, 0, MidpointRounding.AwayFromZero);
                if (Math.Abs(row.Quantity - rounded) > Tolerance) throw new StockValidationException("non-integer quantity in source snapshot");
                if (rounded > 1000000d) throw new StockValidationException("quantity exceeds endpoint maximum 1000000");
                int stock = rounded < 0 ? 0 : Convert.ToInt32(rounded, CultureInfo.InvariantCulture);
                if (stock == 0) zero++; else positive++;
                items.Add(new StockItem { Sku = sku, Stock = stock });
            }
            items.Sort(delegate(StockItem left, StockItem right) { return StringComparer.OrdinalIgnoreCase.Compare(left.Sku, right.Sku); });
            StringBuilder canonical = new StringBuilder();
            foreach (StockItem item in items)
            {
                canonical.Append(item.Sku).Append('\0').Append(item.Stock.ToString(CultureInfo.InvariantCulture)).Append('\n');
            }
            return new Snapshot
            {
                Items = items,
                SnapshotHash = Crypto.Hex(Crypto.Sha256(Encoding.UTF8.GetBytes(canonical.ToString()))),
                ZeroCount = zero,
                PositiveCount = positive
            };
        }
    }

    internal sealed class PermissionReport
    {
        public bool RequiredSelect;
        public bool HasUnexpectedPermissions;
    }

    internal sealed class SqlStockReader
    {
        private const string StockSql = @"
SELECT
    g.ID AS SourceGoodId,
    g.Code AS SKU,
    COALESCE(SUM(s.Qtty), 0) AS Stock
FROM dbo.Goods AS g
LEFT JOIN dbo.Store AS s
    ON s.GoodID = g.ID
   AND s.ObjectID = @objectId
WHERE ISNULL(g.Deleted, 0) = 0
GROUP BY g.ID, g.Code
ORDER BY g.Code, g.ID;";

        private const string PermissionSql = @"
SET NOCOUNT ON;
DECLARE @unsafe bit = 0;

-- Reject custom roles. Windows service tokens normally contain unavoidable
-- Windows groups, so those identities are allowed here; any permissions they
-- contribute are still caught by the effective-permission allowlists below.
IF EXISTS (
  SELECT 1
  FROM sys.login_token
  WHERE type = N'SERVER ROLE'
    AND name <> N'public'
) SET @unsafe = 1;

IF EXISTS (
  SELECT 1
  FROM sys.user_token
  WHERE type IN (N'ROLE', N'DATABASE ROLE', N'APPLICATION ROLE')
    AND name <> N'public'
) SET @unsafe = 1;

-- CONNECT SQL and VIEW ANY DATABASE are the normal public-role baseline.
IF EXISTS (
  SELECT 1
  FROM sys.fn_my_permissions(NULL, N'SERVER')
  WHERE permission_name NOT IN (N'CONNECT SQL', N'VIEW ANY DATABASE')
) SET @unsafe = 1;

-- A granular IMPERSONATE grant on another login can bypass otherwise narrow
-- database permissions without appearing in the server-scope list above.
IF EXISTS (
  SELECT 1
  FROM sys.server_principals AS principal_info
  WHERE principal_info.type IN (N'S', N'U', N'G', N'C', N'K')
    AND principal_info.sid <> SUSER_SID()
    AND HAS_PERMS_BY_NAME(principal_info.name, N'LOGIN', N'IMPERSONATE') = 1
) SET @unsafe = 1;

IF EXISTS (
  SELECT 1
  FROM sys.databases
  WHERE database_id > 4
    AND name <> DB_NAME()
    AND HAS_DBACCESS(name) = 1
) SET @unsafe = 1;

-- Public can also contribute two metadata-only Always Encrypted definition
-- permissions on supported SQL Server versions. No other database-scope
-- permission is required by the connector.
IF EXISTS (
  SELECT 1
  FROM sys.fn_my_permissions(NULL, N'DATABASE')
  WHERE permission_name NOT IN (
    N'CONNECT',
    N'VIEW ANY COLUMN ENCRYPTION KEY DEFINITION',
    N'VIEW ANY COLUMN MASTER KEY DEFINITION'
  )
) SET @unsafe = 1;

-- Likewise reject granular impersonation of another database principal.
IF EXISTS (
  SELECT 1
  FROM sys.database_principals AS principal_info
  WHERE principal_info.type IN (N'S', N'U', N'G', N'C', N'K', N'E', N'X')
    AND principal_info.sid <> SUSER_SID()
    AND HAS_PERMS_BY_NAME(principal_info.name, N'USER', N'IMPERSONATE') = 1
) SET @unsafe = 1;

-- The allowlisted column grants require no schema-level permission.
IF EXISTS (
  SELECT 1
  FROM sys.schemas AS schema_info
  CROSS APPLY sys.fn_my_permissions(
    QUOTENAME(schema_info.name), N'SCHEMA'
  ) AS permission_info
  WHERE schema_info.name NOT IN (N'sys', N'INFORMATION_SCHEMA')
) SET @unsafe = 1;

-- Reject SELECT on any non-table/view user object and every non-SELECT user
-- object permission (ALTER, CONTROL, EXECUTE, DML, REFERENCES, and so on).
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
) SET @unsafe = 1;

-- Table/view SELECT is checked column-by-column so an object/schema/database
-- grant cannot silently widen the nine-column allowlist.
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
) SET @unsafe = 1;

-- Object-level inspection can miss a permission granted on only one column.
-- UPDATE, REFERENCES, and UNMASK are the additional column permissions
-- supported by SQL Server, so reject all three on every visible user column.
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
) SET @unsafe = 1;

SELECT
  HAS_PERMS_BY_NAME(N'dbo.Goods', N'OBJECT', N'SELECT', N'ID', N'COLUMN'),
  HAS_PERMS_BY_NAME(N'dbo.Goods', N'OBJECT', N'SELECT', N'Code', N'COLUMN'),
  HAS_PERMS_BY_NAME(N'dbo.Goods', N'OBJECT', N'SELECT', N'Deleted', N'COLUMN'),
  HAS_PERMS_BY_NAME(N'dbo.Store', N'OBJECT', N'SELECT', N'ObjectID', N'COLUMN'),
  HAS_PERMS_BY_NAME(N'dbo.Store', N'OBJECT', N'SELECT', N'GoodID', N'COLUMN'),
  HAS_PERMS_BY_NAME(N'dbo.Store', N'OBJECT', N'SELECT', N'Qtty', N'COLUMN'),
  HAS_PERMS_BY_NAME(N'dbo.Objects', N'OBJECT', N'SELECT', N'ID', N'COLUMN'),
  HAS_PERMS_BY_NAME(N'dbo.Objects', N'OBJECT', N'SELECT', N'Name', N'COLUMN'),
  HAS_PERMS_BY_NAME(N'dbo.Objects', N'OBJECT', N'SELECT', N'Deleted', N'COLUMN'),
  @unsafe;";

        private readonly Settings _settings;
        private readonly Secrets _secrets;

        public SqlStockReader(Settings settings, Secrets secrets) { _settings = settings; _secrets = secrets; }

        public List<RawStockRow> Read()
        {
            List<RawStockRow> rows = new List<RawStockRow>();
            using (SqlConnection connection = new SqlConnection(ConnectionString()))
            using (SqlCommand command = new SqlCommand(StockSql, connection))
            {
                command.CommandTimeout = _settings.CommandTimeoutSeconds;
                command.Parameters.Add("@objectId", SqlDbType.Int).Value = _settings.ObjectId;
                connection.Open();
                ValidateObject(connection);
                using (SqlDataReader reader = command.ExecuteReader(CommandBehavior.SequentialAccess | CommandBehavior.SingleResult))
                {
                    while (reader.Read())
                    {
                        if (rows.Count > _settings.MaxRows) break;
                        rows.Add(new RawStockRow
                        {
                            SourceGoodId = Convert.ToInt32(reader.GetValue(0), CultureInfo.InvariantCulture),
                            Sku = reader.IsDBNull(1) ? string.Empty : Convert.ToString(reader.GetValue(1), CultureInfo.InvariantCulture),
                            Quantity = reader.IsDBNull(2) ? 0d : Convert.ToDouble(reader.GetValue(2), CultureInfo.InvariantCulture)
                        });
                    }
                }
            }
            return rows;
        }

        public PermissionReport InspectPermissions()
        {
            using (SqlConnection connection = new SqlConnection(ConnectionString()))
            using (SqlCommand command = new SqlCommand(PermissionSql, connection))
            {
                command.CommandTimeout = _settings.CommandTimeoutSeconds;
                connection.Open();
                using (SqlDataReader reader = command.ExecuteReader(CommandBehavior.SingleRow))
                {
                    if (!reader.Read()) throw new InvalidOperationException("permission query returned no row");
                    bool select = true;
                    bool unexpected = false;
                    for (int index = 0; index < 9; index++) select = select && Convert.ToInt32(reader.GetValue(index), CultureInfo.InvariantCulture) == 1;
                    for (int index = 9; index < reader.FieldCount; index++) unexpected = unexpected || Convert.ToInt32(reader.GetValue(index), CultureInfo.InvariantCulture) == 1;
                    return new PermissionReport { RequiredSelect = select, HasUnexpectedPermissions = unexpected };
                }
            }
        }

        private void ValidateObject(SqlConnection connection)
        {
            const string sql = "SELECT Name, Deleted FROM dbo.Objects WHERE ID = @objectId;";
            using (SqlCommand command = new SqlCommand(sql, connection))
            {
                command.CommandTimeout = _settings.CommandTimeoutSeconds;
                command.Parameters.Add("@objectId", SqlDbType.Int).Value = _settings.ObjectId;
                using (SqlDataReader reader = command.ExecuteReader(CommandBehavior.SingleRow))
                {
                    if (!reader.Read()) throw new StockValidationException("configured ObjectID does not exist");
                    string name = reader.IsDBNull(0) ? string.Empty : Convert.ToString(reader.GetValue(0), CultureInfo.InvariantCulture).Trim();
                    int deleted = reader.IsDBNull(1) ? 0 : Convert.ToInt32(reader.GetValue(1), CultureInfo.InvariantCulture);
                    if (deleted != 0) throw new StockValidationException("configured warehouse object is deleted");
                    if (!string.Equals(name, _settings.ExpectedObjectName, StringComparison.OrdinalIgnoreCase))
                        throw new StockValidationException("configured ObjectID does not match expectedObjectName");
                }
            }
        }

        private string ConnectionString()
        {
            SqlConnectionStringBuilder builder = new SqlConnectionStringBuilder();
            builder.DataSource = _settings.SqlServer;
            builder.InitialCatalog = _settings.Database;
            builder.IntegratedSecurity = _settings.IntegratedSecurity;
            builder.ConnectTimeout = _settings.ConnectTimeoutSeconds;
            builder.ApplicationIntent = ApplicationIntent.ReadOnly;
            builder.MultipleActiveResultSets = false;
            builder.Encrypt = _settings.EncryptSqlConnection;
            builder.TrustServerCertificate = _settings.TrustSqlServerCertificate;
            builder.PersistSecurityInfo = false;
            builder.Pooling = true;
            builder.MaxPoolSize = 1;
            if (!_settings.IntegratedSecurity)
            {
                builder.UserID = _settings.SqlUser;
                builder.Password = _secrets == null ? null : _secrets.SqlPassword;
            }
            return builder.ConnectionString;
        }
    }
}
