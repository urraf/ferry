using System.Collections.Concurrent;
using System.Diagnostics;
using System.Net.Sockets;
using System.Text.Json.Nodes;

namespace Ferry.Core;

public sealed record SendItem(string WireName, string Path, long Size, long MtimeMillis);

public sealed record LocalIdentity(string Id, string Name, string Platform, int Port);

public sealed class SendOptions
{
    /// <summary>Parallel data connections to use (capped by the receiver's "streams").</summary>
    public int Streams { get; set; } = V11.SenderStreams;
    /// <summary>false = plain v1 offer (no caps).</summary>
    public bool UseV11 { get; set; } = true;
    /// <summary>Test hook: kill every socket after this many payload bytes (first attempt only).</summary>
    public long? FailAfterBytes { get; set; }
    /// <summary>Retry every 3 s for 2 min after a network failure.</summary>
    public bool AutoReconnect { get; set; } = true;
}

/// <summary>Outcome of one send attempt.</summary>
public sealed class AttemptResult
{
    public bool Ok, Connected, Retryable, Cancelled;
    public string? Mode, Reason, RejectReason;
    public long Total, Sent, Skipped;
    public int Streams;
    public double Secs, WireSecs;
    public Exception? Error;
}

/// <summary>--fail-after: let N payload bytes through, then kill every socket of the transfer at once.</summary>
public sealed class Budget(long limit)
{
    readonly object _lock = new();
    readonly List<Socket> _socks = [];
    long _left = limit;
    public long Limit { get; } = limit;
    public bool Tripped { get; private set; }

    public void Watch(Socket s)
    {
        lock (_lock) _socks.Add(s);
    }

    /// <summary>How many of the next n bytes may still be sent; throws once exhausted.</summary>
    public int Take(int n)
    {
        lock (_lock)
        {
            if (_left <= 0)
            {
                if (!Tripped)
                {
                    Tripped = true;
                    foreach (var s in _socks) SocketUtil.Kill(s);
                }
                throw new SimulatedDropException(Limit);
            }
            int k = (int)Math.Min(n, _left);
            _left -= k;
            return k;
        }
    }
}

public static class TransferClient
{
    static readonly HashSet<string> SkipNames = new(StringComparer.OrdinalIgnoreCase) { ".DS_Store", "Thumbs.db", "desktop.ini" };

    /// <summary>Files and folders → [(wire name, local path, size, mtime)]; folders recurse under their name.</summary>
    public static List<SendItem> Collect(IEnumerable<string> paths)
    {
        var items = new List<SendItem>();
        foreach (var raw in paths)
        {
            var p = Path.GetFullPath(raw);
            if (Directory.Exists(p))
            {
                var trimmed = p.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
                var baseName = Path.GetFileName(trimmed);
                if (string.IsNullOrEmpty(baseName)) baseName = "folder";
                Walk(trimmed, baseName, items);
            }
            else if (File.Exists(p))
            {
                items.Add(Item(Path.GetFileName(p), p));
            }
            else throw new LocalFileException($"not a file or folder: {p}");
        }
        return items;
    }

    static void Walk(string dir, string prefix, List<SendItem> items)
    {
        var files = new List<string>();
        var dirs = new List<string>();
        foreach (var e in new DirectoryInfo(dir).EnumerateFileSystemInfos())
        {
            if (e is DirectoryInfo d)
            {
                if ((d.Attributes & FileAttributes.ReparsePoint) == 0) dirs.Add(d.Name);   // don't follow links/junctions
            }
            else if (!SkipNames.Contains(e.Name))
            {
                // follow file symlinks like os.path.isfile
                if (File.Exists(e.FullName)) files.Add(e.Name);
            }
        }
        files.Sort(string.CompareOrdinal);
        dirs.Sort(string.CompareOrdinal);
        foreach (var f in files) items.Add(Item(prefix + "/" + f, Path.Combine(dir, f)));
        foreach (var d in dirs) Walk(Path.Combine(dir, d), prefix + "/" + d, items);
    }

