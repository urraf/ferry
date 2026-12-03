using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text.Json.Nodes;
using Ferry.Core;

namespace Ferry.Tests;

/// <summary>In-process TransferServer + Sender over 127.0.0.1.</summary>
public sealed class LoopbackTests : IDisposable
{
    readonly string _tmp = Path.Combine(Path.GetTempPath(), "ferry-loop-" + Guid.NewGuid().ToString("N"));
    readonly string _src, _dst;
    readonly Handler _h;
    readonly TransferServer _server;
    readonly int _port;

    sealed class Handler(string dir) : ITransferServerHandler
    {
        public int Asked;
        public Func<IncomingOffer, CancellationToken, Task<OfferDecision>>? Decide;
        public readonly List<string> Texts = [];
        public readonly List<(IReadOnlyList<string>? Saved, Exception? Error, TransferSession S, IncomingOffer O)> Finished = [];
        public readonly SemaphoreSlim FinishedSignal = new(0);
        public string DownloadDirectory => dir;

        public Task<OfferDecision> DecideAsync(IncomingOffer offer, CancellationToken withdrawn)
        {
            Interlocked.Increment(ref Asked);
            return Decide?.Invoke(offer, withdrawn) ?? Task.FromResult(OfferDecision.Accepted);
        }

        public void OfferWithdrawn(IncomingOffer offer, bool timedOut) { }
        public void TransferStarted(IncomingOffer offer, TransferSession session) { }
        public void TextReceived(IncomingOffer offer, string text) { lock (Texts) Texts.Add(text); }

        public void TransferFinished(IncomingOffer offer, TransferSession session, IReadOnlyList<string>? saved, Exception? error)
        {
            lock (Finished) Finished.Add((saved, error, session, offer));
            FinishedSignal.Release();
        }
    }

    public LoopbackTests()
    {
        _src = Path.Combine(_tmp, "src");
        _dst = Path.Combine(_tmp, "dst");
        Directory.CreateDirectory(Path.Combine(_src, "proj", "sub"));
        Directory.CreateDirectory(_dst);
        _h = new Handler(_dst);
        _server = new TransferServer(_h);
        _port = _server.Start(0, IPAddress.Loopback);
    }

    public void Dispose()
    {
        _server.Stop();
        try { Directory.Delete(_tmp, true); } catch { }
    }

    string Make(string rel, int size)
    {
        var p = Path.Combine(_src, rel);
        Directory.CreateDirectory(Path.GetDirectoryName(p)!);
        var data = new byte[size];
        Random.Shared.NextBytes(data);
        File.WriteAllBytes(p, data);
        return p;
    }

    static string Sha(string p) => Convert.ToHexString(SHA256.HashData(File.ReadAllBytes(p)));

    AttemptResult Send(IEnumerable<string> paths, SendOptions? opts = null, string? id = null, string? text = null)
    {
        var items = text is null ? TransferClient.Collect(paths) : [];
        var me = new LocalIdentity(id ?? Guid.NewGuid().ToString(), "test", "windows", 0);
        var s = new TransferSession(TransferDirection.Send, "127.0.0.1", items.Count, items.Sum(i => i.Size));
        return new Sender(me, items, text, () => ("127.0.0.1", _port), opts ?? new SendOptions(), s).Run();
    }

