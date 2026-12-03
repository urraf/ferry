using System.Buffers.Binary;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Ferry.Core;

/// <summary>Constants of PROTOCOL.md v1.</summary>
public static class FerryProtocol
{
    public const int TcpPort = 47000;
    public const int UdpPort = 47001;
    public const string ServiceType = "_ferry._tcp";
    public const byte Version = 1;
    public static ReadOnlySpan<byte> Magic => "FERY"u8;
    public const int MaxFrame = 1 << 20;
    public const int IoBuffer = 1 << 20;
    public const int SocketBuffer = 4 << 20;
    public static readonly TimeSpan DecisionTimeout = TimeSpan.FromSeconds(120);
    public static readonly TimeSpan BeaconInterval = TimeSpan.FromSeconds(2);
    public static readonly TimeSpan BeaconPeerTtl = TimeSpan.FromSeconds(8);
    public const string Platform = "windows";
}

/// <summary>Constants of the v1.1 extension (resume + multistream).</summary>
public static class V11
{
    public const string CapResume = "resume";
    public const string CapMultistream = "multistream";
    public static readonly string[] Caps = [CapResume, CapMultistream];
    public const long DefaultChunkSize = 4 << 20;
    public const long MinChunkSize = 64 << 10;
    public const long MaxChunkSize = 64 << 20;
    /// <summary>Data connections a sender opens by default (PROTOCOL: min(response.streams, 4)).</summary>
    public const int SenderStreams = 4;
    /// <summary>Upper bound for --streams in test modes (same as ferry.py MAX_STREAMS).</summary>
    public const int MaxStreams = 8;
    /// <summary>"streams" this receiver advertises.</summary>
    public const int ReceiverStreams = 4;
    /// <summary>Hard cap of simultaneously joined data connections per session.</summary>
    public const int ReceiverMaxDataConnections = 8;
    /// <summary>Offers with more chunks than this fall back to the sequential v1 flow (bounds memory).</summary>
    public const long MaxTotalChunks = 1L << 24;
    public static readonly TimeSpan PartialTtl = TimeSpan.FromDays(7);
    public const string PartialDirName = ".ferry-partial";
    public static readonly TimeSpan ReconnectInterval = TimeSpan.FromSeconds(3);
    public static readonly TimeSpan ReconnectWindow = TimeSpan.FromMinutes(2);
    public static readonly TimeSpan IdleTimeout = TimeSpan.FromSeconds(120);

    public static bool IsValidHex32(string? s)
    {
        if (s is null || s.Length != 32) return false;
        foreach (var c in s)
            if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return false;
        return true;
    }

    public static string RandomToken() => Convert.ToHexStringLower(RandomNumberGenerator.GetBytes(16));
}

/// <summary>Overflow-safe chunk arithmetic (PROTOCOL v1.1 "Chunks").</summary>
public static class ChunkMath
{
    /// <summary>ceil(size / chunkSize); 0 for a 0-byte file. Never overflows.</summary>
    public static long ChunkCount(long size, long chunkSize)
    {
        if (size < 0) throw new ArgumentOutOfRangeException(nameof(size));
        if (chunkSize <= 0) throw new ArgumentOutOfRangeException(nameof(chunkSize));
        return size / chunkSize + (size % chunkSize != 0 ? 1 : 0);
    }

    /// <summary>Exact byte length of chunk <paramref name="chunk"/>, or -1 if it is out of range.</summary>
    public static long ChunkLength(long size, long chunkSize, long chunk)
    {
        if (size < 0 || chunkSize <= 0 || chunk < 0) return -1;
        long n = ChunkCount(size, chunkSize);
        if (chunk >= n) return -1;
        // chunk < n  =>  chunk * chunkSize < size <= long.MaxValue: cannot overflow.
        long start = chunk * chunkSize;
        return Math.Min(chunkSize, size - start);
    }

    /// <summary>Byte offset of a chunk; throws on overflow.</summary>
    public static long ChunkOffset(long chunk, long chunkSize) => checked(chunk * chunkSize);

    /// <summary>Total chunk count of a set of files, or null on overflow.</summary>
    public static long? TotalChunks(IEnumerable<long> sizes, long chunkSize)
    {
        long total = 0;
        foreach (var s in sizes)
        {
            if (s < 0) return null;
            long c = ChunkCount(s, chunkSize);
            if (total > long.MaxValue - c) return null;
            total += c;
        }
        return total;
    }

