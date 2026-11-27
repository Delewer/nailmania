using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Runtime.Serialization;
using System.Runtime.Serialization.Json;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace Nailmania.StockSync
{
    [DataContract]
    internal sealed class StockSyncPayload
    {
        [DataMember(Name = "version", Order = 1)] public int Version { get; set; }
        [DataMember(Name = "sourceId", Order = 2)] public string SourceId { get; set; }
        [DataMember(Name = "snapshotId", Order = 3)] public string SnapshotId { get; set; }
        [DataMember(Name = "observedAt", Order = 4)] public string ObservedAt { get; set; }
        [DataMember(Name = "mode", Order = 5)] public string Mode { get; set; }
        [DataMember(Name = "items", Order = 6)] public List<StockItem> Items { get; set; }
    }

    [DataContract]
    internal sealed class DryRunCounts
    {
        [DataMember(Name = "received")] public int Received { get; set; }
        [DataMember(Name = "matched")] public int Matched { get; set; }
        [DataMember(Name = "changed")] public int Changed { get; set; }
        [DataMember(Name = "unchanged")] public int Unchanged { get; set; }
        [DataMember(Name = "unknown")] public int Unknown { get; set; }
        [DataMember(Name = "inactiveOrDeletedMatches")] public int InactiveOrDeletedMatches { get; set; }
        [DataMember(Name = "missingActiveSiteProducts")] public int MissingActiveSiteProducts { get; set; }
        [DataMember(Name = "belowReserved")] public int BelowReserved { get; set; }
    }

    [DataContract]
    internal sealed class DryRunResponse
    {
        [DataMember(Name = "ok")] public bool Ok { get; set; }
        [DataMember(Name = "applied")] public bool Applied { get; set; }
        [DataMember(Name = "mode")] public string Mode { get; set; }
        [DataMember(Name = "counts")] public DryRunCounts Counts { get; set; }
    }

    internal sealed class StockSyncResult
    {
        public int HttpStatus;
        public DryRunCounts Counts;
    }

    internal sealed class StockSyncClient : IDisposable
    {
        private readonly Settings _settings;
        private readonly Secrets _secrets;
        private readonly Uri _endpoint;
        private readonly HttpClient _client;

        public StockSyncClient(Settings settings, Secrets secrets)
        {
            _settings = settings;
            _secrets = secrets;
            _endpoint = new Uri(settings.Endpoint);
            HttpClientHandler handler = new HttpClientHandler();
            handler.AllowAutoRedirect = false;
            handler.AutomaticDecompression = DecompressionMethods.Deflate | DecompressionMethods.GZip;
            _client = new HttpClient(handler);
            _client.Timeout = TimeSpan.FromSeconds(settings.RequestTimeoutSeconds);
            _client.DefaultRequestHeaders.UserAgent.ParseAdd("NailmaniaStockSync/1.0");
            ServicePointManager.SecurityProtocol = ServicePointManager.SecurityProtocol | SecurityProtocolType.Tls12;
        }

        public StockSyncResult Send(Snapshot snapshot, DateTime observedAtUtc, string mode)
        {
            if (mode != "dry-run") throw new InvalidOperationException("connector apply mode is not implemented");
            StockSyncPayload payload = new StockSyncPayload
            {
                Version = 1,
                SourceId = _settings.SourceId,
                SnapshotId = ProtocolContract.NewUuidV4(),
                ObservedAt = observedAtUtc.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", CultureInfo.InvariantCulture),
                Mode = mode,
                Items = snapshot.Items
            };
            byte[] body = Json.Serialize(payload);
            if (body.Length > 768 * 1024) throw new InvalidDataException("snapshot body exceeds endpoint limit");
            string bodyHash = Crypto.Hex(Crypto.Sha256(body));
            Exception last = null;
            for (int attempt = 1; attempt <= _settings.MaxAttempts; attempt++)
            {
                try
                {
                    StockSyncResult result = SendAttempt(body, bodyHash, snapshot.Items.Count);
                    int status = result.HttpStatus;
                    if (status >= 200 && status <= 299) return result;
                    StockSyncHttpException responseError = new StockSyncHttpException(status, "endpoint returned HTTP " + status.ToString(CultureInfo.InvariantCulture));
                    if (!IsTransient(status) || attempt == _settings.MaxAttempts) throw responseError;
                    last = responseError;
                }
                catch (StockSyncHttpException) { throw; }
                catch (HttpRequestException error) { last = error; if (attempt == _settings.MaxAttempts) throw; }
                catch (TaskCanceledException error) { last = error; if (attempt == _settings.MaxAttempts) throw; }
                Thread.Sleep(Delay(attempt));
            }
            throw last ?? new InvalidOperationException("sync failed without an error");
        }

        private StockSyncResult SendAttempt(byte[] body, string bodyHash, int expectedItems)
        {
            long seconds = (long)(DateTime.UtcNow - new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc)).TotalSeconds;
            string timestamp = seconds.ToString(CultureInfo.InvariantCulture);
            string nonce = ProtocolContract.NewUuidV4();
            string canonical = ProtocolContract.Canonical(_settings.AgentId, _endpoint.AbsolutePath, timestamp, nonce, bodyHash);
            string signature = Crypto.Hex(Crypto.HmacSha256(Encoding.UTF8.GetBytes(_secrets.SyncSecret), Encoding.UTF8.GetBytes(canonical)));
            using (HttpRequestMessage request = new HttpRequestMessage(HttpMethod.Post, _endpoint))
            {
                request.Content = new ByteArrayContent(body);
                request.Content.Headers.ContentType = new System.Net.Http.Headers.MediaTypeHeaderValue("application/json");
                request.Headers.Add("X-NM-Stock-Agent", _settings.AgentId);
                request.Headers.Add("X-NM-Stock-Timestamp", timestamp);
                request.Headers.Add("X-NM-Stock-Nonce", nonce);
                request.Headers.Add("X-NM-Stock-Signature", signature);
                using (HttpResponseMessage response = _client.SendAsync(request).GetAwaiter().GetResult())
                {
                    int status = (int)response.StatusCode;
                    if (status < 200 || status > 299) return new StockSyncResult { HttpStatus = status };
                    DryRunResponse parsed = ReadBoundedDryRun(response, 64 * 1024);
                    if (parsed == null || !parsed.Ok || parsed.Applied || parsed.Mode != "dry-run" || parsed.Counts == null)
                        throw new InvalidDataException("endpoint returned an unsafe or invalid dry-run response");
                    ValidateCounts(parsed.Counts, expectedItems);
                    return new StockSyncResult { HttpStatus = status, Counts = parsed.Counts };
                }
            }
        }

        private static void ValidateCounts(DryRunCounts counts, int expectedItems)
        {
            if (counts.Received != expectedItems || counts.Received < 0 || counts.Matched < 0 || counts.Changed < 0
                || counts.Unchanged < 0 || counts.Unknown < 0 || counts.MissingActiveSiteProducts < 0 || counts.BelowReserved < 0
                || counts.InactiveOrDeletedMatches < 0 || counts.InactiveOrDeletedMatches > counts.Matched
                || counts.Matched + counts.Unknown != counts.Received || counts.Changed + counts.Unchanged != counts.Matched)
                throw new InvalidDataException("endpoint returned inconsistent dry-run counts");
        }

        private static DryRunResponse ReadBoundedDryRun(HttpResponseMessage response, int maximumBytes)
        {
            if (response.Content.Headers.ContentLength.HasValue && response.Content.Headers.ContentLength.Value > maximumBytes)
                throw new InvalidDataException("endpoint response exceeds safety limit");
            using (Stream input = response.Content.ReadAsStreamAsync().GetAwaiter().GetResult())
            using (MemoryStream output = new MemoryStream())
            {
                byte[] buffer = new byte[4096];
                while (true)
                {
                    int read = input.Read(buffer, 0, buffer.Length);
                    if (read <= 0) break;
                    if (output.Length + read > maximumBytes) throw new InvalidDataException("endpoint response exceeds safety limit");
                    output.Write(buffer, 0, read);
                }
                output.Position = 0;
                return (DryRunResponse)new DataContractJsonSerializer(typeof(DryRunResponse)).ReadObject(output);
            }
        }

        private static bool IsTransient(int status) { return status == 408 || status == 429 || status >= 500; }

        private static int Delay(int attempt)
        {
            int[] values = new[] { 1500, 4000, 9000, 15000 };
            return values[Math.Min(attempt - 1, values.Length - 1)] + new Random(unchecked(Environment.TickCount * 31 + attempt)).Next(0, 500);
        }

        public void Dispose() { _client.Dispose(); }
    }

    internal sealed class StockSyncHttpException : Exception
    {
        public readonly int StatusCode;
        public StockSyncHttpException(int statusCode, string message) : base(message) { StatusCode = statusCode; }
    }

    internal static class ProtocolContract
    {
        public static string NewUuidV4() { return Guid.NewGuid().ToString("D"); }

        public static string Canonical(string agentId, string path, string timestamp, string nonce, string bodyHash)
        {
            return "v1\n" + agentId + "\nPOST\n" + path + "\n" + timestamp + "\n" + nonce + "\n" + bodyHash;
        }
    }

    internal static class Json
    {
        public static byte[] Serialize<T>(T value)
        {
            using (MemoryStream stream = new MemoryStream())
            {
                new DataContractJsonSerializer(typeof(T)).WriteObject(stream, value);
                return stream.ToArray();
            }
        }

        public static string Escape(string value)
        {
            if (value == null) return string.Empty;
            StringBuilder output = new StringBuilder(value.Length + 8);
            foreach (char character in value)
            {
                switch (character)
                {
                    case '"': output.Append("\\\""); break;
                    case '\\': output.Append("\\\\"); break;
                    case '\n': output.Append("\\n"); break;
                    case '\r': output.Append("\\r"); break;
                    case '\t': output.Append("\\t"); break;
                    default:
                        if (character < 32) output.Append("\\u").Append(((int)character).ToString("x4", CultureInfo.InvariantCulture));
                        else output.Append(character);
                        break;
                }
            }
            return output.ToString();
        }
    }

    internal static class Crypto
    {
        public static byte[] Sha256(byte[] value) { using (SHA256 hash = SHA256.Create()) return hash.ComputeHash(value); }
        public static byte[] HmacSha256(byte[] key, byte[] value) { using (HMACSHA256 hash = new HMACSHA256(key)) return hash.ComputeHash(value); }

        public static string Hex(byte[] value)
        {
            StringBuilder text = new StringBuilder(value.Length * 2);
            foreach (byte item in value) text.Append(item.ToString("x2", CultureInfo.InvariantCulture));
            return text.ToString();
        }

        public static bool FixedEquals(byte[] left, byte[] right)
        {
            if (left == null || right == null) return false;
            int difference = left.Length ^ right.Length;
            int length = Math.Max(left.Length, right.Length);
            for (int index = 0; index < length; index++) difference |= (index < left.Length ? left[index] : 0) ^ (index < right.Length ? right[index] : 0);
            return difference == 0;
        }
    }
}
