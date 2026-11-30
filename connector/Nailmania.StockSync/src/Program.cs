using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.Serialization;
using System.Runtime.Serialization.Json;
using System.Security.Cryptography;
using System.ServiceProcess;
using System.Text;
using System.Threading;

[assembly: System.Reflection.AssemblyTitle("Nailmania Stock Sync")]
[assembly: System.Reflection.AssemblyDescription("Read-only Microinvest stock connector")]
[assembly: System.Reflection.AssemblyCompany("Nailmania")]
[assembly: System.Reflection.AssemblyProduct("Nailmania Stock Sync")]
[assembly: System.Reflection.AssemblyVersion("1.1.0.0")]
[assembly: System.Reflection.AssemblyFileVersion("1.1.0.0")]

namespace Nailmania.StockSync
{
    internal static class Program
    {
        internal const string ServiceNameValue = "NailmaniaStockSync";

        private static int Main(string[] args)
        {
            try
            {
                CommandLine command = CommandLine.Parse(args);
                if (command.Mode == "self-test") return SelfTests.Run();

                string configPath = command.ConfigPath ?? Paths.DefaultConfigPath();
                if (command.Mode == "configure-secrets")
                {
                    Settings settings = Settings.Load(configPath);
                    SecretStore.ConfigureInteractively(settings, configPath);
                    Console.WriteLine("Secrets encrypted with Windows DPAPI LocalMachine scope.");
                    return 0;
                }
                if (command.Mode == "service")
                {
                    ServiceBase.Run(new StockSyncService(configPath));
                    return 0;
                }

                Settings loaded = Settings.Load(configPath);
                Logger logger = new Logger(loaded.ResolveLogDirectory(configPath), loaded.LogRetentionDays);
                ConnectorRunner runner = new ConnectorRunner(loaded, configPath, logger);
                if (command.Mode == "doctor") return runner.Doctor();
                if (command.Mode == "once") return runner.RunOnce(true);
                if (command.Mode == "dry-run") return runner.RunOnce(false);
                throw new ArgumentException("Unknown mode: " + command.Mode);
            }
            catch (Exception error)
            {
                Console.Error.WriteLine("ERROR " + error.GetType().Name + ": " + SafeText.OneLine(error.Message, 600));
                return 1;
            }
        }
    }

    internal sealed class CommandLine
    {
        public string Mode = "dry-run";
        public string ConfigPath;

        public static CommandLine Parse(string[] args)
        {
            CommandLine result = new CommandLine();
            bool hasMode = false;
            for (int index = 0; index < args.Length; index++)
            {
                string value = args[index] ?? string.Empty;
                if (value == "--config")
                {
                    if (++index >= args.Length) throw new ArgumentException("--config requires a file path");
                    result.ConfigPath = args[index];
                }
                else if (value == "-h" || value == "--help" || value == "help")
                {
                    PrintUsage();
                    Environment.Exit(0);
                }
                else if (value.StartsWith("-", StringComparison.Ordinal)) throw new ArgumentException("Unknown option: " + value);
                else
                {
                    if (hasMode) throw new ArgumentException("Only one mode may be selected");
                    result.Mode = value.ToLowerInvariant();
                    hasMode = true;
                }
            }
            return result;
        }

        public static void PrintUsage()
        {
            Console.WriteLine("Nailmania.StockSync.exe [dry-run|doctor|once|service|configure-secrets|self-test] [--config PATH]");
            Console.WriteLine("No mode means local dry-run. once sends one signed server-side dry-run.");
            Console.WriteLine("service transmits only when transmitEnabled is true; SCM one-shot arguments are local-dry-run and server-dry-run-once.");
        }
    }

    internal static class Paths
    {
        public static string DefaultDataDirectory()
        {
            return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "Nailmania", "StockSync");
        }

        public static string DefaultConfigPath() { return Path.Combine(DefaultDataDirectory(), "config.json"); }