    static SendItem Item(string wire, string path)
    {
        var fi = new FileInfo(path);
        if (fi.LinkTarget is not null)
        {
            var target = fi.ResolveLinkTarget(true) as FileInfo;
            if (target is not null) fi = target;
        }
        return new SendItem(wire, path, fi.Length, TransferIdentity.MtimeMillis(fi.LastWriteTimeUtc));
    }

    public static Offer BuildOffer(LocalIdentity me, IReadOnlyList<SendItem> items, string? text, bool v11)
    {
        var files = items.Select(i => new FileEntry(i.WireName, i.Size, Mime.Guess(i.WireName))).ToList();
        bool useV11 = v11 && items.Count > 0;
        return new Offer
        {
            SenderId = me.Id,
            SenderName = me.Name,
            Platform = me.Platform,
            Files = files,
            TotalSize = ChunkMath.SumSizes(items.Select(i => i.Size)) ?? throw new LocalFileException("total size too large"),
            Text = items.Count == 0 ? text : null,
            Caps = useV11 ? [.. V11.Caps] : [],
            TransferId = useV11 ? TransferIdentity.Compute(me.Id, items.Select(i => (i.WireName, i.Size, i.MtimeMillis))) : null,
            ChunkSize = useV11 ? V11.DefaultChunkSize : null,
        };
    }

    /// <summary>One transfer attempt. Network problems are reported in the result (Retryable), never thrown.</summary>
    public static AttemptResult Attempt(string host, int port, Offer offer, IReadOnlyList<SendItem> items,
        TransferSession session, SendOptions opts, Budget? budget, bool retrying, CancellationToken ct)
    {
        var res = new AttemptResult { Total = offer.TotalSize };
        Socket? s = null;
        var killers = new List<Action>();
        using var reg = ct.Register(() =>
        {
            SocketUtil.Kill(s);
            lock (killers) foreach (var k in killers) k();
        });
        JsonObject done;
        try
        {
            if (!retrying) session.SetState(TransferState.Connecting);
            s = SocketUtil.Connect(host, port, TimeSpan.FromSeconds(10), ct);
            res.Connected = true;
            budget?.Watch(s);
            Frames.SendAll(s, Frames.Header());
            Frames.Write(s, offer.ToJson());
            if (!retrying) session.SetState(TransferState.WaitingForAcceptance);
            SocketUtil.SetTimeouts(s, TimeSpan.FromSeconds(130));
            var resp = Frames.Read(s, "waiting for the receiver to accept");
            if (!Json.Truthy(resp["accepted"]))
            {
                var reason = Json.Str(resp["reason"]) ?? "declined";
                res.RejectReason = reason;
                res.Reason = $"rejected: {reason}";
                res.Retryable = retrying && reason == "busy";
                return res;
            }
            if (items.Count > 0 && offer.Caps.Contains(V11.CapMultistream) &&
                Json.StringList(resp["caps"]).Contains(V11.CapMultistream) && Json.Str(resp["session"]) is not null)
                done = Multistream(s, host, port, resp, offer, items, opts, budget, session, res, killers, ct);
            else
                done = Sequential(s, items, budget, session, res, ct);
        }
        catch (Exception e)
        {
            if (ct.IsCancellationRequested || e is CancelledException)
            {
                res.Cancelled = true;
                res.Reason = "Cancelled.";
                return res;
            }
            if (budget is { Tripped: true }) e = new SimulatedDropException(budget.Limit);
            res.Error = e;
            res.Reason = Errors.Explain(e, $"{host}:{port}");
            res.Retryable = Errors.IsNetwork(e);
            return res;
        }
        finally
        {
            res.Sent = session.WireBytes;
            res.Secs = session.Elapsed;
            SocketUtil.Kill(s);
        }
        res.Ok = Json.Truthy(done["ok"]);
        if (!res.Ok)
        {
            var reason = Json.Str(done["reason"]) ?? "error";
            res.Reason = $"receiver reported failure: {reason}";
            res.Retryable = reason == "incomplete";       // missing chunks: a retry resumes
        }
        return res;
    }

