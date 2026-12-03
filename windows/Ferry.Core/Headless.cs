using System.Globalization;
using System.Security.Cryptography;
using System.Text;

namespace Ferry.Core;

/// <summary>
/// Command-line test modes that drive the same core code as the GUI (mirrors the Mac app):
///   Ferry --headless-receive DIR [--auto-accept] [--port P] [--name N] [--once] [--advertise] [--v1] [--id ID] [--streams N]
///   Ferry --headless-send HOST[:PORT] [--streams N] [--fail-after BYTES] [--retry|--reconnect|--no-retry] [--v1] [--id ID] [--name N] FILE_OR_FOLDER...
///   Ferry --headless-send-text HOST[:PORT] [--id ID] TEXT...
///   Ferry --headless-discover [SECONDS] [--advertise]
/// </summary>
public static class Headless
{
    public const string Usage = """
        usage:
          Ferry --headless-receive DIR [--auto-accept] [--port P] [--name N] [--once] [--advertise] [--v1] [--id ID] [--streams N]
          Ferry --headless-send HOST[:PORT] [options] FILE_OR_FOLDER...
              --streams N        parallel data connections (v1.1, default 4, max 8)
              --fail-after BYTES drop every connection after BYTES of payload (e.g. 120M) to test resume;
                                 disables auto-reconnect unless --retry
              --retry            auto-reconnect (every 3 s, up to 2 min) even with --fail-after (alias --reconnect)
              --no-retry         never auto-reconnect
              --v1               plain v1 offer (no resume / multistream)
              --id ID            sender id (default: stable per machine) - resume needs the same id
              --name N           our display name
          Ferry --headless-send-text HOST[:PORT] [--id ID] TEXT...
          Ferry --headless-discover [SECONDS]
        """;

    public static bool IsHeadless(string[] args) => args.Length > 0 && args[0].StartsWith("--headless", StringComparison.Ordinal);

    public static int Run(string[] args)
    {
        Console.OutputEncoding = Encoding.UTF8;
        var rest = args.Skip(1).ToArray();
        try
        {
            return args[0] switch
            {
                "--headless-receive" => Receive(rest),
                "--headless-send" => Send(rest),
                "--headless-send-text" => SendText(rest),
                "--headless-discover" => Discover(rest),
                _ => Fail(Usage),
            };
        }
        catch (ArgumentException e)
        {
            Err(e.Message);
            Err(Usage);
            return 2;
        }
    }

    static int Fail(string msg)
    {
        Err(msg);
        return 2;
    }

    static readonly object OutLock = new();

    static void Out(string s)
    {
        lock (OutLock) { Console.Out.WriteLine(s); Console.Out.Flush(); }
    }

    static void Err(string s)
    {
        lock (OutLock) { Console.Error.WriteLine(s); Console.Error.Flush(); }
    }

    public static string MachineName()
    {
        try { return Environment.MachineName; } catch { return "PC"; }
    }