        public static string Resolve(string configPath, string value, string fallback)
        {
            string selected = string.IsNullOrWhiteSpace(value) ? fallback : value.Trim();
            if (Path.IsPathRooted(selected)) return Path.GetFullPath(selected);
            return Path.GetFullPath(Path.Combine(Path.GetDirectoryName(Path.GetFullPath(configPath)), selected));
        }
    }

    [DataContract]
    internal sealed class Settings
    {
        [DataMember(Name = "sqlServer", Order = 1)] public string SqlServer { get; set; }
        [DataMember(Name = "database", Order = 2)] public string Database { get; set; }
        [DataMember(Name = "objectId", Order = 3)] public int ObjectId { get; set; }
        [DataMember(Name = "expectedObjectName", Order = 4)] public string ExpectedObjectName { get; set; }
        [DataMember(Name = "integratedSecurity", Order = 5)] public bool IntegratedSecurity { get; set; }
        [DataMember(Name = "sqlUser", Order = 6, EmitDefaultValue = false)] public string SqlUser { get; set; }
        [DataMember(Name = "encryptSqlConnection", Order = 7)] public bool EncryptSqlConnection { get; set; }
        [DataMember(Name = "trustSqlServerCertificate", Order = 8)] public bool TrustSqlServerCertificate { get; set; }
        [DataMember(Name = "connectTimeoutSeconds", Order = 9)] public int ConnectTimeoutSeconds { get; set; }
        [DataMember(Name = "commandTimeoutSeconds", Order = 10)] public int CommandTimeoutSeconds { get; set; }
        [DataMember(Name = "endpoint", Order = 11)] public string Endpoint { get; set; }
        [DataMember(Name = "transmitEnabled", Order = 12)] public bool TransmitEnabled { get; set; }
        [DataMember(Name = "agentId", Order = 13)] public string AgentId { get; set; }
        [DataMember(Name = "sourceId", Order = 14)] public string SourceId { get; set; }
        [DataMember(Name = "pollSeconds", Order = 15)] public int PollSeconds { get; set; }
        [DataMember(Name = "requestTimeoutSeconds", Order = 16)] public int RequestTimeoutSeconds { get; set; }
        [DataMember(Name = "maxRows", Order = 17)] public int MaxRows { get; set; }
        [DataMember(Name = "maxAttempts", Order = 18)] public int MaxAttempts { get; set; }
        [DataMember(Name = "allowHttpForLocalTest", Order = 19)] public bool AllowHttpForLocalTest { get; set; }
        [DataMember(Name = "secretsFile", Order = 20)] public string SecretsFile { get; set; }
        [DataMember(Name = "logDirectory", Order = 21)] public string LogDirectory { get; set; }
        [DataMember(Name = "logRetentionDays", Order = 22)] public int LogRetentionDays { get; set; }

        public static Settings Load(string path)
        {
            string full = Path.GetFullPath(path);
            if (!File.Exists(full)) throw new FileNotFoundException("Connector config was not found", full);
            Settings value;
            using (FileStream stream = File.OpenRead(full))
            {
                value = (Settings)new DataContractJsonSerializer(typeof(Settings)).ReadObject(stream);
            }
            if (value == null) throw new InvalidDataException("Connector config is empty");
            value.NormalizeAndValidate();
            return value;
        }

        private void NormalizeAndValidate()
        {
            SqlServer = string.IsNullOrWhiteSpace(SqlServer) ? "localhost" : SqlServer.Trim();
            Database = string.IsNullOrWhiteSpace(Database) ? "NAIL" : Database.Trim();
            if (ObjectId <= 0) ObjectId = 2;
            ExpectedObjectName = string.IsNullOrWhiteSpace(ExpectedObjectName) ? "MAGAZIN" : ExpectedObjectName.Trim();
            if (ConnectTimeoutSeconds <= 0) ConnectTimeoutSeconds = 5;
            if (CommandTimeoutSeconds <= 0) CommandTimeoutSeconds = 15;
            if (PollSeconds < 300) PollSeconds = 300;
            if (RequestTimeoutSeconds <= 0) RequestTimeoutSeconds = 20;
            if (MaxRows <= 0) MaxRows = 5000;
            if (MaxAttempts <= 0) MaxAttempts = 3;
            if (MaxAttempts > 5) throw new InvalidDataException("maxAttempts cannot exceed 5");
            if (LogRetentionDays <= 0) LogRetentionDays = 7;
            AgentId = string.IsNullOrWhiteSpace(AgentId) ? "microinvest-magazin-1" : AgentId.Trim();
            SourceId = string.IsNullOrWhiteSpace(SourceId) ? "microinvest" : SourceId.Trim();
            if (AgentId != "microinvest-magazin-1") throw new InvalidDataException("agentId must be microinvest-magazin-1 for this installation");
            if (SourceId != "microinvest") throw new InvalidDataException("sourceId must be microinvest for this endpoint");
            SecretsFile = string.IsNullOrWhiteSpace(SecretsFile) ? "secrets.dat" : SecretsFile.Trim();
            LogDirectory = string.IsNullOrWhiteSpace(LogDirectory) ? "logs" : LogDirectory.Trim();
            if (!IntegratedSecurity && string.IsNullOrWhiteSpace(SqlUser)) throw new InvalidDataException("sqlUser is required when integratedSecurity is false");
            Uri endpoint;
            if (!Uri.TryCreate((Endpoint ?? string.Empty).Trim(), UriKind.Absolute, out endpoint)) throw new InvalidDataException("endpoint must be an absolute URI");
            if (!string.IsNullOrEmpty(endpoint.Query) || !string.IsNullOrEmpty(endpoint.Fragment)) throw new InvalidDataException("endpoint cannot contain query or fragment");
            if (!string.IsNullOrEmpty(endpoint.UserInfo)) throw new InvalidDataException("endpoint cannot contain user information");
            bool localHttp = AllowHttpForLocalTest && endpoint.Scheme == "http" && endpoint.IsLoopback;
            if (endpoint.Scheme != "https" && !localHttp) throw new InvalidDataException("endpoint must use HTTPS (HTTP only for explicit loopback tests)");
            Endpoint = endpoint.AbsoluteUri;
        }

        public string ResolveSecretsPath(string configPath) { return Paths.Resolve(configPath, SecretsFile, "secrets.dat"); }
        public string ResolveLogDirectory(string configPath) { return Paths.Resolve(configPath, LogDirectory, "logs"); }
    }

    [DataContract]
    internal sealed class Secrets
    {
        [DataMember(Name = "syncSecret", Order = 1)] public string SyncSecret { get; set; }
        [DataMember(Name = "sqlPassword", Order = 2, EmitDefaultValue = false)] public string SqlPassword { get; set; }
    }

    internal static class SecretStore
    {
        private static readonly byte[] Entropy = Encoding.UTF8.GetBytes("Nailmania.StockSync.dpapi.v1");

        public static Secrets Load(Settings settings, string configPath)
        {
            string path = settings.ResolveSecretsPath(configPath);
            if (!File.Exists(path)) throw new FileNotFoundException("Encrypted secrets missing; run configure-secrets", path);
            byte[] encrypted = File.ReadAllBytes(path);
            byte[] clear = ProtectedData.Unprotect(encrypted, Entropy, DataProtectionScope.LocalMachine);
            try
            {
                using (MemoryStream stream = new MemoryStream(clear, false))
                {
                    Secrets value = (Secrets)new DataContractJsonSerializer(typeof(Secrets)).ReadObject(stream);
                    Validate(settings, value);
                    return value;
                }
            }
            finally { Array.Clear(clear, 0, clear.Length); }
        }

        public static void ConfigureInteractively(Settings settings, string configPath)
        {
            if (Console.IsInputRedirected) throw new InvalidOperationException("configure-secrets requires an interactive console");
            Console.WriteLine("Secrets are not accepted as command-line arguments.");
            Secrets value = new Secrets();
            value.SyncSecret = ReadHidden("Stock sync HMAC secret (minimum 32 characters): ");
            if (!settings.IntegratedSecurity) value.SqlPassword = ReadHidden("Read-only SQL password: ");
            Validate(settings, value);
            byte[] clear = Json.Serialize(value);
            byte[] encrypted = ProtectedData.Protect(clear, Entropy, DataProtectionScope.LocalMachine);
            string path = settings.ResolveSecretsPath(configPath);
            Directory.CreateDirectory(Path.GetDirectoryName(path));
            File.WriteAllBytes(path, encrypted);
            Array.Clear(clear, 0, clear.Length);
            Array.Clear(encrypted, 0, encrypted.Length);
        }

        private static void Validate(Settings settings, Secrets value)
        {
            if (value == null || string.IsNullOrWhiteSpace(value.SyncSecret)) throw new InvalidDataException("sync HMAC secret must contain at least 32 characters");
            value.SyncSecret = value.SyncSecret.Trim();
            if (value.SyncSecret.Length < 32) throw new InvalidDataException("sync HMAC secret must contain at least 32 characters");
            if (!settings.IntegratedSecurity && string.IsNullOrEmpty(value.SqlPassword)) throw new InvalidDataException("encrypted SQL password is missing");
        }

        private static string ReadHidden(string prompt)
        {
            Console.Write(prompt);
            StringBuilder text = new StringBuilder();
            while (true)
            {
                ConsoleKeyInfo key = Console.ReadKey(true);
                if (key.Key == ConsoleKey.Enter) { Console.WriteLine(); return text.ToString(); }
                if (key.Key == ConsoleKey.Backspace) { if (text.Length > 0) text.Length--; }
                else if (!char.IsControl(key.KeyChar)) text.Append(key.KeyChar);
            }
        }
    }

    internal sealed class ConnectorRunner
    {
        private readonly Settings _settings;
        private readonly string _configPath;
        private readonly Logger _logger;

        public ConnectorRunner(Settings settings, string configPath, Logger logger)
        {
            _settings = settings;
            _configPath = Path.GetFullPath(configPath);
            _logger = logger;
        }

        public int Doctor()
        {
            try
            {
                Secrets secrets = _settings.IntegratedSecurity ? null : SecretStore.Load(_settings, _configPath);
                SqlStockReader reader = new SqlStockReader(_settings, secrets);
                PermissionReport permissions = reader.InspectPermissions();
                Snapshot snapshot = StockValidator.Validate(reader.Read(), _settings.MaxRows);
                Console.WriteLine("SQL connection: OK");
                Console.WriteLine("Required SELECT permissions: " + (permissions.RequiredSelect ? "OK" : "MISSING"));
                Console.WriteLine("Unexpected SQL permissions: " + (permissions.HasUnexpectedPermissions ? "FOUND" : "NONE"));
                Print(snapshot, "Doctor used SELECT only.");
                return permissions.RequiredSelect && !permissions.HasUnexpectedPermissions ? 0 : 3;
            }
            catch (Exception error) { _logger.Error("doctor.failed", error, null); return 1; }
        }

        public int RunOnce(bool transmit)
        {
            string cycleId = Guid.NewGuid().ToString("N");
            DateTime started = DateTime.UtcNow;
            try
            {
                Secrets secrets = (!_settings.IntegratedSecurity || transmit) ? SecretStore.Load(_settings, _configPath) : null;
                SqlStockReader reader = new SqlStockReader(_settings, secrets);
                PermissionReport permissions = reader.InspectPermissions();
                if (!permissions.RequiredSelect || permissions.HasUnexpectedPermissions)
                    throw new InvalidOperationException("SQL principal is not strictly read-only; synchronization refused");
                Snapshot snapshot = StockValidator.Validate(reader.Read(), _settings.MaxRows);
                if (!transmit)
                {
                    _logger.Snapshot("snapshot.dry_run", cycleId, snapshot, started, null, null);
                    Print(snapshot, "DRY-RUN: no network request and no database write.");
                    return 0;
                }
                StockSyncResult result;
                using (StockSyncClient client = new StockSyncClient(_settings, secrets)) result = client.Send(snapshot, DateTime.UtcNow, "dry-run");
                _logger.Snapshot("snapshot.sent", cycleId, snapshot, started, result.HttpStatus, result.Counts);
                Print(snapshot, "Accepted dry-run with HTTP " + result.HttpStatus.ToString(CultureInfo.InvariantCulture) + ".");
                Console.WriteLine("Server counts: received={0}, matched={1}, changed={2}, unknown={3}, inactiveOrDeletedMatches={4}, missingActiveSiteProducts={5}, belowReserved={6}",
                    result.Counts.Received, result.Counts.Matched, result.Counts.Changed, result.Counts.Unknown,
                    result.Counts.InactiveOrDeletedMatches, result.Counts.MissingActiveSiteProducts, result.Counts.BelowReserved);
                return 0;
            }
            catch (Exception error) { _logger.Error("snapshot.failed", error, cycleId); return 1; }
        }

        private static void Print(Snapshot snapshot, string footer)
        {
            Console.WriteLine("Products: " + snapshot.Items.Count.ToString(CultureInfo.InvariantCulture));
            Console.WriteLine("Positive: " + snapshot.PositiveCount.ToString(CultureInfo.InvariantCulture));
            Console.WriteLine("Zero: " + snapshot.ZeroCount.ToString(CultureInfo.InvariantCulture));
            Console.WriteLine("Snapshot hash: " + snapshot.SnapshotHash.Substring(0, 16));
            Console.WriteLine(footer);
        }
    }

    internal enum ServiceStartMode
    {
        Loop,
        LocalDryRun,
        ServerDryRunOnce
    }

    internal static class ServiceStartPlan
    {
        public static ServiceStartMode Parse(string[] args)
        {
            if (args == null || args.Length == 0) return ServiceStartMode.Loop;
            if (args.Length != 1) throw new ArgumentException("The service accepts at most one start argument");
            string value = (args[0] ?? string.Empty).Trim().ToLowerInvariant();
            if (value == "local-dry-run") return ServiceStartMode.LocalDryRun;
            if (value == "server-dry-run-once") return ServiceStartMode.ServerDryRunOnce;
            throw new ArgumentException("Unknown service start argument: " + value);
        }

        public static bool ShouldTransmit(ServiceStartMode mode, bool transmitEnabled)
        {
            if (mode == ServiceStartMode.LocalDryRun) return false;
            if (mode == ServiceStartMode.ServerDryRunOnce) return true;
            return transmitEnabled;
        }
    }

    internal sealed class StockSyncService : ServiceBase
    {
        private readonly string _configPath;
        private readonly ManualResetEvent _stop = new ManualResetEvent(false);
        private Thread _worker;

        public StockSyncService(string configPath)
        {
            ServiceName = Program.ServiceNameValue;
            _configPath = configPath;
            CanStop = true;
            AutoLog = true;
        }

        protected override void OnStart(string[] args)
        {
            ServiceStartMode mode = ServiceStartPlan.Parse(args);
            _worker = mode == ServiceStartMode.Loop
                ? new Thread(Loop)
                : new Thread(new ThreadStart(delegate { RunOneShot(mode); }));
            _worker.IsBackground = true;
            _worker.Start();
        }

        protected override void OnStop()
        {
            _stop.Set();
            if (_worker != null && _worker != Thread.CurrentThread) _worker.Join(TimeSpan.FromSeconds(25));
        }

        private void RunOneShot(ServiceStartMode mode)
        {
            try
            {
                Settings settings = Settings.Load(_configPath);
                Logger logger = new Logger(settings.ResolveLogDirectory(_configPath), settings.LogRetentionDays);
                ConnectorRunner runner = new ConnectorRunner(settings, _configPath, logger);
                runner.RunOnce(ServiceStartPlan.ShouldTransmit(mode, settings.TransmitEnabled));
            }
            catch (Exception error)
            {
                try { EventLog.WriteEntry(Program.ServiceNameValue, SafeText.OneLine(error.Message, 500), EventLogEntryType.Error); }
                catch { }
            }
            finally
            {
                try { Stop(); }
                catch (Exception error)
                {
                    try { EventLog.WriteEntry(Program.ServiceNameValue, SafeText.OneLine(error.Message, 500), EventLogEntryType.Error); }
                    catch { }
                }
            }
        }

        private void Loop()
        {
            Settings settings;
            Logger logger;
            try
            {
                settings = Settings.Load(_configPath);
                logger = new Logger(settings.ResolveLogDirectory(_configPath), settings.LogRetentionDays);
            }
            catch (Exception error)
            {
                try { EventLog.WriteEntry(Program.ServiceNameValue, SafeText.OneLine(error.Message, 500), EventLogEntryType.Error); }
                catch { }
                return;
            }
            ConnectorRunner runner = new ConnectorRunner(settings, _configPath, logger);
            while (!_stop.WaitOne(0))
            {
                runner.RunOnce(ServiceStartPlan.ShouldTransmit(ServiceStartMode.Loop, settings.TransmitEnabled));
                if (_stop.WaitOne(TimeSpan.FromSeconds(settings.PollSeconds))) break;
            }
        }
    }
}