    static FileStream OpenForRead(string path)
    {
        try
        {
            return new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 0,
                FileOptions.SequentialScan);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            throw new LocalFileException($"cannot read {path}: {e.Message}", e);
        }
    }

    static int ReadAt(FileStream f, Span<byte> buf, long pos, string path)
    {
        try
        {
            int n = RandomAccess.Read(f.SafeFileHandle, buf, pos);
            if (n == 0) throw new LocalFileException($"{path} shrank while sending");
            return n;
        }
        catch (IOException e)
        {
            throw new LocalFileException($"cannot read {path}: {e.Message}", e);
        }
    }

    /// <summary>v1: all file bytes back to back on the one connection (also used for text).</summary>
    static JsonObject Sequential(Socket s, IReadOnlyList<SendItem> items, Budget? budget, TransferSession session,
        AttemptResult res, CancellationToken ct)
    {
        res.Mode = items.Count > 0 ? "v1" : "text";
        res.Streams = items.Count > 0 ? 1 : 0;
        session.Mode = res.Mode;
        session.Streams = res.Streams;
        session.BeginAttempt(0);
        session.SetState(TransferState.Transferring);
        SocketUtil.SetTimeouts(s, TimeSpan.FromSeconds(60));
        var buf = new byte[FerryProtocol.IoBuffer];
        foreach (var it in items)
        {
            using var f = OpenForRead(it.Path);
            long pos = 0;
            while (pos < it.Size)
            {
                ct.ThrowIfCancellationRequested();
                int want = (int)Math.Min(buf.Length, it.Size - pos);
                int n = ReadAt(f, buf.AsSpan(0, want), pos, it.Path);
                int k = budget?.Take(n) ?? n;
                Frames.SendAll(s, buf.AsSpan(0, k));
                pos += k;
                session.AddBytes(k);
            }
        }
        res.WireSecs = session.Elapsed;
        SocketUtil.SetTimeouts(s, TimeSpan.FromSeconds(300));
        if (items.Count > 0) session.SetState(TransferState.Finishing);
        return Frames.Read(s, "waiting for DONE");
    }

    /// <summary>v1.1: missing chunks go through a shared queue drained by N parallel data connections.</summary>
    static JsonObject Multistream(Socket ctrl, string host, int port, JsonObject resp, Offer offer, IReadOnlyList<SendItem> items,
        SendOptions opts, Budget? budget, TransferSession session, AttemptResult res, List<Action> killers, CancellationToken ct)
    {
        long cs = offer.ChunkSize ?? V11.DefaultChunkSize;
        var have = items.Select(i => new ChunkSet(ChunkMath.ChunkCount(i.Size, cs))).ToArray();
        if (resp["have"] is JsonArray ha)
            foreach (var h in ha)
                if (h is JsonObject ho && Json.TryInt(ho["index"], out var idx) && idx >= 0 && idx < items.Count)
                    have[idx].AddRanges(ho["ranges"]);
        var jobs = new ConcurrentQueue<(int File, long Chunk)>();
        long skipped = 0;
        for (int i = 0; i < items.Count; i++)
            for (long c = 0; c < have[i].Count; c++)
            {
                if (have[i].Contains(c)) skipped += ChunkMath.ChunkLength(items[i].Size, cs, c);
                else jobs.Enqueue((i, c));
            }
        res.Skipped = skipped;
        long offered = Json.TryInt(resp["streams"], out var st) ? st : 1;
        int n = (int)Math.Min(Math.Max(1, Math.Min(Math.Min(offered, opts.Streams), V11.MaxStreams)), jobs.Count);
        res.Mode = "multistream";
        res.Streams = n;
        session.Mode = "multistream";
        session.Streams = n;
        session.IsResume = skipped > 0;
        session.BeginAttempt(skipped);
        session.SetState(TransferState.Transferring);

        var gate = new object();
        var errors = new List<Exception>();
        var socks = new List<Socket>();
        bool stop = false;
        void Abort(Exception e)
        {
            lock (gate)
            {
                errors.Add(e);
                stop = true;
                foreach (var x in socks) SocketUtil.Kill(x);
            }
        }
        bool Stopped() { lock (gate) return stop; }
        lock (killers) killers.Add(() => Abort(new CancelledException()));

        void Worker()
        {
            Socket? s = null;
            FileStream? f = null;
            int fi = -1;
            try
            {
                s = SocketUtil.Connect(host, port, TimeSpan.FromSeconds(10), ct);
                lock (gate)
                {
                    socks.Add(s);
                    if (stop) return;
                }
                budget?.Watch(s);
                SocketUtil.SetTimeouts(s, TimeSpan.FromSeconds(60));
                Frames.SendAll(s, Frames.Header());
                Frames.Write(s, new JsonObject { ["type"] = "join", ["session"] = Json.Str(resp["session"]) });
                var buf = new byte[FerryProtocol.IoBuffer];
                while (!Stopped() && jobs.TryDequeue(out var job))
                {
                    var (i, c) = job;
                    var it = items[i];
                    if (i != fi)
                    {
                        f?.Dispose();
                        f = OpenForRead(it.Path);
                        fi = i;
                    }
                    long pos = ChunkMath.ChunkOffset(c, cs), len = ChunkMath.ChunkLength(it.Size, cs, c), end = pos + len;
                    Frames.Write(s, new JsonObject { ["type"] = "chunk", ["index"] = i, ["chunk"] = c, ["length"] = len });
                    while (pos < end)
                    {
                        int want = (int)Math.Min(buf.Length, end - pos);
                        int got = ReadAt(f!, buf.AsSpan(0, want), pos, it.Path);
                        int k = budget?.Take(got) ?? got;
                        Frames.SendAll(s, buf.AsSpan(0, k));
                        pos += k;
                        session.AddBytes(k);
                    }
                }
                if (!Stopped())
                {
                    Frames.Write(s, new JsonObject { ["type"] = "end" });
                    try { s.Shutdown(SocketShutdown.Send); } catch { }
                }
            }
            catch (Exception e)
            {
                Abort(e);
            }
            finally
            {
                f?.Dispose();
                try { s?.Close(); } catch { }
            }
        }

        bool finished = false;
        var watcher = new Thread(() =>
        {
            // The receiver hanging up the control connection mid-transfer stops the streams.
            while (!Volatile.Read(ref finished))
            {
                if (SocketUtil.IsClosedByPeer(ctrl))
                {
                    if (!Volatile.Read(ref finished))
                        Abort(new PeerClosedException("the receiver hung up during the transfer"));
                    return;
                }
                Thread.Sleep(200);
            }
        }) { IsBackground = true, Name = "ferry-ctrl-watch" };
        var threads = Enumerable.Range(0, n).Select(_ => new Thread(Worker) { IsBackground = true, Name = "ferry-stream" }).ToList();
        foreach (var t in threads) t.Start();
        watcher.Start();
        foreach (var t in threads) t.Join();
        Volatile.Write(ref finished, true);
        lock (gate)
            if (errors.Count > 0)
            {
                var first = errors.FirstOrDefault(e => e is not CancelledException && e is not ObjectDisposedException
                                                       && !(e is SocketException se && se.SocketErrorCode == SocketError.Shutdown))
                            ?? errors[0];
                if (ct.IsCancellationRequested) throw new CancelledException();
                throw first;
            }
        res.WireSecs = session.Elapsed;
        Frames.Write(ctrl, new JsonObject { ["type"] = "complete" });
        session.SetState(TransferState.Finishing);
        SocketUtil.SetTimeouts(ctrl, TimeSpan.FromSeconds(300));
        return Frames.Read(ctrl, "waiting for DONE");
    }
}

