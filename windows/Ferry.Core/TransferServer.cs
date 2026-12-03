using System.Collections.Concurrent;
using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Text.Json.Nodes;

namespace Ferry.Core;

/// <summary>An offer waiting for (or past) the user's decision.</summary>
public sealed class IncomingOffer
{
    public required Offer Offer { get; init; }
    public required string RemoteAddress { get; init; }
    /// <summary>v1.1 flow (resumable, multistream).</summary>
    public bool IsResumable { get; init; }
    /// <summary>A previously accepted transfer is being resumed (auto-accepted).</summary>
    public bool IsResume { get; set; }
    public long ResumeBytes { get; set; }
    public string? TransferId => IsResumable ? Offer.TransferId : null;
}

public readonly record struct OfferDecision(bool Accept, string Reason = "declined")
{
    public static OfferDecision Accepted => new(true, "");
    public static OfferDecision Declined => new(false, "declined");
}

public interface ITransferServerHandler
{
    /// <summary>Where files go (created if missing).</summary>
    string DownloadDirectory { get; }
    /// <summary>Ask the user (or auto-accept). <paramref name="withdrawn"/> fires if the sender gives up or 120 s pass.</summary>
    Task<OfferDecision> DecideAsync(IncomingOffer offer, CancellationToken withdrawn);
    void OfferWithdrawn(IncomingOffer offer, bool timedOut);
    void TransferStarted(IncomingOffer offer, TransferSession session);
    void TextReceived(IncomingOffer offer, string text);
    /// <summary><paramref name="saved"/> is null on failure (then <paramref name="error"/> is set).</summary>
    void TransferFinished(IncomingOffer offer, TransferSession session, IReadOnlyList<string>? saved, Exception? error);
}

/// <summary>
/// Receiving side of PROTOCOL.md: v1 (sequential) and v1.1 (control connection + parallel data
/// connections, resumable). One transfer (and one prompt) at a time; a re-offer of the same
/// (senderId, transferId) replaces a stale session whose drop was not noticed yet.
/// </summary>
public sealed class TransferServer : IDisposable
{
    readonly ITransferServerHandler _handler;
    Socket? _listener;
    readonly SemaphoreSlim _busy = new(1, 1);
    readonly object _currentLock = new();
    (string SenderId, string Tid)? _currentKey;
    Socket? _currentConn;
    readonly ConcurrentDictionary<string, RxSession> _sessions = new();
    readonly ConcurrentDictionary<Socket, byte> _conns = new();
    volatile bool _stopped;

    /// <summary>v1 only: ignore caps (no resume / multistream), like ferry.py --v1.</summary>
    public bool Legacy { get; set; }
    /// <summary>"streams" advertised in v1.1 responses (1–8).</summary>
    public int Streams { get; set; } = V11.ReceiverStreams;
    public int Port { get; private set; }
    public Action<string>? Log { get; set; }

    public TransferServer(ITransferServerHandler handler) => _handler = handler;

    /// <summary>Binds the preferred port, or any free port if it is busy. Returns the bound port.</summary>
    public int Start(int preferredPort = FerryProtocol.TcpPort, IPAddress? address = null)
    {
        address ??= IPAddress.Any;
        Socket Bind(int port)
        {
            var s = new Socket(address.AddressFamily, SocketType.Stream, ProtocolType.Tcp);
            try
            {
                if (OperatingSystem.IsWindows()) s.ExclusiveAddressUse = true;   // nobody may steal our port
                SocketUtil.Tune(s);
                s.Bind(new IPEndPoint(address, port));
                s.Listen(64);
                return s;
            }
            catch
            {
                s.Dispose();
                throw;
            }
        }
        try { _listener = Bind(preferredPort); }
        catch (SocketException) when (preferredPort != 0) { _listener = Bind(0); }
        Port = ((IPEndPoint)_listener.LocalEndPoint!).Port;
        _stopped = false;
        try
        {
            Directory.CreateDirectory(_handler.DownloadDirectory);
            PartialTransfer.PurgeExpired(_handler.DownloadDirectory);
            DestinationResolver.RemoveStalePartials(_handler.DownloadDirectory, TimeSpan.FromMinutes(5));
        }
        catch (Exception e) { Log?.Invoke($"cleanup failed: {e.Message}"); }
        var t = new Thread(AcceptLoop) { IsBackground = true, Name = "ferry-accept" };
        t.Start();
        return Port;
    }