    /// <summary>Stable per machine and user (so re-running a send resumes), but different from the GUI's id.</summary>
    public static string StableId()
    {
        var seed = "ferry-win-headless:" + MachineName() + ":" + Environment.UserName;
        var h = Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(seed)));
        return $"{h[..8]}-{h[8..12]}-{h[12..16]}-{h[16..20]}-{h[20..32]}";
    }

    /// <summary>"120M", "1.5G", "4096", "64K" → bytes (K/M/G = KiB/MiB/GiB).</summary>
    public static long? ParseBytes(string s)
    {
        var t = s.Trim().ToUpperInvariant();
        if (t.EndsWith("IB")) t = t[..^2];
        else if (t.EndsWith('B') && t.Length > 1 && !char.IsDigit(t[^2])) t = t[..^1];
        double mult = 1;
        if (t.Length > 0 && "KMG".Contains(t[^1]))
        {
            mult = t[^1] switch { 'K' => 1024d, 'M' => 1024d * 1024, _ => 1024d * 1024 * 1024 };
            t = t[..^1];
        }
        if (!double.TryParse(t, NumberStyles.Float, CultureInfo.InvariantCulture, out var v) || v < 0) return null;
        return (long)(v * mult);
    }

    static Action<TransferSession> ProgressPrinter(string label)
    {
        double last = 0;
        var sw = System.Diagnostics.Stopwatch.StartNew();
        return s =>
        {
            if (s.State is not (TransferState.Transferring or TransferState.Finishing)) return;
            var now = sw.Elapsed.TotalSeconds;
            if (now - last < 0.25 && s.BytesDone < s.TotalBytes) return;
            last = now;
            double pct = s.TotalBytes > 0 ? 100.0 * s.BytesDone / s.TotalBytes : 100;
            lock (OutLock)
            {
                Console.Error.Write($"\r{label} {pct,5:0.0}%  {s.BytesDone / 1e6,9:0.0} / {s.TotalBytes / 1e6:0.0} MB  " +
                                    $"{s.BytesPerSecond / 1e6,7:0.0} MB/s  {Fmt.Eta(s.EtaSeconds)}   ");
                Console.Error.Flush();
            }
        };
    }

    static string Summary(TransferSession s)
    {
        var secs = Math.Max(s.Elapsed, 1e-6);
        long transferred = s.WireBytes;
        return string.Create(CultureInfo.InvariantCulture,
            $"{transferred / 1e6:0.0} MB in {secs:0.00} s = {transferred / 1e6 / secs:0.0} MB/s " +
            $"[streams={s.Streams} wire={s.WireBytes} resumed={s.ResumedBytes}{(s.IsResume ? " RESUME" : "")} mode={s.Mode}]");
    }

    // ------------------------------------------------------------ receive

    sealed class ReceiveHandler(string dir, bool auto, bool once) : ITransferServerHandler
    {
        readonly SemaphoreSlim _prompt = new(1, 1);
        public string DownloadDirectory => dir;

        public async Task<OfferDecision> DecideAsync(IncomingOffer io, CancellationToken withdrawn)
        {
            var o = io.Offer;
            var what = o.IsText ? "text" : $"{o.Files.Count} file(s), {Fmt.Bytes(o.TotalSize)}";
            Out($"[receive] offer from {o.SenderName} ({o.Platform}, {io.RemoteAddress}): {what}" +
                (io.IsResumable ? $" [v1.1 tid={o.TransferId}]" : " [v1]"));
            foreach (var f in o.Files.Take(20)) Out($"    {f.Name}  ({f.Size} B)");
            if (o.Files.Count > 20) Out($"    … and {o.Files.Count - 20} more");
            if (auto) return OfferDecision.Accepted;
            await _prompt.WaitAsync(withdrawn);
            try
            {
                lock (OutLock) { Console.Out.Write("Accept? [y/N] (120 s) "); Console.Out.Flush(); }
                var line = await Task.Run(Console.In.ReadLine, withdrawn).WaitAsync(withdrawn);
                var a = (line ?? "").Trim().ToLowerInvariant();
                return a is "y" or "yes" ? OfferDecision.Accepted : OfferDecision.Declined;
            }
            finally { _prompt.Release(); }
        }

        public void OfferWithdrawn(IncomingOffer io, bool timedOut) =>
            Out($"[receive] offer from {io.Offer.SenderName} {(timedOut ? "timed out" : "was withdrawn")}");

        public void TransferStarted(IncomingOffer io, TransferSession s)
        {
            if (io.IsResume)
                Out($"[receive] resuming (previously accepted; {io.ResumeBytes} bytes already here) - auto-accept");
            s.Updated += ProgressPrinter("[receive]");
        }

        public void TextReceived(IncomingOffer io, string text)
        {
            Out($"[receive] text from {io.Offer.SenderName}:\n{text}");
            Out($"[receive] TEXT-SHA256 {Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(text)))}");
            if (once) Task.Delay(300).ContinueWith(_ => Environment.Exit(0));
        }

        public void TransferFinished(IncomingOffer io, TransferSession s, IReadOnlyList<string>? saved, Exception? error)
        {
            Err("");
            if (saved is not null)
            {
                Out($"[receive] saved {saved.Count} file(s): {Summary(s)} -> {dir}");
                foreach (var p in saved) Out($"    {p}");
                if (once) Environment.Exit(0);
            }
            else
            {
                Out($"[receive] FAILED: {s.Error ?? error?.Message} [wire={s.WireBytes} done={s.BytesDone}]");
                if (once) Environment.Exit(1);
            }
        }
    }

    static int Receive(string[] a)
    {
        if (a.Length == 0 || a[0].StartsWith("--")) return Fail(Usage);
        int port = FerryProtocol.TcpPort, streams = V11.ReceiverStreams;
        string? name = null, id = null;
        bool auto = false, once = false, advertise = false, v1 = false;
        for (int i = 1; i < a.Length; i++)
        {
            switch (a[i])
            {
                case "--auto-accept": auto = true; break;
                case "--once": once = true; break;
                case "--advertise": advertise = true; break;
                case "--v1": v1 = true; break;
                case "--port": port = int.Parse(Next(a, ref i, "--port"), CultureInfo.InvariantCulture); break;
                case "--name": name = Next(a, ref i, "--name"); break;
                case "--id": id = Next(a, ref i, "--id"); break;
                case "--streams": streams = int.Parse(Next(a, ref i, "--streams"), CultureInfo.InvariantCulture); break;
                default: return Fail($"unknown option {a[i]}\n{Usage}");
            }
        }
        if (streams is < 1 or > V11.MaxStreams) return Fail("bad --streams (1-8)");
        var dir = Path.GetFullPath(Environment.ExpandEnvironmentVariables(a[0].StartsWith('~')
            ? Environment.GetFolderPath(Environment.SpecialFolder.UserProfile) + a[0][1..] : a[0]));
        Directory.CreateDirectory(dir);
        var removed = PartialTransfer.PurgeExpired(dir);
        if (removed.Count > 0) Out($"[receive] removed {removed.Count} expired partial transfer(s)");
        var handler = new ReceiveHandler(dir, auto, once);
        var server = new TransferServer(handler) { Legacy = v1, Streams = streams, Log = m => Err($"\n[receive] {m}") };
        int bound;
        try { bound = server.Start(port); }
        catch (Exception e)
        {
            Err($"cannot listen: {e.Message}");
            return 1;
        }
        var me = new LocalIdentity(id ?? StableId(), name ?? $"{MachineName()} (headless)", FerryProtocol.Platform, bound);
        Discovery? discovery = null;
        if (advertise)
        {
            discovery = new Discovery(me) { Log = m => Err($"[discovery] {m}") };
            discovery.Start();
        }
        Out($"[receive] listening on TCP {bound} as \"{me.Name}\" -> {dir}{(auto ? " (auto-accept)" : "")}" +
            $"{(v1 ? " (v1 only)" : " (v1 + v1.1)")}");
        var quit = new ManualResetEventSlim();
        Console.CancelKeyPress += (_, e) => { e.Cancel = true; quit.Set(); };
        AppDomain.CurrentDomain.ProcessExit += (_, _) => quit.Set();
        quit.Wait();
        discovery?.Dispose();
        server.Stop();
        return 0;
    }

    static string Next(string[] a, ref int i, string opt)
    {
        if (++i >= a.Length) throw new ArgumentException($"bad {opt}");
        return a[i];
    }

    // ------------------------------------------------------------ send

    static int Send(string[] a)
    {
        if (a.Length < 2 || !NetInfo.TryParseHostPort(a[0], FerryProtocol.TcpPort, out var host, out var port))
            return Fail(Usage);
        var opts = new SendOptions();
        bool? retry = null;
        string? id = null, name = null;
        var paths = new List<string>();
        for (int i = 1; i < a.Length; i++)
        {
            switch (a[i])
            {
                case "--streams":
                    var n = int.Parse(Next(a, ref i, "--streams"), CultureInfo.InvariantCulture);
                    if (n is < 1 or > V11.MaxStreams) return Fail("bad --streams (1-8)");
                    opts.Streams = n;
                    break;
                case "--fail-after":
                    opts.FailAfterBytes = ParseBytes(Next(a, ref i, "--fail-after")) ?? throw new ArgumentException("bad --fail-after");
                    break;
                case "--retry" or "--reconnect": retry = true; break;
                case "--no-retry": retry = false; break;
                case "--v1": opts.UseV11 = false; break;
                case "--id": id = Next(a, ref i, "--id"); break;
                case "--name": name = Next(a, ref i, "--name"); break;
                default: paths.Add(a[i]); break;
            }
        }
        opts.AutoReconnect = retry ?? opts.FailAfterBytes is null;
        List<SendItem> items;
        try { items = TransferClient.Collect(paths); }
        catch (Exception e)
        {
            Err($"error: {e.Message}");
            return 1;
        }
        if (items.Count == 0) return Fail("nothing to send (empty folders?)");
        var me = new LocalIdentity(id ?? StableId(), name ?? $"{MachineName()} (headless)", FerryProtocol.Platform, 0);
        var session = new TransferSession(TransferDirection.Send, host, items.Count, items.Sum(i => i.Size));
        var printer = ProgressPrinter("[send]");
        TransferState? lastState = null;
        session.Updated += s =>
        {
            if (s.State != lastState)
            {
                lastState = s.State;
                if (s.State == TransferState.WaitingForAcceptance)
                    Err($"[send] offered {items.Count} file(s), {Fmt.Bytes(s.TotalBytes)} to {host}:{port}, waiting…");
                if (s.State == TransferState.Reconnecting) Err($"\n[send] reconnecting… ({s.StatusDetail})");
                if (s.State == TransferState.Transferring && s.IsResume)
                    Err($"[send] resuming: {s.ResumedBytes} bytes already on the receiver");
            }
            printer(s);
        };
        var sender = new Sender(me, items, null, () => (host, port), opts, session) { Log = m => Err($"[send] {m}") };
        Console.CancelKeyPress += (_, e) => { e.Cancel = true; sender.Cancel(); };
        var res = sender.Run();
        Err("");
        if (res.Ok)
        {
            Out($"[send] done: {items.Count} file(s), {Summary(session)}" +
                (res.Skipped > 0 ? $"; {res.Skipped / 1e6:0.0} MB skipped (already on the receiver)" : ""));
            return 0;
        }
        Out($"[send] FAILED: {res.Reason} [wire={session.WireBytes} acknowledged={session.BytesDone}] state={session.State}");
        return 1;
    }

    static int SendText(string[] a)
    {
        if (a.Length < 2 || !NetInfo.TryParseHostPort(a[0], FerryProtocol.TcpPort, out var host, out var port))
            return Fail(Usage);
        string? id = null;
        var words = new List<string>();
        for (int i = 1; i < a.Length; i++)
        {
            if (a[i] == "--id") id = Next(a, ref i, "--id");
            else words.Add(a[i]);
        }
        var text = string.Join(' ', words);
        var me = new LocalIdentity(id ?? StableId(), $"{MachineName()} (headless)", FerryProtocol.Platform, 0);
        var session = new TransferSession(TransferDirection.Send, host, 0, 0) { IsText = true };
        var sender = new Sender(me, [], text, () => (host, port), new SendOptions { AutoReconnect = false }, session);
        var res = sender.Run();
        var bytes = Encoding.UTF8.GetBytes(text);
        if (res.Ok)
        {
            Out($"[send] text delivered ({bytes.Length} bytes, sha256 {Convert.ToHexStringLower(SHA256.HashData(bytes))})");
            return 0;
        }
        Out($"[send] FAILED: {res.Reason}");
        return 1;
    }

    // ------------------------------------------------------------ discover

    static int Discover(string[] a)
    {
        double seconds = 6;
        bool advertise = false;
        foreach (var x in a)
        {
            if (x == "--advertise") advertise = true;
            else if (double.TryParse(x, NumberStyles.Float, CultureInfo.InvariantCulture, out var s)) seconds = s;
        }
        var me = new LocalIdentity(StableId(), $"{MachineName()} (discover)", FerryProtocol.Platform, 0);
        using var d = new Discovery(me) { Log = m => Err($"[discovery] {m}"), Advertising = advertise };
        d.PeersChanged += peers =>
            Out($"[discover] {peers.Count} peer(s): " + string.Join(", ", peers.Select(p => $"{p.Name}@{p.Host}:{p.Port}")));
        d.Start();
        var ifs = d.Interfaces;
        Err($"[discovery] interfaces: {string.Join(", ", ifs.Select(i => $"{i.Name} {i.Address}/{i.Mask} bcast {i.Broadcast} ({i.KindLabel})"))}");
        Err($"[discovery] UDP {FerryProtocol.UdpPort} bound: {d.UdpBound}; mDNS: {(d.MdnsRunning ? "on" : "off")}");
        Thread.Sleep(TimeSpan.FromSeconds(seconds));
        var peers = d.Peers;
        Out($"Peers ({peers.Count}):");
        foreach (var p in peers)
        {
            var via = string.Join("+", new[] { p.ViaMdns ? "mdns" : null, p.ViaBeacon ? "beacon" : null }.Where(x => x is not null));
            Out($"  {p.Name,-30} {p.Platform,-8} {p.Host}:{p.Port}  [{via}]  id={p.Id}");
        }
        return 0;
    }
}