    /// <summary>Sum of sizes, or null on overflow / negative.</summary>
    public static long? SumSizes(IEnumerable<long> sizes)
    {
        long total = 0;
        foreach (var s in sizes)
        {
            if (s < 0 || total > long.MaxValue - s) return null;
            total += s;
        }
        return total;
    }
}

/// <summary>transferId = first 32 hex chars of SHA-256(senderId + "\n" + name\tsize\tmtimeMillis\n ...).</summary>
public static class TransferIdentity
{
    public static string Compute(string senderId, IEnumerable<(string Name, long Size, long MtimeMillis)> files)
    {
        var sb = new StringBuilder();
        sb.Append(senderId).Append('\n');
        foreach (var (name, size, mtime) in files)
            sb.Append(name).Append('\t').Append(size.ToString(System.Globalization.CultureInfo.InvariantCulture))
              .Append('\t').Append(mtime.ToString(System.Globalization.CultureInfo.InvariantCulture)).Append('\n');
        var hash = SHA256.HashData(Encoding.UTF8.GetBytes(sb.ToString()));
        return Convert.ToHexStringLower(hash)[..32];
    }

    /// <summary>Last-modified time in Unix milliseconds (floor), like Python's st_mtime_ns // 1_000_000.</summary>
    public static long MtimeMillis(DateTime lastWriteUtc)
    {
        long ticks = lastWriteUtc.ToUniversalTime().Ticks - DateTime.UnixEpoch.Ticks;
        long q = ticks / TimeSpan.TicksPerMillisecond;
        if (ticks < 0 && ticks % TimeSpan.TicksPerMillisecond != 0) q--;   // floor, not truncate
        return q;
    }
}

// ---------------------------------------------------------------- errors

public class FerryException : Exception
{
    public FerryException(string message, Exception? inner = null) : base(message, inner) { }
}

/// <summary>The other side sent something the protocol does not allow.</summary>
public sealed class ProtocolException : FerryException
{
    public ProtocolException(string message) : base(message) { }
}

/// <summary>The other side closed the TCP connection in the middle of something.</summary>
public sealed class PeerClosedException : FerryException
{
    public PeerClosedException(string what) : base($"connection closed by the other side while {what}") { }
}

/// <summary>--fail-after cut the connections on purpose.</summary>
public sealed class SimulatedDropException : FerryException
{
    public SimulatedDropException(long limit) : base($"--fail-after: simulated network drop after sending {limit} bytes") { }
}

/// <summary>A problem with a local file (not retryable by reconnecting).</summary>
public sealed class LocalFileException : FerryException
{
    public LocalFileException(string message, Exception? inner = null) : base(message, inner) { }
}

public sealed class CancelledException : FerryException
{
    public CancelledException() : base("Cancelled.") { }
}

public static class Errors
{
    /// <summary>Network-level problems a reconnect may fix.</summary>
    public static bool IsNetwork(Exception e) => e switch
    {
        SimulatedDropException or PeerClosedException => true,
        SocketException or TimeoutException => true,
        ObjectDisposedException => true,
        IOException io when io.InnerException is SocketException => true,
        LocalFileException or ProtocolException or CancelledException => false,
        IOException => true,
        _ => false,
    };

    /// <summary>One human-readable sentence for an exception. <paramref name="where"/> names the peer.</summary>
    public static string Explain(Exception e, string where)
    {
        var se = e as SocketException ?? e.InnerException as SocketException;
        return e switch
        {
            SimulatedDropException => e.Message,
            PeerClosedException => $"{where}: {e.Message} (it quit, cancelled, or the network dropped)",
            ProtocolException => $"protocol error from {where}: {e.Message}",
            LocalFileException => e.Message,
            CancelledException => "Cancelled.",
            TimeoutException => $"timed out talking to {where} (network unreachable or the peer stalled)",
            _ when se is not null => se.SocketErrorCode switch
            {
                SocketError.ConnectionRefused => $"connection refused by {where} (is the receiver running and listening on that port?)",
                SocketError.ConnectionReset => $"connection reset by {where} (it quit or the network dropped)",
                SocketError.TimedOut => $"timed out talking to {where} (network unreachable or the peer stalled)",
                SocketError.HostUnreachable or SocketError.NetworkUnreachable or SocketError.HostDown
                    or SocketError.NetworkDown or SocketError.AddressNotAvailable
                    => $"{where} is unreachable ({se.Message}); are both devices on the same network?",
                SocketError.Shutdown or SocketError.OperationAborted or SocketError.Interrupted
                    => $"connection to {where} was closed",
                _ => $"network error with {where}: {se.Message}",
            },
            ObjectDisposedException => $"connection to {where} was closed",
            IOException => $"network error with {where}: {e.Message}",
            FerryException => e.Message,
            _ => $"{e.GetType().Name}: {e.Message}",
        };
    }
}