    void AcceptLoop()
    {
        var l = _listener;
        while (!_stopped && l is not null)
        {
            Socket conn;
            try { conn = l.Accept(); }
            catch (Exception)
            {
                if (_stopped) return;
                Thread.Sleep(50);
                continue;
            }
            var t = new Thread(() => Handle(conn)) { IsBackground = true, Name = "ferry-conn" };
            t.Start();
        }
    }

    public void Stop()
    {
        _stopped = true;
        try { _listener?.Close(); } catch { }
        _listener = null;
        foreach (var c in _conns.Keys) SocketUtil.Kill(c);
    }

    public void Dispose() => Stop();

    void Handle(Socket conn)
    {
        string ip = (conn.RemoteEndPoint as IPEndPoint)?.Address is { } a
            ? (a.IsIPv4MappedToIPv6 ? a.MapToIPv4().ToString() : a.ToString()) : "?";
        _conns[conn] = 0;
        try
        {
            HandleInner(conn, ip);
        }
        catch (Exception e)
        {
            Log?.Invoke($"transfer from {ip} failed: {Errors.Explain(e, "sender " + ip)}");
        }
        finally
        {
            _conns.TryRemove(conn, out _);
            SocketUtil.Kill(conn);
        }
    }

    void HandleInner(Socket conn, string ip)
    {
        SocketUtil.Tune(conn);
        SocketUtil.SetTimeouts(conn, TimeSpan.FromSeconds(30));
        var hdr = new byte[5];
        Frames.ReceiveExact(conn, hdr, "reading the protocol header");
        if (!Frames.IsValidHeader(hdr))
        {
            try { Frames.Write(conn, Responses.Decline("version")); } catch { }
            return;
        }
        var first = Frames.Read(conn, "reading the first message");
        if (Json.Str(first["type"]) == "join" && !Legacy) DataConnection(conn, ip, first);
        else OfferConnection(conn, ip, first);
    }

    // ------------------------------------------------------------ offers

    bool Acquire((string, string)? key, Socket conn)
    {
        if (_busy.Wait(0)) return true;
        Socket? stale = null;
        lock (_currentLock)
        {
            if (key is not null && _currentKey is not null && _currentKey.Value.Equals(key.Value))
                stale = _currentConn;
        }
        if (stale is null) return false;
        // The same transfer is re-offered: the sender reconnected after a drop we have not noticed
        // yet. Kill the stale control connection; its teardown keeps the partial data.
        Log?.Invoke("same transfer re-offered: dropping the stale connection");
        SocketUtil.Kill(stale);
        foreach (var s in _sessions.Values.Where(s => s.Control == stale)) s.KillAll();
        return _busy.Wait(TimeSpan.FromSeconds(20));
    }

    void OfferConnection(Socket conn, string ip, JsonObject first)
    {
        Offer offer;
        try { offer = Offer.Parse(first); }
        catch (ProtocolException e)
        {
            Log?.Invoke($"bad offer from {ip}: {e.Message}");
            Frames.Write(conn, Responses.Decline("error"));
            return;
        }
        string tid = "";
        long cs = 0;
        bool v11 = !Legacy && offer.TryV11(out tid, out cs);
        (string, string)? key = v11 ? (offer.SenderId, tid) : null;
        if (!Acquire(key, conn))
        {
            Frames.Write(conn, Responses.Decline("busy"));
            return;
        }
        try
        {
            lock (_currentLock) { _currentKey = key; _currentConn = conn; }
            var dir = _handler.DownloadDirectory;
            Directory.CreateDirectory(dir);
            try { PartialTransfer.PurgeExpired(dir); } catch { }
            var io = new IncomingOffer { Offer = offer, RemoteAddress = ip, IsResumable = v11 };
            if (v11) ReceiveV11(conn, io, dir, tid, cs);
            else ReceiveV1(conn, io, dir);
        }
        finally
        {
            lock (_currentLock) { _currentKey = null; _currentConn = null; }
            _busy.Release();
        }
    }