/// <summary>
/// A send with the auto-reconnect rules of PROTOCOL v1.1: after a network failure of a transfer that
/// had connected, retry every 3 s for up to 2 min, re-locating the peer each time (resumes via the same
/// transferId). After giving up the session is Paused; <see cref="Resume"/> tries again.
/// </summary>
public sealed class Sender
{
    readonly LocalIdentity _me;
    readonly IReadOnlyList<SendItem> _items;
    readonly string? _text;
    readonly Func<(string Host, int Port)> _locate;
    readonly SendOptions _opts;
    CancellationTokenSource _cts = new();
    readonly object _lock = new();
    bool _running;
    public TransferSession Session { get; }
    public Offer Offer { get; }
    public AttemptResult? LastResult { get; private set; }
    public Action<string>? Log { get; set; }

    /// <param name="locate">Returns where the peer is now; throws (e.g. KeyNotFoundException) if it cannot be found.</param>
    public Sender(LocalIdentity me, IReadOnlyList<SendItem> items, string? text, Func<(string, int)> locate, SendOptions opts,
        TransferSession session)
    {
        _me = me;
        _items = items;
        _text = text;
        _locate = locate;
        _opts = opts;
        Session = session;
        Offer = TransferClient.BuildOffer(me, items, text, opts.UseV11);
        session.CancelHandler = Cancel;
        session.ResumeHandler = Resume;
    }

