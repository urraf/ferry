using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.Win32.SafeHandles;

namespace Ferry.Core;

/// <summary>
/// Resume state of one v1.1 transfer, keyed by (senderId, transferId), kept for 7 days in
/// &lt;download dir&gt;/.ferry-partial/&lt;transferId&gt;/ as state.json + one "&lt;i&gt;.part" file per offered file.
/// A chunk is marked complete only after its bytes were written; Checkpoint() flushes the data to disk
/// before it persists the chunk map, so state.json never claims bytes that are not on disk.
/// </summary>
public sealed class PartialTransfer : IDisposable
{
    public const string StateFile = "state.json";
    const long MaxStateBytes = 64 << 20;

    public string Dir { get; }
    public string SenderId { get; }
    public string SenderName { get; }
    public string TransferId { get; }
    public long ChunkSize { get; }
    public IReadOnlyList<(string Name, long Size)> Files { get; }
    public bool Accepted { get; set; }
    public Dictionary<string, string> TopFolders { get; set; } = new();
    readonly double _created;

    readonly ChunkSet[] _bits;
    readonly object _lock = new();
    readonly HashSet<int> _dirty = [];
    FileStream?[] _streams = [];

    PartialTransfer(string dir, string senderId, string senderName, string tid, long cs,
        List<(string, long)> files, bool accepted, double created)
    {
        Dir = dir;
        SenderId = senderId;
        SenderName = senderName;
        TransferId = tid;
        ChunkSize = cs;
        Files = files;
        Accepted = accepted;
        _created = created;
        _bits = files.Select(f => new ChunkSet(ChunkMath.ChunkCount(f.Item2, cs))).ToArray();
    }

    public static string RootDir(string downloadRoot) => Path.Combine(downloadRoot, V11.PartialDirName);

    static string TransferDir(string downloadRoot, string tid) => Path.Combine(RootDir(downloadRoot), tid);

    public long Total => Files.Sum(f => f.Size);

    public long HaveBytes()
    {
        lock (_lock)
        {
            long total = 0;
            for (int i = 0; i < _bits.Length; i++)
                for (long c = 0; c < _bits[i].Count; c++)
                    if (_bits[i].Contains(c)) total += ChunkMath.ChunkLength(Files[i].Size, ChunkSize, c);
            return total;
        }
    }

    public long MissingChunks()
    {
        lock (_lock) return _bits.Sum(b => b.Missing);
    }

    /// <summary>RESPONSE "have": [{"index": i, "ranges": [[s, e], ...]}, ...] (files with nothing are omitted).</summary>
    public JsonArray HaveJson()
    {
        lock (_lock)
        {
            var a = new JsonArray();
            for (int i = 0; i < _bits.Length; i++)
            {
                if (_bits[i].Filled == 0) continue;
                a.Add(new JsonObject { ["index"] = i, ["ranges"] = _bits[i].RangesJson() });
            }
            return a;
        }
    }

    /// <summary>Exact length of chunk c of file i, or -1 if (i, c) is out of range.</summary>
    public long ExpectedLength(long i, long c)
    {
        if (i < 0 || i >= Files.Count) return -1;
        return ChunkMath.ChunkLength(Files[(int)i].Size, ChunkSize, c);
    }

    static List<(string, long)> Summary(Offer offer) => offer.Files.Select(f => (f.Name, f.Size)).ToList();

