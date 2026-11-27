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
        public bool HasWrite;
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
  HAS_PERMS_BY_NAME(N'dbo.Goods', N'OBJECT', N'INSERT'),
  HAS_PERMS_BY_NAME(N'dbo.Goods', N'OBJECT', N'UPDATE'),
  HAS_PERMS_BY_NAME(N'dbo.Goods', N'OBJECT', N'DELETE'),
  HAS_PERMS_BY_NAME(N'dbo.Store', N'OBJECT', N'INSERT'),
  HAS_PERMS_BY_NAME(N'dbo.Store', N'OBJECT', N'UPDATE'),
  HAS_PERMS_BY_NAME(N'dbo.Store', N'OBJECT', N'DELETE'),
  HAS_PERMS_BY_NAME(N'dbo.Objects', N'OBJECT', N'INSERT'),
  HAS_PERMS_BY_NAME(N'dbo.Objects', N'OBJECT', N'UPDATE'),
  HAS_PERMS_BY_NAME(N'dbo.Objects', N'OBJECT', N'DELETE'),
  HAS_PERMS_BY_NAME(DB_NAME(), N'DATABASE', N'EXECUTE');";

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
                    bool write = false;
                    for (int index = 0; index < 9; index++) select = select && Convert.ToInt32(reader.GetValue(index), CultureInfo.InvariantCulture) == 1;
                    for (int index = 9; index < 19; index++) write = write || Convert.ToInt32(reader.GetValue(index), CultureInfo.InvariantCulture) == 1;
                    return new PermissionReport { RequiredSelect = select, HasWrite = write };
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