    /// <summary>Asks the handler, polling for the sender withdrawing and the 120 s limit.
    /// Returns null if the sender went away.</summary>
    OfferDecision? Decide(IncomingOffer io, Socket conn)
    {
        using var cts = new CancellationTokenSource();
        Task<OfferDecision> task;
        try { task = _handler.DecideAsync(io, cts.Token); }
        catch (Exception e)
        {
            Log?.Invoke($"decision failed: {e.Message}");
            return new OfferDecision(false, "error");
        }
        var sw = Stopwatch.StartNew();
        while (true)
        {
            try
            {
                if (task.Wait(200))
                    return task.Result;
            }
            catch (Exception)
            {
                return new OfferDecision(false, cts.IsCancellationRequested ? "timeout" : "error");
            }
            if (sw.Elapsed > FerryProtocol.DecisionTimeout)
            {
                cts.Cancel();
                SafeCall(() => _handler.OfferWithdrawn(io, true));
                return new OfferDecision(false, "timeout");
            }
            if (SocketUtil.IsClosedByPeer(conn) || _stopped)
            {
                cts.Cancel();
                SafeCall(() => _handler.OfferWithdrawn(io, false));
                return null;
            }
        }
    }

    void SafeCall(Action a)
    {
        try { a(); } catch (Exception e) { Log?.Invoke($"handler error: {e.Message}"); }
    }

    static string Reason(string? r) => r is "declined" or "busy" or "timeout" or "version" or "error" ? r : "declined";

    // ------------------------------------------------------------ v1: one connection, files back to back

    void ReceiveV1(Socket conn, IncomingOffer io, string dir)
    {
        var offer = io.Offer;
        var d = Decide(io, conn);
        if (d is null) return;
        if (!d.Value.Accept)
        {
            Frames.Write(conn, Responses.Decline(Reason(d.Value.Reason)));
            return;
        }
        Frames.Write(conn, Responses.AcceptV1());
        if (offer.IsText)
        {
            SafeCall(() => _handler.TextReceived(io, offer.Text ?? ""));
            Frames.Write(conn, Responses.Done(true));
            return;
        }
        var session = new TransferSession(TransferDirection.Receive, PeerLabel(offer, io), offer.Files.Count, offer.TotalSize)
        {
            PeerPlatform = offer.Platform, PeerId = offer.SenderId, Mode = "v1", Streams = 1,
            Summary = Summarize(offer),
        };
        bool cancelled = false;
        session.CancelHandler = () => { cancelled = true; SocketUtil.Kill(conn); };
        SafeCall(() => _handler.TransferStarted(io, session));
        session.SetState(TransferState.Transferring);
        var resolver = new DestinationResolver(dir);
        var saved = new List<string>();
        try
        {
            SocketUtil.SetTimeouts(conn, TimeSpan.FromSeconds(60));
            var buf = new byte[FerryProtocol.IoBuffer];
            foreach (var f in offer.Files)
            {
                var final = resolver.Destination(f.Name);
                var partial = DestinationResolver.PartialPath(final);
                try
                {
                    using (var fs = DestinationResolver.CreatePartial(partial))
                    {
                        long left = f.Size;
                        while (left > 0)
                        {
                            int n = conn.Receive(buf, 0, (int)Math.Min(buf.Length, left), SocketFlags.None);
                            if (n == 0)
                                throw new PeerClosedException($"receiving {f.Name} ({f.Size - left} of {f.Size} bytes)");
                            fs.Write(buf, 0, n);
                            left -= n;
                            session.AddBytes(n);
                        }
                        fs.Flush(flushToDisk: true);
                    }
                    saved.Add(resolver.Commit(partial, final));
                }
                catch
                {
                    try { File.Delete(partial); } catch { }        // v1: drop the partial file
                    throw;
                }
            }
        }
        catch (Exception e)
        {
            if (e is IOException or LocalFileException or UnauthorizedAccessException)
            {
                try { Frames.Write(conn, Responses.Done(false, "could not save files: " + e.Message)); } catch { }
            }
            Finish(io, session, null, cancelled ? new CancelledException() : e, saved);
            return;
        }
        session.SetState(TransferState.Finishing);
        Frames.Write(conn, Responses.Done(true));
        Finish(io, session, saved, null, saved, resolver);
    }