    public void Cancel()
    {
        lock (_lock) _cts.Cancel();
        if (!_running && Session.State == TransferState.Paused) Session.SetState(TransferState.Cancelled, error: "Cancelled.");
    }

    /// <summary>Start again after Paused/Failed (re-offering the same files resumes).</summary>
    public void Resume()
    {
        lock (_lock)
        {
            if (_running) return;
            _cts = new CancellationTokenSource();
        }
        _ = RunAsync(resumed: true);
    }

    public Task<AttemptResult> RunAsync(bool resumed = false)
    {
        lock (_lock)
        {
            if (_running) return Task.FromResult(LastResult ?? new AttemptResult());
            _running = true;
        }
        var tcs = new TaskCompletionSource<AttemptResult>(TaskCreationOptions.RunContinuationsAsynchronously);
        var t = new Thread(() =>
        {
            AttemptResult r;
            try { r = Run(resumed); }
            catch (Exception e)
            {
                r = new AttemptResult { Reason = e.Message, Error = e };
                Session.SetState(TransferState.Failed, error: e.Message);
            }
            finally { lock (_lock) _running = false; }
            LastResult = r;
            tcs.TrySetResult(r);
        }) { IsBackground = true, Name = "ferry-send" };
        t.Start();
        return tcs.Task;
    }

    /// <summary>Synchronous send with retries (used by RunAsync and headless mode).</summary>
    public AttemptResult Run(bool resumed = false)
    {
        var ct = _cts.Token;
        AttemptResult res;
        (string Host, int Port) where;
        if (resumed) Session.SetState(TransferState.Reconnecting, detail: "Resuming…");
        try { where = _locate(); }
        catch (Exception e)
        {
            res = new AttemptResult { Reason = e.Message, Retryable = true, Connected = resumed };
            if (!resumed)
            {
                Session.SetState(TransferState.Failed, error: e.Message);
                return LastResult = res;
            }
            where = ("", 0);
        }
        if (where.Port != 0)
        {
            var budget = !resumed && _opts.FailAfterBytes is { } fa ? new Budget(fa) : null;
            res = TransferClient.Attempt(where.Host, where.Port, Offer, _items, Session, _opts, budget, resumed, ct);
            if (Final(res, out var r1)) return LastResult = r1;
            // A resumed transfer that cannot connect at all still gets the reconnect window.
            bool canRetry = _opts.AutoReconnect && res.Retryable && (res.Connected || resumed);
            if (!canRetry)
            {
                Session.SetState(TransferState.Failed, error: res.Reason);
                return LastResult = res;
            }
        }
        else res = new AttemptResult { Reason = "peer not found", Retryable = true };
        var giveUp = Stopwatch.StartNew();
        int attempt = 1;
        while (giveUp.Elapsed < V11.ReconnectWindow)
        {
            attempt++;
            Log?.Invoke($"{res.Reason}");
            Log?.Invoke($"Reconnecting… in {V11.ReconnectInterval.TotalSeconds:0} s (attempt {attempt}, giving up in " +
                        $"{(V11.ReconnectWindow - giveUp.Elapsed).TotalSeconds:0} s)");
            Session.SetState(TransferState.Reconnecting, detail: res.Reason);
            if (ct.WaitHandle.WaitOne(V11.ReconnectInterval))
            {
                Session.SetState(TransferState.Cancelled, error: "Cancelled.");
                return LastResult = new AttemptResult { Cancelled = true, Reason = "Cancelled." };
            }
            try { where = _locate(); }
            catch (Exception e)
            {
                res = new AttemptResult { Reason = e.Message, Retryable = true };
                continue;
            }
            res = TransferClient.Attempt(where.Host, where.Port, Offer, _items, Session, _opts, null, true, ct);
            if (Final(res, out var r2)) return LastResult = r2;
            if (!res.Retryable)
            {
                Session.SetState(TransferState.Failed, error: res.Reason);
                return LastResult = res;
            }
        }
        Log?.Invoke($"Paused: could not reconnect within {V11.ReconnectWindow.TotalSeconds:0} s. Send the same files again " +
                    "to resume (the receiver keeps partial data for 7 days).");
        Session.SetState(TransferState.Paused, error: res.Reason);
        return LastResult = res;
    }

