using System.Text.Json.Nodes;

namespace Ferry.Core;

public sealed record FileEntry(string Name, long Size, string? Mime);

/// <summary>OFFER frame (v1 + optional v1.1 fields).</summary>
public sealed class Offer
{
    public string SenderId { get; init; } = "";
    public string SenderName { get; init; } = "";
    public string Platform { get; init; } = "";
    public List<FileEntry> Files { get; init; } = [];
    public long TotalSize { get; init; }
    public string? Text { get; init; }
    public List<string> Caps { get; init; } = [];
    public string? TransferId { get; init; }
    public long? ChunkSize { get; init; }

    public bool IsText => Files.Count == 0;

    public JsonObject ToJson()
    {
        var files = new JsonArray();
        foreach (var f in Files)
            files.Add(new JsonObject { ["name"] = f.Name, ["size"] = f.Size, ["mime"] = f.Mime });
        var o = new JsonObject
        {
            ["type"] = "offer",
            ["senderId"] = SenderId,
            ["senderName"] = SenderName,
            ["platform"] = Platform,
            ["files"] = files,
            ["totalSize"] = TotalSize,
            ["text"] = Files.Count == 0 ? Text : null,
        };
        if (Caps.Count > 0)
        {
            var caps = new JsonArray();
            foreach (var c in Caps) caps.Add(c);
            o["caps"] = caps;
        }
        if (TransferId is not null) o["transferId"] = TransferId;
        if (ChunkSize is not null) o["chunkSize"] = ChunkSize.Value;
        return o;
    }

    /// <summary>Parses and validates an untrusted OFFER. Throws ProtocolException if it is not acceptable
    /// (the receiver answers reason "error").</summary>
    public static Offer Parse(JsonObject o)
    {
        if (Json.Str(o["type"]) != "offer") throw new ProtocolException("first message is not an offer");
        var files = new List<FileEntry>();
        var fn = o["files"];
        if (fn is not null && fn is not JsonArray && !(fn is JsonValue v0 && v0.GetValueKind() == System.Text.Json.JsonValueKind.Null))
            throw new ProtocolException("'files' is not a list");
        if (fn is JsonArray arr)
        {
            foreach (var f in arr)
            {
                if (f is not JsonObject fo) throw new ProtocolException("file entry is not an object");
                if (!Json.TryInt(fo["size"], out var size) || size < 0)
                    throw new ProtocolException("file size is not a non-negative integer");
                string name = fo["name"] switch
                {
                    null => "",
                    JsonValue nv when nv.GetValueKind() == System.Text.Json.JsonValueKind.String => nv.GetValue<string>(),
                    JsonValue nv when nv.GetValueKind() == System.Text.Json.JsonValueKind.Null => "",
                    var other => other.ToJsonString(),
                };
                files.Add(new FileEntry(name, size, Json.Str(fo["mime"])));
            }
        }
        var total = ChunkMath.SumSizes(files.Select(f => f.Size))
                    ?? throw new ProtocolException("total size overflows");
        string? text = null;
        if (files.Count == 0)
        {
            var tn = o["text"];
            text = Json.Str(tn) ?? (tn is null || (tn is JsonValue tv && tv.GetValueKind() == System.Text.Json.JsonValueKind.Null)
                ? "" : tn.ToJsonString());
        }
        long? cs = Json.TryInt(o["chunkSize"], out var c) ? c : null;
        return new Offer
        {
            SenderId = Json.Str(o["senderId"]) ?? (o["senderId"]?.ToJsonString() ?? ""),
            SenderName = Json.Str(o["senderName"]) ?? "",
            Platform = Json.Str(o["platform"]) ?? "",
            Files = files,
            TotalSize = total,
            Text = text,
            Caps = Json.StringList(o["caps"]),
            TransferId = Json.Str(o["transferId"]),
            ChunkSize = cs,
        };
    }

    /// <summary>(transferId, chunkSize) if this offer may use the v1.1 flow.</summary>
    public bool TryV11(out string transferId, out long chunkSize)
    {
        transferId = TransferId ?? "";
        chunkSize = ChunkSize ?? 0;
        if (!Caps.Contains(V11.CapMultistream) || Files.Count == 0) return false;
        if (!V11.IsValidHex32(TransferId)) return false;
        if (ChunkSize is not { } cs || cs < V11.MinChunkSize || cs > V11.MaxChunkSize) return false;
        var total = ChunkMath.TotalChunks(Files.Select(f => f.Size), cs);
        if (total is null || total > V11.MaxTotalChunks) return false;
        return true;
    }
}

public static class Responses
{
    public static JsonObject Decline(string reason) =>
        new() { ["type"] = "response", ["accepted"] = false, ["reason"] = reason };

    public static JsonObject AcceptV1() => new() { ["type"] = "response", ["accepted"] = true };

    public static JsonObject AcceptV11(string session, int streams, JsonArray have)
    {
        var caps = new JsonArray();
        foreach (var c in V11.Caps) caps.Add(c);
        return new JsonObject
        {
            ["type"] = "response", ["accepted"] = true, ["caps"] = caps,
            ["session"] = session, ["streams"] = streams, ["have"] = have,
        };
    }

    public static JsonObject Done(bool ok, string? reason = null)
    {
        var o = new JsonObject { ["type"] = "done", ["ok"] = ok };
        if (!ok) o["reason"] = reason ?? "error";
        return o;
    }
}

/// <summary>Set of completed chunk numbers of one file (bitmap).</summary>
public sealed class ChunkSet
{
    readonly ulong[] _words;
    public long Count { get; }
    public long Filled { get; private set; }

    public ChunkSet(long count)
    {
        if (count < 0 || count > V11.MaxTotalChunks) throw new ArgumentOutOfRangeException(nameof(count));
        Count = count;
        _words = new ulong[(count + 63) / 64];
    }

    public bool IsComplete => Filled == Count;
    public long Missing => Count - Filled;

    public bool Contains(long i) => i >= 0 && i < Count && (_words[i >> 6] & (1UL << (int)(i & 63))) != 0;

    public bool Add(long i)
    {
        if (i < 0 || i >= Count) return false;
        ulong bit = 1UL << (int)(i & 63);
        if ((_words[i >> 6] & bit) != 0) return false;
        _words[i >> 6] |= bit;
        Filled++;
        return true;
    }

    public void Clear()
    {
        Array.Clear(_words);
        Filled = 0;
    }

    /// <summary>Completed chunks as sorted half-open [start, end) ranges.</summary>
    public List<(long Start, long End)> Ranges()
    {
        var list = new List<(long, long)>();
        long start = -1;
        for (long i = 0; i < Count; i++)
        {
            bool b = Contains(i);
            if (b && start < 0) start = i;
            else if (!b && start >= 0) { list.Add((start, i)); start = -1; }
        }
        if (start >= 0) list.Add((start, Count));
        return list;
    }

    public JsonArray RangesJson()
    {
        var a = new JsonArray();
        foreach (var (s, e) in Ranges()) a.Add(new JsonArray(s, e));
        return a;
    }

    /// <summary>Adds untrusted [[start, end), ...] ranges; malformed entries are ignored, all is clamped.</summary>
    public void AddRanges(JsonNode? ranges)
    {
        if (ranges is not JsonArray arr) return;
        foreach (var r in arr)
        {
            if (r is not JsonArray pair || pair.Count != 2) continue;
            if (!Json.TryInt(pair[0], out var s) || !Json.TryInt(pair[1], out var e)) continue;
            s = Math.Max(0, s);
            e = Math.Min(Count, e);
            for (long i = s; i < e; i++) Add(i);
        }
    }
}