    void Finish(IncomingOffer io, TransferSession session, List<string>? saved, Exception? error, List<string> partialSaved,
        DestinationResolver? resolver = null)
    {
        if (error is null)
        {
            session.SavedItems = saved!;
            session.TopLevelItems = resolver?.TopLevelItems.ToList() ?? saved!;
            session.SetState(TransferState.Done);
        }
        else if (error is CancelledException)
        {
            session.SavedItems = partialSaved;
            session.SetState(TransferState.Cancelled, error: "Cancelled.");
        }
        else
        {
            session.SavedItems = partialSaved;
            session.SetState(TransferState.Failed, error: Errors.Explain(error, "the sender"));
        }
        SafeCall(() => _handler.TransferFinished(io, session, saved, error));
    }

    static string PeerLabel(Offer o, IncomingOffer io) => string.IsNullOrWhiteSpace(o.SenderName) ? io.RemoteAddress : o.SenderName;

    public static string Summarize(Offer o)
    {
        if (o.IsText) return "text";
        if (o.Files.Count == 1) return Sanitizer.Components(o.Files[0].Name)[^1];
        var tops = o.Files.Select(f => Sanitizer.Components(f.Name)).Where(p => p.Count > 1).Select(p => p[0]).Distinct().ToList();
        if (tops.Count == 1 && o.Files.All(f => Sanitizer.Components(f.Name) is { Count: > 1 } p && p[0] == tops[0]))
            return $"{tops[0]} ({o.Files.Count} files)";
        return $"{o.Files.Count} files";
    }

    // ------------------------------------------------------------ v1.1