// ---------------------------------------------------------------- JSON helpers

public static class Json
{
    static readonly JsonDocumentOptions DocOptions = new() { MaxDepth = 64 };
    static readonly JsonSerializerOptions WriteOptions = new()
    {
        Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
    };

    /// <summary>Parses a frame body; it must be a JSON object.</summary>
    public static JsonObject ParseObject(ReadOnlySpan<byte> utf8)
    {
        // JsonNode parses string contents lazily; reject invalid UTF-8 up front (ferry.py fails on decode too).
        if (!System.Text.Unicode.Utf8.IsValid(utf8)) throw new ProtocolException("frame is not valid UTF-8");
        JsonNode? node;
        try
        {
            node = JsonNode.Parse(utf8, documentOptions: DocOptions);
        }
        catch (JsonException e)
        {
            throw new ProtocolException("frame is not valid JSON: " + e.Message);
        }
        catch (ArgumentException e)
        {
            throw new ProtocolException("frame is not valid UTF-8 JSON: " + e.Message);
        }
        return node as JsonObject ?? throw new ProtocolException("frame is not a JSON object");
    }

    public static byte[] Serialize(JsonNode node) => Encoding.UTF8.GetBytes(node.ToJsonString(WriteOptions));

    public static string ToText(JsonNode node) => node.ToJsonString(WriteOptions);

    /// <summary>A JSON integer (not a bool, not a float, not a string) that fits in Int64.</summary>
    public static bool TryInt(JsonNode? n, out long value)
    {
        value = 0;
        if (n is not JsonValue v) return false;
        if (v.GetValueKind() != JsonValueKind.Number) return false;
        try
        {
            if (v.TryGetValue<long>(out value)) return true;
            if (v.TryGetValue<JsonElement>(out var el) && el.TryGetInt64(out value)) return true;
            if (v.TryGetValue<int>(out var i)) { value = i; return true; }
        }
        catch (Exception) { }
        return false;
    }

    public static string? Str(JsonNode? n)
    {
        if (n is JsonValue v && v.GetValueKind() == JsonValueKind.String) return v.GetValue<string>();
        return null;
    }

    public static bool? Bool(JsonNode? n)
    {
        if (n is JsonValue v)
        {
            var k = v.GetValueKind();
            if (k == JsonValueKind.True) return true;
            if (k == JsonValueKind.False) return false;
        }
        return null;
    }

    /// <summary>Python-ish truthiness used for "accepted"/"ok".</summary>
    public static bool Truthy(JsonNode? n) => Bool(n) == true;

    public static List<string> StringList(JsonNode? n)
    {
        var list = new List<string>();
        if (n is JsonArray a)
            foreach (var x in a)
                if (Str(x) is { } s) list.Add(s);
        return list;
    }
}

// ---------------------------------------------------------------- framing

/// <summary>"u32 big-endian length + JSON" frames and raw reads on a blocking socket.</summary>
public static class Frames
{
    public static byte[] Header()
    {
        var h = new byte[5];
        FerryProtocol.Magic.CopyTo(h);
        h[4] = FerryProtocol.Version;
        return h;
    }

    public static byte[] Encode(JsonNode obj)
    {
        var body = Json.Serialize(obj);
        if (body.Length > FerryProtocol.MaxFrame) throw new ProtocolException("outgoing frame too large");
        var buf = new byte[4 + body.Length];
        BinaryPrimitives.WriteUInt32BigEndian(buf, (uint)body.Length);
        body.CopyTo(buf, 4);
        return buf;
    }

    public static void Write(Socket s, JsonNode obj) => SendAll(s, Encode(obj));

    public static void Write(Stream s, JsonNode obj)
    {
        s.Write(Encode(obj));
        s.Flush();
    }

    public static void SendAll(Socket s, ReadOnlySpan<byte> data)
    {
        while (!data.IsEmpty)
        {
            int n = s.Send(data, SocketFlags.None);
            if (n <= 0) throw new PeerClosedException("sending data");
            data = data[n..];
        }
    }