    /// <summary>The saved partial for this exact offer, or null (a stale or mismatching one is deleted).</summary>
    public static PartialTransfer? Find(string downloadRoot, Offer offer, string tid, long cs)
    {
        if (!V11.IsValidHex32(tid)) return null;
        var dir = TransferDir(downloadRoot, tid);
        try
        {
            var st = Load(dir);
            if (st is not null)
            {
                var files = st["files"] as JsonArray;
                var have = st["have"] as JsonArray;
                var summary = Summary(offer);
                bool filesMatch = files is not null && files.Count == summary.Count &&
                    files.Select((f, k) => Json.Str(f?["name"]) == summary[k].Item1
                        && Json.TryInt(f?["size"], out var sz) && sz == summary[k].Item2).All(x => x);
                Json.TryInt(st["chunkSize"], out var stCs);
                double updated = st["updated"]?.GetValue<double>() ?? 0;
                if (Json.Str(st["senderId"]) == offer.SenderId && stCs == cs && filesMatch && have is not null
                    && have.Count == summary.Count && Age(updated) < V11.PartialTtl)
                {
                    var p = new PartialTransfer(dir, offer.SenderId, offer.SenderName, tid, cs, summary,
                        Json.Bool(st["accepted"]) == true, st["created"]?.GetValue<double>() ?? updated);
                    for (int i = 0; i < summary.Count; i++) p._bits[i].AddRanges(have[i]);
                    if (st["topFolders"] is JsonObject tf)
                        p.TopFolders = tf.Where(kv => Json.Str(kv.Value) is not null)
                            .ToDictionary(kv => kv.Key, kv => Json.Str(kv.Value)!);
                    return p;
                }
            }
        }
        catch (Exception) { }
        DeleteDir(dir);
        return null;
    }

    public static PartialTransfer Create(string downloadRoot, Offer offer, string tid, long cs)
    {
        var now = Now();
        return new PartialTransfer(TransferDir(downloadRoot, tid), offer.SenderId, offer.SenderName, tid, cs,
            Summary(offer), false, now);
    }

    static double Now() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0;
    static TimeSpan Age(double unixSeconds) => TimeSpan.FromSeconds(Math.Max(0, Now() - unixSeconds));

    static JsonObject? Load(string dir)
    {
        var path = Path.Combine(dir, StateFile);
        if (!Directory.Exists(dir) || IsLink(dir)) return null;
        var fi = new FileInfo(path);
        if (!fi.Exists || fi.Length == 0 || fi.Length > MaxStateBytes || fi.LinkTarget is not null) return null;
        return JsonNode.Parse(File.ReadAllBytes(path)) as JsonObject;
    }