    void ReceiveV11(Socket conn, IncomingOffer io, string dir, string tid, long cs)
    {
        var offer = io.Offer;
        var part = PartialTransfer.Find(dir, offer, tid, cs);
        OfferDecision? d;
        if (part is { Accepted: true })
        {
            io.IsResume = true;
            io.ResumeBytes = part.HaveBytes();
            Log?.Invoke($"Resuming… transfer from '{offer.SenderName}': {io.ResumeBytes / 1e6:0.0} of {part.Total / 1e6:0.0} MB already here");
            d = OfferDecision.Accepted;
        }
        else d = Decide(io, conn);
        if (d is null) { part?.CloseFiles(); return; }
        if (!d.Value.Accept)
        {
            if (part is not null && d.Value.Reason == "declined") part.Discard();   // explicit decline drops resume state
            Frames.Write(conn, Responses.Decline(Reason(d.Value.Reason)));
            return;
        }
        bool resumed = part is not null;
        part ??= PartialTransfer.Create(dir, offer, tid, cs);
        part.Accepted = true;
        part.Start();
        part.Checkpoint();                       // remember the acceptance before any data
        long skipped = part.HaveBytes();
        var session = new TransferSession(TransferDirection.Receive, PeerLabel(offer, io), offer.Files.Count, offer.TotalSize)
        {
            PeerPlatform = offer.Platform, PeerId = offer.SenderId, Mode = "multistream", IsResume = resumed && skipped > 0,
            Summary = Summarize(offer),
        };
        session.BeginAttempt(skipped);
        var sess = new RxSession(V11.RandomToken(), part, session, conn);
        bool userCancelled = false;
        session.CancelHandler = () => { userCancelled = true; SocketUtil.Kill(conn); sess.KillAll(); };
        SafeCall(() => _handler.TransferStarted(io, session));
        _sessions[sess.Token] = sess;
        List<string>? paths = null;
        Exception? error = null;
        var resolver = new DestinationResolver(dir);
        try
        {
            Frames.Write(conn, Responses.AcceptV11(sess.Token, Math.Clamp(Streams, 1, V11.MaxStreams), part.HaveJson()));
            session.SetState(TransferState.Transferring);
            paths = RunSession(conn, sess, resolver, out var incomplete);
            if (incomplete) error = new FerryException("incomplete: some chunks are missing; partial data kept for resume");
        }
        catch (Exception e) { error = e; }
        finally
        {
            _sessions.TryRemove(sess.Token, out _);
            sess.Drain(TimeSpan.FromSeconds(5));
            session.Streams = sess.Joins;
            if (paths is null)
            {
                try { part.Checkpoint(); } catch { }
                part.CloseFiles();
            }
        }
        if (userCancelled)
        {
            part.Discard();
            Finish(io, session, null, new CancelledException(), []);
            return;
        }
        if (error is not null || paths is null)
        {
            error ??= new FerryException("incomplete");
            Log?.Invoke($"transfer from '{offer.SenderName}' interrupted: {Errors.Explain(error, "sender " + io.RemoteAddress)}; " +
                        $"kept {part.HaveBytes() / 1e6:0.0} of {part.Total / 1e6:0.0} MB for resume");
            Finish(io, session, null, error, []);
            return;
        }
        Finish(io, session, paths, null, paths, resolver);
    }

    /// <summary>Control connection: idle until "complete", then verify and finalize.</summary>
    List<string>? RunSession(Socket conn, RxSession sess, DestinationResolver resolver, out bool incomplete)
    {
        incomplete = false;
        var part = sess.Part;
        var lastCkpt = Stopwatch.StartNew();
        SocketUtil.SetTimeouts(conn, TimeSpan.FromSeconds(30));
        while (true)
        {
            if (conn.Poll(1_000_000, SelectMode.SelectRead))
            {
                var m = Frames.Read(conn, "waiting for 'complete'");
                if (Json.Str(m["type"]) == "complete") break;
            }
            if (_stopped) throw new FerryException("receiver stopped");
            if (sess.IdleFor > V11.IdleTimeout)
                throw new TimeoutException($"no data from the sender for {V11.IdleTimeout.TotalSeconds:0} s");
            if (lastCkpt.Elapsed >= TimeSpan.FromSeconds(2))
            {
                part.Checkpoint();
                lastCkpt.Restart();
            }
        }
        sess.Session.SetState(TransferState.Finishing);
        sess.Drain(TimeSpan.FromSeconds(60));   // the sender ended every stream before 'complete'; let the last chunks land
        part.Checkpoint();
        long missing = part.MissingChunks();
        if (missing > 0)
        {
            Frames.Write(conn, Responses.Done(false, "incomplete"));
            Log?.Invoke($"incomplete: {missing} chunk(s) missing; partial kept for resume");
            incomplete = true;
            return null;
        }
        List<string> paths;
        try
        {
            paths = part.Finalize(resolver);
        }
        catch (Exception e)
        {
            try { Frames.Write(conn, Responses.Done(false, "could not save files: " + e.Message)); } catch { }
            throw;
        }
        Frames.Write(conn, Responses.Done(true));
        return paths;
    }

