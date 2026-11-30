using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Security.Cryptography;
using System.Text;

namespace Nailmania.StockSync
{
    internal sealed class Logger
    {
        private readonly string _directory;
        private readonly int _retentionDays;
        private readonly object _gate = new object();

        public Logger(string directory, int retentionDays)
        {
            _directory = directory;
            _retentionDays = retentionDays;
            Directory.CreateDirectory(_directory);
            Cleanup();
        }

        public void Snapshot(string eventName, string cycleId, Snapshot snapshot, DateTime started, int? httpStatus, DryRunCounts serverCounts)
        {
            Dictionary<string, object> fields = new Dictionary<string, object>();
            fields.Add("cycleId", cycleId);
            fields.Add("rowCount", snapshot.Items.Count);
            fields.Add("positiveCount", snapshot.PositiveCount);
            fields.Add("zeroCount", snapshot.ZeroCount);
            fields.Add("snapshotPrefix", snapshot.SnapshotHash.Substring(0, 16));
            fields.Add("durationMs", (int)(DateTime.UtcNow - started).TotalMilliseconds);
            if (httpStatus.HasValue) fields.Add("httpStatus", httpStatus.Value);
            if (serverCounts != null)
            {
                fields.Add("serverReceived", serverCounts.Received);
                fields.Add("serverMatched", serverCounts.Matched);
                fields.Add("serverChanged", serverCounts.Changed);
                fields.Add("serverUnknown", serverCounts.Unknown);
                fields.Add("serverInactiveOrDeleted", serverCounts.InactiveOrDeletedMatches);
                fields.Add("serverMissingActive", serverCounts.MissingActiveSiteProducts);
                fields.Add("serverBelowReserved", serverCounts.BelowReserved);
            }
            Write("info", eventName, fields);
        }

        public void Error(string eventName, Exception error, string cycleId)
        {
            Dictionary<string, object> fields = new Dictionary<string, object>();
            if (!string.IsNullOrEmpty(cycleId)) fields.Add("cycleId", cycleId);
            fields.Add("errorType", error.GetType().Name);
            fields.Add("message", SafeText.OneLine(error.Message, 500));
            Write("error", eventName, fields);
        }

        private void Write(string level, string eventName, IDictionary<string, object> fields)
        {
            StringBuilder line = new StringBuilder("{");
            Add(line, "timestamp", DateTime.UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", CultureInfo.InvariantCulture), false);
            Add(line, "level", level, true);
            Add(line, "event", eventName, true);
            foreach (KeyValuePair<string, object> field in fields) Add(line, field.Key, field.Value, true);
            line.Append('}');
            lock (_gate)
            {
                string path = Path.Combine(_directory, "stocksync-" + DateTime.UtcNow.ToString("yyyyMMdd", CultureInfo.InvariantCulture) + ".log");
                File.AppendAllText(path, line + Environment.NewLine, new UTF8Encoding(false));
            }
            if (Environment.UserInteractive) Console.WriteLine(line.ToString());
        }

        private static void Add(StringBuilder line, string name, object value, bool comma)
        {
            if (comma) line.Append(',');
            line.Append('"').Append(Json.Escape(name)).Append("\":");
            if (value == null) line.Append("null");
            else if (value is int || value is long || value is double || value is decimal) line.Append(Convert.ToString(value, CultureInfo.InvariantCulture));
            else if (value is bool) line.Append((bool)value ? "true" : "false");
            else line.Append('"').Append(Json.Escape(Convert.ToString(value, CultureInfo.InvariantCulture))).Append('"');
        }

        private void Cleanup()
        {
            try
            {
                DateTime cutoff = DateTime.UtcNow.AddDays(-_retentionDays);
                foreach (string path in Directory.GetFiles(_directory, "stocksync-*.log"))
                    if (File.GetLastWriteTimeUtc(path) < cutoff) File.Delete(path);
            }
            catch { }
        }
    }

    internal static class SafeText
    {
        public static string OneLine(string value, int maximum)
        {
            string text = (value ?? string.Empty).Replace('\r', ' ').Replace('\n', ' ').Trim();
            return text.Length > maximum ? text.Substring(0, maximum) : text;
        }
    }

    internal static class SelfTests
    {
        private static int _passed;
        private static int _failed;