    bool Final(AttemptResult res, out AttemptResult r)
    {
        r = res;
        if (res.Ok)
        {
            Session.SetState(TransferState.Done);
            return true;
        }
        if (res.Cancelled)
        {
            Session.SetState(TransferState.Cancelled, error: "Cancelled.");
            return true;
        }
        if (res.RejectReason is { } why && !res.Retryable)
        {
            Session.SetState(TransferState.Declined, error: why switch
            {
                "declined" => "Declined by the other device.",
                "busy" => "The other device is busy with another transfer.",
                "timeout" => "Nobody answered on the other device.",
                "version" => "The other device runs an incompatible Ferry version.",
                _ => "The other device refused: " + why,
            });
            return true;
        }
        return false;
    }
}

public static class Mime
{
    static readonly Dictionary<string, string> Map = new(StringComparer.OrdinalIgnoreCase)
    {
        [".jpg"] = "image/jpeg", [".jpeg"] = "image/jpeg", [".png"] = "image/png", [".gif"] = "image/gif",
        [".webp"] = "image/webp", [".heic"] = "image/heic", [".bmp"] = "image/bmp", [".svg"] = "image/svg+xml",
        [".mp4"] = "video/mp4", [".mov"] = "video/quicktime", [".mkv"] = "video/x-matroska", [".webm"] = "video/webm",
        [".avi"] = "video/x-msvideo", [".mp3"] = "audio/mpeg", [".m4a"] = "audio/mp4", [".wav"] = "audio/x-wav",
        [".flac"] = "audio/flac", [".ogg"] = "audio/ogg", [".pdf"] = "application/pdf", [".zip"] = "application/zip",
        [".txt"] = "text/plain", [".md"] = "text/markdown", [".csv"] = "text/csv", [".html"] = "text/html",
        [".htm"] = "text/html", [".json"] = "application/json", [".xml"] = "application/xml",
        [".apk"] = "application/vnd.android.package-archive", [".exe"] = "application/x-msdownload",
        [".doc"] = "application/msword", [".docx"] = "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        [".xls"] = "application/vnd.ms-excel", [".xlsx"] = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        [".ppt"] = "application/vnd.ms-powerpoint", [".pptx"] = "application/vnd.openxmlformats-officedocument.presentationml.presentation",
        [".7z"] = "application/x-7z-compressed", [".rar"] = "application/vnd.rar", [".gz"] = "application/gzip",
        [".tar"] = "application/x-tar", [".dmg"] = "application/x-apple-diskimage",
    };

    public static string? Guess(string name)
    {
        var ext = Path.GetExtension(name.Replace('/', Path.DirectorySeparatorChar));
        return ext.Length > 0 && Map.TryGetValue(ext, out var m) ? m : null;
    }
}