    public static void ReceiveExact(Socket s, Span<byte> buf, string what)
    {
        int got = 0;
        while (got < buf.Length)
        {
            int n = s.Receive(buf[got..], SocketFlags.None);
            if (n == 0) throw new PeerClosedException(what);
            got += n;
        }
    }

    public static JsonObject Read(Socket s, string what = "reading a message")
    {
        Span<byte> len = stackalloc byte[4];
        ReceiveExact(s, len, what);
        uint n = BinaryPrimitives.ReadUInt32BigEndian(len);
        if (n > FerryProtocol.MaxFrame) throw new ProtocolException($"frame too large ({n} bytes)");
        var body = new byte[n];
        ReceiveExact(s, body, what);
        return Json.ParseObject(body);
    }

    /// <summary>Reads one frame from a stream (used by tests and by anything stream-based).</summary>
    public static JsonObject Read(Stream s, string what = "reading a message")
    {
        Span<byte> len = stackalloc byte[4];
        ReadExact(s, len, what);
        uint n = BinaryPrimitives.ReadUInt32BigEndian(len);
        if (n > FerryProtocol.MaxFrame) throw new ProtocolException($"frame too large ({n} bytes)");
        var body = new byte[n];
        ReadExact(s, body, what);
        return Json.ParseObject(body);
    }

    static void ReadExact(Stream s, Span<byte> buf, string what)
    {
        int got = 0;
        while (got < buf.Length)
        {
            int n = s.Read(buf[got..]);
            if (n == 0) throw new PeerClosedException(what);
            got += n;
        }
    }

    /// <summary>True if the 5-byte header is "FERY" + version 1.</summary>
    public static bool IsValidHeader(ReadOnlySpan<byte> h) =>
        h.Length == 5 && h[..4].SequenceEqual(FerryProtocol.Magic) && h[4] == FerryProtocol.Version;
}

public static class SocketUtil
{
    public static void Tune(Socket s)
    {
        try { s.SendBufferSize = FerryProtocol.SocketBuffer; } catch { }
        try { s.ReceiveBufferSize = FerryProtocol.SocketBuffer; } catch { }
        try { s.NoDelay = true; } catch { }
    }

    /// <summary>Kill a socket from another thread (unblocks any pending Send/Receive on it).</summary>
    public static void Kill(Socket? s)
    {
        if (s is null) return;
        try { s.Shutdown(SocketShutdown.Both); } catch { }
        try { s.Close(); } catch { }
    }

    public static Socket Connect(string host, int port, TimeSpan timeout, CancellationToken ct = default)
    {
        Exception? last = null;
        IEnumerable<System.Net.IPAddress> addrs;
        if (System.Net.IPAddress.TryParse(host, out var ip)) addrs = [ip];
        else addrs = System.Net.Dns.GetHostAddresses(host)
            .OrderBy(a => a.AddressFamily == AddressFamily.InterNetwork ? 0 : 1);
        foreach (var a in addrs)
        {
            var s = new Socket(a.AddressFamily, SocketType.Stream, ProtocolType.Tcp);
            try
            {
                using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                cts.CancelAfter(timeout);
                s.ConnectAsync(new System.Net.IPEndPoint(a, port), cts.Token).AsTask().GetAwaiter().GetResult();
                Tune(s);
                return s;
            }
            catch (OperationCanceledException)
            {
                s.Dispose();
                if (ct.IsCancellationRequested) throw new CancelledException();
                last = new TimeoutException($"connecting to {host}:{port} timed out");
            }
            catch (Exception e)
            {
                s.Dispose();
                last = e;
            }
        }
        throw last ?? new SocketException((int)SocketError.HostNotFound);
    }

    /// <summary>True if the peer closed (or reset) the connection; never consumes data.</summary>
    public static bool IsClosedByPeer(Socket s)
    {
        try
        {
            if (!s.Poll(0, SelectMode.SelectRead)) return false;
            Span<byte> one = stackalloc byte[1];
            return s.Receive(one, SocketFlags.Peek) == 0;
        }
        catch (SocketException) { return true; }
        catch (ObjectDisposedException) { return true; }
    }

    public static void SetTimeouts(Socket s, TimeSpan recv, TimeSpan? send = null)
    {
        s.ReceiveTimeout = (int)recv.TotalMilliseconds;
        s.SendTimeout = (int)(send ?? recv).TotalMilliseconds;
    }
}