    void DataConnection(Socket conn, string ip, JsonObject join)
    {
        var token = Json.Str(join["session"]);
        if (token is null || !_sessions.TryGetValue(token, out var sess) || !sess.Join(conn))
        {
            Log?.Invoke($"{ip}: data connection for an unknown or finished session; closing it");
            return;
        }
        var part = sess.Part;
        var buf = new byte[FerryProtocol.IoBuffer];
        try
        {
            SocketUtil.SetTimeouts(conn, TimeSpan.FromSeconds(60));
            while (true)
            {
                var m = Frames.Read(conn, "waiting for the next chunk");
                var type = Json.Str(m["type"]);
                if (type == "end") return;
                bool okI = Json.TryInt(m["index"], out var i);
                bool okC = Json.TryInt(m["chunk"], out var c);
                bool okN = Json.TryInt(m["length"], out var n);
                long want = type == "chunk" && okI && okC ? part.ExpectedLength(i, c) : -1;
                if (want < 0 || !okN || n != want)
                    throw new ProtocolException($"rejected chunk index={m["index"]?.ToJsonString()} chunk={m["chunk"]?.ToJsonString()} " +
                                                $"length={m["length"]?.ToJsonString()}: " + (want < 0 ? "out of range" : $"expected length {want}"));
                long offset = ChunkMath.ChunkOffset(c, part.ChunkSize), left = n;
                while (left > 0)
                {
                    int k = (int)Math.Min(buf.Length, left);
                    Frames.ReceiveExact(conn, buf.AsSpan(0, k), "receiving chunk data");
                    part.Write((int)i, offset, buf.AsSpan(0, k));
                    offset += k;
                    left -= k;
                    sess.Got(k);
                }
                part.Mark((int)i, c);                  // only after every byte of it was written
            }
        }
        catch (Exception e)
        {
            Log?.Invoke($"data connection from {ip} closed: {Errors.Explain(e, "sender " + ip)}");
        }
        finally
        {
            sess.Leave(conn);
        }
    }

    /// <summary>Runtime side of an accepted v1.1 transfer that data connections join via the token.</summary>
    sealed class RxSession(string token, PartialTransfer part, TransferSession session, Socket control)
    {
        public string Token { get; } = token;
        public PartialTransfer Part { get; } = part;
        public TransferSession Session { get; } = session;
        public Socket Control { get; } = control;
        readonly object _lock = new();
        readonly HashSet<Socket> _socks = [];
        int _active;
        bool _joinable = true;
        public int Joins { get; private set; }
        readonly Stopwatch _idle = Stopwatch.StartNew();

        /// <summary>Time since the last data arrived (or the last join).</summary>
        public TimeSpan IdleFor { get { lock (_lock) return _idle.Elapsed; } }

        public bool Join(Socket s)
        {
            lock (_lock)
            {
                if (!_joinable || _active >= V11.ReceiverMaxDataConnections) return false;
                _active++;
                Joins++;
                _socks.Add(s);
                _idle.Restart();
                return true;
            }
        }

        public void Leave(Socket s)
        {
            lock (_lock)
            {
                _active--;
                _socks.Remove(s);
                Monitor.PulseAll(_lock);
            }
        }

        public void Got(int n)
        {
            lock (_lock) _idle.Restart();
            Session.AddBytes(n);
        }

        public void KillAll()
        {
            lock (_lock)
                foreach (var s in _socks) SocketUtil.Kill(s);
        }

        /// <summary>Refuse new joins, give joined connections <paramref name="wait"/> to finish, then cut them.</summary>
        public void Drain(TimeSpan wait)
        {
            lock (_lock)
            {
                _joinable = false;
                var sw = Stopwatch.StartNew();
                while (_active > 0 && sw.Elapsed < wait)
                    Monitor.Wait(_lock, wait - sw.Elapsed);
                if (_active == 0) return;
                foreach (var s in _socks) SocketUtil.Kill(s);
                sw.Restart();
                while (_active > 0 && sw.Elapsed < TimeSpan.FromSeconds(5))
                    Monitor.Wait(_lock, TimeSpan.FromSeconds(5) - sw.Elapsed);
            }
        }
    }
}