    static bool IsLink(string path)
    {
        try { return (File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0; } catch { return false; }
    }

    /// <summary>Opens (creates) the part files for writing.</summary>
    public void Start()
    {
        var root = Path.GetDirectoryName(Dir)!;
        Directory.CreateDirectory(root);
        if (OperatingSystem.IsWindows())
        {
            try { File.SetAttributes(root, File.GetAttributes(root) | FileAttributes.Hidden); } catch { }
        }
        if (IsLink(root)) throw new LocalFileException($"{root} is a link");
        Directory.CreateDirectory(Dir);
        if (IsLink(Dir)) throw new LocalFileException($"{Dir} is a link");
        _streams = new FileStream?[Files.Count];
        for (int i = 0; i < Files.Count; i++)
        {
            var fs = new FileStream(PartPath(i), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.Read, 0,
                FileOptions.None);
            if (fs.Length != Files[i].Size)
            {
                lock (_lock) _bits[i].Clear();         // data missing or foreign: receive it again
                fs.SetLength(Files[i].Size);
            }
            _streams[i] = fs;
        }
    }

    public void Write(int i, long offset, ReadOnlySpan<byte> data)
    {
        var fs = _streams[i] ?? throw new ObjectDisposedException("part file");
        RandomAccess.Write(fs.SafeFileHandle, data, offset);
    }

    public void Mark(int i, long c)
    {
        lock (_lock)
        {
            _bits[i].Add(c);
            _dirty.Add(i);
        }
    }

    /// <summary>Flush written data to disk, then atomically persist state.json.</summary>
    public void Checkpoint()
    {
        int[] dirty;
        JsonArray have;
        lock (_lock)
        {
            have = new JsonArray(_bits.Select(b => (JsonNode)b.RangesJson()).ToArray());
            dirty = _dirty.ToArray();
            _dirty.Clear();
        }
        foreach (var i in dirty)
        {
            try { _streams.ElementAtOrDefault(i)?.Flush(flushToDisk: true); } catch (ObjectDisposedException) { }
        }
        var files = new JsonArray(Files.Select(f => (JsonNode)new JsonObject { ["name"] = f.Name, ["size"] = f.Size }).ToArray());
        var tops = new JsonObject();
        foreach (var (k, v) in TopFolders) tops[k] = v;
        var state = new JsonObject
        {
            ["version"] = 1,
            ["senderId"] = SenderId,
            ["senderName"] = SenderName,
            ["transferId"] = TransferId,
            ["chunkSize"] = ChunkSize,
            ["files"] = files,
            ["have"] = have,
            ["accepted"] = Accepted,
            ["created"] = _created,
            ["updated"] = Now(),
            ["topFolders"] = tops,
        };
        Directory.CreateDirectory(Dir);
        var tmp = Path.Combine(Dir, StateFile + ".tmp");
        using (var f = new FileStream(tmp, FileMode.Create, FileAccess.Write, FileShare.None))
        {
            f.Write(Json.Serialize(state));
            f.Flush(flushToDisk: true);
        }
        File.Move(tmp, Path.Combine(Dir, StateFile), overwrite: true);
    }

    /// <summary>Every chunk is here: move each part file into place and drop the partial dir.</summary>
    public List<string> Finalize(DestinationResolver resolver)
    {
        foreach (var fs in _streams) fs?.Flush(flushToDisk: true);
        CloseFiles();
        resolver.TopFolders = TopFolders;
        var saved = new List<string>();
        for (int i = 0; i < Files.Count; i++)
        {
            var target = resolver.Destination(Files[i].Name);
            TopFolders = resolver.TopFolders;
            saved.Add(resolver.Commit(PartPath(i), target));
        }
        DeleteDir(Dir);
        try
        {
            var root = Path.GetDirectoryName(Dir)!;
            if (!Directory.EnumerateFileSystemEntries(root).Any()) Directory.Delete(root);
        }
        catch { }
        return saved;
    }

    public void CloseFiles()
    {
        foreach (var fs in _streams)
        {
            try { fs?.Dispose(); } catch { }
        }
        _streams = [];
    }

    public void Discard()
    {
        CloseFiles();
        DeleteDir(Dir);
    }

    public void Dispose() => CloseFiles();

    string PartPath(int i) => Path.Combine(Dir, $"{i}.part");

    static void DeleteDir(string dir)
    {
        try
        {
            if (Directory.Exists(dir) && !IsLink(dir)) Directory.Delete(dir, recursive: true);
        }
        catch { }
    }

    /// <summary>Deletes resume state older than 7 days. Returns the removed transferIds.</summary>
    public static List<string> PurgeExpired(string downloadRoot, TimeSpan? ttl = null)
    {
        var gone = new List<string>();
        var root = RootDir(downloadRoot);
        if (!Directory.Exists(root) || IsLink(root)) return gone;
        foreach (var d in Directory.EnumerateDirectories(root))
        {
            double updated;
            try
            {
                var st = Load(d);
                updated = st?["updated"]?.GetValue<double>() ?? throw new InvalidDataException();
            }
            catch
            {
                try { updated = new DateTimeOffset(Directory.GetLastWriteTimeUtc(d)).ToUnixTimeMilliseconds() / 1000.0; }
                catch { continue; }
            }
            if (Age(updated) > (ttl ?? V11.PartialTtl))
            {
                DeleteDir(d);
                gone.Add(Path.GetFileName(d));
            }
        }
        return gone;
    }

    /// <summary>Delete one transfer's partial state (user declined/cancelled on this side).</summary>
    public static void DiscardById(string downloadRoot, string tid)
    {
        if (V11.IsValidHex32(tid)) DeleteDir(TransferDir(downloadRoot, tid));
    }
}