    void WaitFinished(int count)
    {
        var deadline = DateTime.UtcNow.AddSeconds(20);
        while (true)
        {
            lock (_h.Finished) if (_h.Finished.Count >= count) return;
            Assert.True(DateTime.UtcNow < deadline, "receiver never finished");
            _h.FinishedSignal.Wait(200);
        }
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void FilesAndFoldersArriveByteExact(bool v11)
    {
        var big = Make("big.bin", 9 * 1024 * 1024 + 123);
        Make("proj/a.txt", 12);
        Make("proj/sub/b.bin", 300_000);
        var empty = Make("empty.bin", 0);
        File.WriteAllText(Path.Combine(_dst, "big.bin"), "pre-existing");
        var r = Send([big, Path.Combine(_src, "proj"), empty], new SendOptions { UseV11 = v11 });
        Assert.True(r.Ok, r.Reason);
        Assert.Equal(v11 ? "multistream" : "v1", r.Mode);
        if (v11) Assert.Equal(4, r.Streams);   // 5 chunks (3 + 1 + 1): min(4, jobs)
        WaitFinished(1);
        Assert.Equal(Sha(big), Sha(Path.Combine(_dst, "big (1).bin")));
        Assert.Equal("pre-existing", File.ReadAllText(Path.Combine(_dst, "big.bin")));
        Assert.Equal(Sha(Path.Combine(_src, "proj/sub/b.bin")), Sha(Path.Combine(_dst, "proj/sub/b.bin")));
        Assert.Equal(12, new FileInfo(Path.Combine(_dst, "proj/a.txt")).Length);
        Assert.Equal(0, new FileInfo(Path.Combine(_dst, "empty.bin")).Length);
        Assert.False(Directory.Exists(Path.Combine(_dst, V11.PartialDirName)));
        Assert.Empty(Directory.EnumerateFiles(_dst, "*" + DestinationResolver.PartialSuffix, SearchOption.AllDirectories));
    }

    [Fact]
    public void TextIsDelivered()
    {
        const string msg = "héllo 👋 https://example.com/x?y=1";
        var r = Send([], text: msg);
        Assert.True(r.Ok, r.Reason);
        Assert.Equal("text", r.Mode);
        lock (_h.Texts) Assert.Equal(msg, Assert.Single(_h.Texts));
    }

    [Fact]
    public void ResumeAfterDropSendsOnlyTheRemainderAndAutoAccepts()
    {
        var big = Make("big.bin", 40 * 1024 * 1024 + 7);
        var id = Guid.NewGuid().ToString();
        var r1 = Send([big], new SendOptions { FailAfterBytes = 17 << 20, AutoReconnect = false }, id);
        Assert.False(r1.Ok);
        Assert.True(r1.Retryable);
        Assert.Contains("simulated", r1.Reason);
        WaitFinished(1);
        Assert.True(Directory.Exists(Path.Combine(_dst, V11.PartialDirName)));
        var r2 = Send([big], id: id);
        Assert.True(r2.Ok, r2.Reason);
        Assert.True(r2.Skipped >= 8 << 20, $"skipped {r2.Skipped}");
        Assert.Equal(r2.Total, r2.Skipped + r2.Sent);
        Assert.Equal(1, _h.Asked);                      // second offer auto-accepted (resume)
        WaitFinished(2);
        lock (_h.Finished) Assert.True(_h.Finished[1].O.IsResume);
        Assert.Equal(Sha(big), Sha(Path.Combine(_dst, "big.bin")));
        Assert.False(Directory.Exists(Path.Combine(_dst, V11.PartialDirName)));
    }

    [Fact]
    public void AutoReconnectResumesByItself()
    {
        var big = Make("big.bin", 20 * 1024 * 1024);
        var r = Send([big], new SendOptions { FailAfterBytes = 9 << 20, AutoReconnect = true, Streams = 1 });
        Assert.True(r.Ok, $"{r.Reason} | {r.Error}");
        Assert.True(r.Skipped > 0);
        Assert.Equal(Sha(big), Sha(Path.Combine(_dst, "big.bin")));
    }

    [Fact]
    public void DeclineAndBusy()
    {
        var f = Make("a.txt", 10);
        _h.Decide = (_, _) => Task.FromResult(OfferDecision.Declined);
        var r = Send([f]);
        Assert.False(r.Ok);
        Assert.Equal("declined", r.RejectReason);
        Assert.False(r.Retryable);

        var gate = new TaskCompletionSource<OfferDecision>();
        _h.Decide = (_, ct) => gate.Task.WaitAsync(ct);
        var first = Task.Run(() => Send([f]));
        SpinWait.SpinUntil(() => _h.Asked >= 2, 5000);
        var g = Make("b.txt", 10);
        var busy = Send([g], new SendOptions { AutoReconnect = false });
        Assert.Equal("busy", busy.RejectReason);
        gate.SetResult(OfferDecision.Accepted);
        Assert.True(first.Result.Ok, first.Result.Reason);
    }

    [Fact]
    public void StaleSessionIsReplacedBySameTransfer()
    {
        var f = Make("big.bin", 6 * 1024 * 1024);
        var me = new LocalIdentity(Guid.NewGuid().ToString(), "test", "windows", 0);
        var items = TransferClient.Collect([f]);
        var offer = TransferClient.BuildOffer(me, items, null, true);
        // A control connection that got accepted and then went silent (drop not noticed yet).
        using var stale = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
        stale.Connect(IPAddress.Loopback, _port);
        Frames.SendAll(stale, Frames.Header());
        Frames.Write(stale, offer.ToJson());
        var resp = Frames.Read(stale);
        Assert.True(Json.Truthy(resp["accepted"]));
        // Same files from the same sender again: the stale session is dropped, not "busy".
        var s = new TransferSession(TransferDirection.Send, "x", 1, f.Length);
        var r = new Sender(me, items, null, () => ("127.0.0.1", _port), new SendOptions(), s).Run();
        Assert.True(r.Ok, r.Reason);
        Assert.Equal(1, _h.Asked);    // the re-offer was a resume of an accepted transfer
        Assert.Equal(Sha(f), Sha(Path.Combine(_dst, "big.bin")));
    }

    [Fact]
    public void BadChunksCloseTheDataConnection()
    {
        var offer = new JsonObject
        {
            ["type"] = "offer", ["senderId"] = "s", ["senderName"] = "t", ["platform"] = "cli",
            ["files"] = new JsonArray(new JsonObject { ["name"] = "tiny.bin", ["size"] = 10 }), ["totalSize"] = 10,
            ["caps"] = new JsonArray("resume", "multistream"), ["transferId"] = V11.RandomToken(), ["chunkSize"] = 4 << 20,
        };
        using var c = Connect();
        Frames.Write(c, offer);
        var resp = Frames.Read(c);
        var sid = Json.Str(resp["session"])!;
        Assert.True(V11.IsValidHex32(sid));
        foreach (var (i, ch, len) in new[] { (1L, 0L, 10L), (0, 1, 10), (-1, 0, 10), (0, 0, 9) })
        {
            using var d = Connect();
            Frames.Write(d, new JsonObject { ["type"] = "join", ["session"] = sid });
            Frames.Write(d, new JsonObject { ["type"] = "chunk", ["index"] = i, ["chunk"] = ch, ["length"] = len });
            Frames.SendAll(d, new byte[len]);
            Assert.True(ClosedByPeer(d), $"chunk {i}/{ch}/{len} accepted");
        }
        using (var d = Connect())
        {
            Frames.Write(d, new JsonObject { ["type"] = "join", ["session"] = new string('0', 32) });
            Assert.True(ClosedByPeer(d));
        }
        Frames.Write(c, new JsonObject { ["type"] = "complete" });
        Assert.Equal("""{"type":"done","ok":false,"reason":"incomplete"}""", Frames.Read(c).ToJsonString());
    }

    [Fact]
    public void WrongVersionGetsVersionReason()
    {
        using var s = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
        s.Connect(IPAddress.Loopback, _port);
        Frames.SendAll(s, "FERY\x02"u8);
        var r = Frames.Read(s);
        Assert.Equal("version", Json.Str(r["reason"]));
        Assert.False(Json.Truthy(r["accepted"]));
    }

    Socket Connect()
    {
        var s = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
        s.Connect(IPAddress.Loopback, _port);
        s.ReceiveTimeout = 5000;
        Frames.SendAll(s, Frames.Header());
        return s;
    }

    static bool ClosedByPeer(Socket s)
    {
        try { return s.Receive(new byte[1]) == 0; }
        catch (SocketException e) { return e.SocketErrorCode != SocketError.TimedOut; }
    }
}
