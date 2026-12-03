using System.Diagnostics;

namespace Ferry.Core;

public enum TransferDirection { Send, Receive }

public enum TransferState
{
    Connecting,
    WaitingForAcceptance,
    Transferring,
    Finishing,
    Reconnecting,
    Done,
    Failed,
    Declined,
    Cancelled,
    Paused,
}

/// <summary>
/// Live state of one transfer (either direction). Thread-safe; <see cref="Updated"/> fires at most
/// ~10 times per second plus on every state change.
/// </summary>
public sealed class TransferSession
{
    public Guid Id { get; } = Guid.NewGuid();
    public TransferDirection Direction { get; }
    public string PeerName { get; set; }
    public string PeerPlatform { get; set; } = "";
    public string? PeerId { get; set; }
    public int FileCount { get; set; }
    public long TotalBytes { get; set; }
    public string Summary { get; set; } = "";
    public bool IsText { get; set; }

    long _bytesDone, _wireBytes, _resumedBytes;
    public long BytesDone => Interlocked.Read(ref _bytesDone);
    /// <summary>Payload bytes moved over the network in the current attempt.</summary>
    public long WireBytes => Interlocked.Read(ref _wireBytes);
    public long ResumedBytes => Interlocked.Read(ref _resumedBytes);
    public int Streams { get; set; }
    public bool IsResume { get; set; }
    public string Mode { get; set; } = "";

    TransferState _state = TransferState.Connecting;
    public TransferState State => _state;
    public string? Error { get; private set; }
    public string? StatusDetail { get; private set; }
    public IReadOnlyList<string> SavedItems { get; set; } = [];
    public IReadOnlyList<string> TopLevelItems { get; set; } = [];

    readonly Stopwatch _clock = Stopwatch.StartNew();
    double _startedAt = -1, _finishedAt = -1;
    readonly object _lock = new();
    readonly Queue<(double T, long Bytes)> _samples = new();
    double _lastNotify;

    public event Action<TransferSession>? Updated;

    /// <summary>Set by the owner: asks the transfer to stop (sender: cancel; receiver: abort + discard).</summary>
    public Action? CancelHandler { get; set; }
    public Action? ResumeHandler { get; set; }

    public TransferSession(TransferDirection direction, string peerName, int fileCount, long totalBytes)
    {
        Direction = direction;
        PeerName = peerName;
        FileCount = fileCount;
        TotalBytes = totalBytes;
    }

    public bool IsActive => _state is TransferState.Connecting or TransferState.WaitingForAcceptance
        or TransferState.Transferring or TransferState.Finishing or TransferState.Reconnecting;

    public void SetState(TransferState s, string? detail = null, string? error = null)
    {
        lock (_lock)
        {
            if (s == TransferState.Transferring && _startedAt < 0) _startedAt = _clock.Elapsed.TotalSeconds;
            if (s is TransferState.Done or TransferState.Failed or TransferState.Cancelled or TransferState.Declined
                or TransferState.Paused)
                _finishedAt = _clock.Elapsed.TotalSeconds;
            else _finishedAt = -1;
            if (s is TransferState.Reconnecting or TransferState.Transferring && _state != s) _samples.Clear();
            _state = s;
            StatusDetail = detail;
            if (error is not null || s is TransferState.Done or TransferState.Transferring) Error = error;
        }
        Notify(force: true);
    }

    /// <summary>Resets byte counters for a new attempt that already has <paramref name="resumed"/> bytes on the receiver.</summary>
    public void BeginAttempt(long resumed)
    {
        Interlocked.Exchange(ref _resumedBytes, resumed);
        Interlocked.Exchange(ref _bytesDone, resumed);
        Interlocked.Exchange(ref _wireBytes, 0);
        lock (_lock) _samples.Clear();
        Notify(force: true);
    }

    public void AddBytes(long n)
    {
        Interlocked.Add(ref _bytesDone, n);
        Interlocked.Add(ref _wireBytes, n);
        Notify(force: false);
    }

    public double Elapsed
    {
        get
        {
            lock (_lock)
            {
                if (_startedAt < 0) return 0;
                var end = _finishedAt >= 0 ? _finishedAt : _clock.Elapsed.TotalSeconds;
                return Math.Max(end - _startedAt, 1e-6);
            }
        }
    }

    /// <summary>Speed over the last ~3 s.</summary>
    public double BytesPerSecond
    {
        get
        {
            lock (_lock)
            {
                if (_finishedAt >= 0) return Elapsed > 0 ? WireBytes / Elapsed : 0;
                var now = _clock.Elapsed.TotalSeconds;
                var wire = WireBytes;
                _samples.Enqueue((now, wire));
                while (_samples.Count > 2 && now - _samples.Peek().T > 3) _samples.Dequeue();
                var (t0, b0) = _samples.Peek();
                if (now - t0 < 0.25)
                    return _startedAt >= 0 && now - _startedAt > 0.05 ? wire / (now - _startedAt) : 0;
                return (wire - b0) / (now - t0);
            }
        }
    }

    public double? EtaSeconds
    {
        get
        {
            var bps = BytesPerSecond;
            if (bps <= 1 || _state != TransferState.Transferring) return null;
            return Math.Max(0, TotalBytes - BytesDone) / bps;
        }
    }

    public double Fraction => TotalBytes > 0 ? Math.Clamp(BytesDone / (double)TotalBytes, 0, 1)
        : (_state == TransferState.Done ? 1 : 0);

    void Notify(bool force)
    {
        var now = _clock.Elapsed.TotalSeconds;
        if (!force)
        {
            lock (_lock)
            {
                if (now - _lastNotify < 0.1) return;
                _lastNotify = now;
            }
        }
        else lock (_lock) _lastNotify = now;
        try { Updated?.Invoke(this); } catch { }
    }
}

public static class Fmt
{
    public static string Bytes(long n)
    {
        if (n < 1000) return $"{n} B";
        string[] u = ["KB", "MB", "GB", "TB"];
        double v = n;
        int i = -1;
        do { v /= 1000; i++; } while (v >= 1000 && i < u.Length - 1);
        return v >= 100 ? $"{v:0} {u[i]}" : v >= 10 ? $"{v:0.0} {u[i]}" : $"{v:0.##} {u[i]}";
    }

    public static string Rate(double bytesPerSecond) => $"{bytesPerSecond / 1e6:0.0} MB/s";

    public static string Eta(double? seconds)
    {
        if (seconds is not { } s || double.IsNaN(s) || double.IsInfinity(s)) return "";
        if (s < 1) return "less than a second left";
        if (s < 60) return $"{Math.Ceiling(s):0} s left";
        if (s < 3600) return $"{Math.Floor(s / 60):0} min {Math.Floor(s % 60):0} s left";
        return $"{Math.Floor(s / 3600):0} h {Math.Floor(s % 3600 / 60):0} min left";
    }
}