        public static int Run()
        {
            Test("valid snapshot", delegate
            {
                Snapshot value = StockValidator.Validate(new List<RawStockRow>
                {
                    new RawStockRow { SourceGoodId = 2, Sku = " B ", Quantity = 0 },
                    new RawStockRow { SourceGoodId = 1, Sku = "A", Quantity = 2.00000001 }
                }, 10);
                Assert(value.Items[0].Sku == "A" && value.Items[0].Stock == 2 && value.ZeroCount == 1, "snapshot mismatch");
            });
            Reject("blank SKU", new List<RawStockRow> { new RawStockRow { SourceGoodId = 1, Sku = " ", Quantity = 0 } });
            Reject("duplicate SKU", new List<RawStockRow>
            {
                new RawStockRow { SourceGoodId = 1, Sku = "SKU", Quantity = 1 },
                new RawStockRow { SourceGoodId = 2, Sku = "sku", Quantity = 2 }
            });
            Reject("fractional quantity", new List<RawStockRow> { new RawStockRow { SourceGoodId = 1, Sku = "A", Quantity = 1.25 } });
            Reject("negative quantity", new List<RawStockRow> { new RawStockRow { SourceGoodId = 1, Sku = "A", Quantity = -1 } });
            Test("HMAC deterministic", delegate
            {
                byte[] key = Encoding.UTF8.GetBytes("01234567890123456789012345678901");
                byte[] first = Crypto.HmacSha256(key, Encoding.UTF8.GetBytes("one"));
                byte[] same = Crypto.HmacSha256(key, Encoding.UTF8.GetBytes("one"));
                byte[] other = Crypto.HmacSha256(key, Encoding.UTF8.GetBytes("two"));
                Assert(Crypto.FixedEquals(first, same), "same HMAC differs");
                Assert(!Crypto.FixedEquals(first, other), "different HMAC matches");
            });
            Test("stock-only payload", delegate
            {
                StockSyncPayload payload = new StockSyncPayload
                {
                    Version = 1, SourceId = "microinvest", SnapshotId = "12345678-1234-4123-8123-123456789abc",
                    ObservedAt = "2026-11-27T00:00:00.000Z", Mode = "dry-run",
                    Items = new List<StockItem> { new StockItem { Sku = "SKU", Stock = 3 } }
                };
                string json = Encoding.UTF8.GetString(Json.Serialize(payload));
                Assert(json.IndexOf("ProductName", StringComparison.OrdinalIgnoreCase) < 0, "name leaked");
                Assert(json.IndexOf("sqlPassword", StringComparison.OrdinalIgnoreCase) < 0, "secret leaked");
            });
            Test("endpoint contract UUID and canonical form", delegate
            {
                string uuid = ProtocolContract.NewUuidV4();
                Guid parsed;
                Assert(Guid.TryParse(uuid, out parsed) && uuid.Length == 36 && uuid[14] == '4', "UUID is not v4 D format");
                string canonical = ProtocolContract.Canonical("microinvest-magazin-1", "/api/internal/stock-sync", "1795780800", uuid, new string('a', 64));
                Assert(canonical == "v1\nmicroinvest-magazin-1\nPOST\n/api/internal/stock-sync\n1795780800\n" + uuid + "\n" + new string('a', 64), "canonical mismatch");
            });
            Test("cross-language HMAC vector", delegate
            {
                string canonical = ProtocolContract.Canonical(
                    "microinvest-magazin-1", "/api/internal/stock-sync", "1795780800",
                    "12345678-1234-4123-8123-123456789abc", new string('a', 64));
                string actual = Crypto.Hex(Crypto.HmacSha256(
                    Encoding.UTF8.GetBytes("stock-sync-test-secret-at-least-32-bytes"),
                    Encoding.UTF8.GetBytes(canonical)));
                Assert(actual == "085038628484e7d6af98012858829c5d3fbd6d1cc6a51b54322e8dca4b8894cd", "HMAC vector mismatch");
            });
            Test("DPAPI LocalMachine", delegate
            {
                byte[] clear = Encoding.UTF8.GetBytes("self-test");
                byte[] entropy = Encoding.UTF8.GetBytes("Nailmania.StockSync.self-test");
                byte[] decoded = ProtectedData.Unprotect(ProtectedData.Protect(clear, entropy, DataProtectionScope.LocalMachine), entropy, DataProtectionScope.LocalMachine);
                Assert(Crypto.FixedEquals(clear, decoded), "DPAPI mismatch");
            });
            Test("service start modes fail closed", delegate
            {
                Assert(ServiceStartPlan.Parse(null) == ServiceStartMode.Loop, "null args must select loop mode");
                Assert(ServiceStartPlan.Parse(new string[0]) == ServiceStartMode.Loop, "empty args must select loop mode");
                Assert(ServiceStartPlan.Parse(new[] { "local-dry-run" }) == ServiceStartMode.LocalDryRun, "local one-shot mode mismatch");
                Assert(ServiceStartPlan.Parse(new[] { "SERVER-DRY-RUN-ONCE" }) == ServiceStartMode.ServerDryRunOnce, "server one-shot mode mismatch");
                Assert(!ServiceStartPlan.ShouldTransmit(ServiceStartMode.Loop, false), "disabled loop must not transmit");
                Assert(ServiceStartPlan.ShouldTransmit(ServiceStartMode.Loop, true), "enabled loop must transmit");
                Assert(!ServiceStartPlan.ShouldTransmit(ServiceStartMode.LocalDryRun, true), "local one-shot must never transmit");
                Assert(ServiceStartPlan.ShouldTransmit(ServiceStartMode.ServerDryRunOnce, false), "explicit server one-shot must transmit");
                Assert(!new Settings().TransmitEnabled, "transmission must default to disabled");
                bool rejected = false;
                try { ServiceStartPlan.Parse(new[] { "unexpected" }); }
                catch (ArgumentException) { rejected = true; }
                Assert(rejected, "unknown service start argument was accepted");
            });
            Console.WriteLine("Self-tests: " + _passed + " passed, " + _failed + " failed.");
            return _failed == 0 ? 0 : 1;
        }

        private static void Reject(string name, IList<RawStockRow> rows)
        {
            Test(name, delegate
            {
                bool rejected = false;
                try { StockValidator.Validate(rows, 100); } catch (StockValidationException) { rejected = true; }
                Assert(rejected, "invalid snapshot accepted");
            });
        }

        private static void Test(string name, Action action)
        {
            try { action(); _passed++; Console.WriteLine("PASS " + name); }
            catch (Exception error) { _failed++; Console.WriteLine("FAIL " + name + ": " + SafeText.OneLine(error.Message, 300)); }
        }

        private static void Assert(bool condition, string message) { if (!condition) throw new InvalidOperationException(message); }
    }
}
