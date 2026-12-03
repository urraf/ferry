using System.Buffers.Binary;
using System.Net;
using System.Text;
using System.Text.Json.Nodes;
using Ferry.Core;

namespace Ferry.Tests;

public class ChunkMathTests
{
    const long Cs = 4 << 20;

    [Theory]
    [InlineData(0L, 0L)]
    [InlineData(1L, 1L)]
    [InlineData(Cs - 1, 1L)]
    [InlineData(Cs, 1L)]
    [InlineData(Cs + 1, 2L)]
    [InlineData(3 * Cs, 3L)]
    [InlineData(long.MaxValue, long.MaxValue / Cs + 1)]
    public void ChunkCount(long size, long expected) => Assert.Equal(expected, ChunkMath.ChunkCount(size, Cs));

    [Fact]
    public void ChunkLengths()
    {
        Assert.Equal(-1, ChunkMath.ChunkLength(0, Cs, 0));          // 0-byte file has no chunks
        Assert.Equal(10, ChunkMath.ChunkLength(10, Cs, 0));
        Assert.Equal(-1, ChunkMath.ChunkLength(10, Cs, 1));
        Assert.Equal(Cs, ChunkMath.ChunkLength(2 * Cs, Cs, 1));
        Assert.Equal(1, ChunkMath.ChunkLength(2 * Cs + 1, Cs, 2));
        Assert.Equal(-1, ChunkMath.ChunkLength(2 * Cs, Cs, 2));
        Assert.Equal(-1, ChunkMath.ChunkLength(100, Cs, -1));
        Assert.Equal(-1, ChunkMath.ChunkLength(-5, Cs, 0));
        Assert.Equal(-1, ChunkMath.ChunkLength(100, 0, 0));
        // Huge sizes: no overflow, last chunk is the remainder.
        long last = long.MaxValue / Cs;
        Assert.Equal(long.MaxValue - last * Cs, ChunkMath.ChunkLength(long.MaxValue, Cs, last));
        Assert.Equal(-1, ChunkMath.ChunkLength(long.MaxValue, Cs, last + 1));
        Assert.Equal(-1, ChunkMath.ChunkLength(long.MaxValue, Cs, long.MaxValue));
        Assert.Equal(1, ChunkMath.ChunkLength(long.MaxValue, long.MaxValue - 1, 1));
    }

    [Fact]
    public void OffsetsAndTotals()
    {
        Assert.Equal(3 * Cs, ChunkMath.ChunkOffset(3, Cs));
        Assert.Throws<OverflowException>(() => ChunkMath.ChunkOffset(long.MaxValue, Cs));
        Assert.Equal(4, ChunkMath.TotalChunks([0, 1, Cs, Cs + 1], Cs));
        Assert.Null(ChunkMath.TotalChunks([long.MaxValue, long.MaxValue, long.MaxValue], 1));
        Assert.Null(ChunkMath.TotalChunks([-1], Cs));
        Assert.Equal(6, ChunkMath.SumSizes([1, 2, 3]));
        Assert.Null(ChunkMath.SumSizes([long.MaxValue, 1]));
        Assert.Null(ChunkMath.SumSizes([5, -1]));
        Assert.Equal(long.MaxValue, ChunkMath.SumSizes([long.MaxValue - 1, 1]));
        Assert.Throws<ArgumentOutOfRangeException>(() => ChunkMath.ChunkCount(-1, Cs));
        Assert.Throws<ArgumentOutOfRangeException>(() => ChunkMath.ChunkCount(1, 0));
    }

    [Fact]
    public void ChunkSetRangesRoundTrip()
    {
        var s = new ChunkSet(20);
        foreach (var i in new long[] { 0, 1, 2, 5, 6, 19 }) s.Add(i);
        Assert.False(s.Add(5));
        Assert.Equal(6, s.Filled);
        Assert.Equal([(0L, 3L), (5L, 7L), (19L, 20L)], s.Ranges());
        Assert.Equal("[[0,3],[5,7],[19,20]]", s.RangesJson().ToJsonString());
        var t = new ChunkSet(20);
        t.AddRanges(JsonNode.Parse(s.RangesJson().ToJsonString()));
        Assert.Equal(s.Ranges(), t.Ranges());
        var big = new ChunkSet(200);
        for (long i = 0; i < 200; i++) big.Add(i);
        Assert.True(big.IsComplete);
        Assert.Equal([(0L, 200L)], big.Ranges());
        Assert.Empty(new ChunkSet(0).Ranges());
        Assert.True(new ChunkSet(0).IsComplete);
    }

    [Fact]
    public void ChunkSetIgnoresHostileRanges()
    {
        var s = new ChunkSet(10);
        s.AddRanges(JsonNode.Parse("""
            [[-5, 2], [7, 3], [1.5, 4], [true, 4], ["3", 4], [4], [4, 5, 6], null, "x", {"a": 1},
             [8, 9223372036854775807], [99999999999999999999, 100]]
            """));
        Assert.Equal([(0L, 2L), (8L, 10L)], s.Ranges());
        s.AddRanges(JsonNode.Parse("{\"not\": \"a list\"}"));
        s.AddRanges(null);
        Assert.Equal(4, s.Filled);
        Assert.False(s.Add(-1));
        Assert.False(s.Add(10));
        Assert.Throws<ArgumentOutOfRangeException>(() => new ChunkSet(-1));
        Assert.Throws<ArgumentOutOfRangeException>(() => new ChunkSet(V11.MaxTotalChunks + 1));
    }
}

public class TransferIdTests
{
    // Expected values were produced once with the reference implementation:
    //   python3 -I -c "import importlib.util,sys; spec=importlib.util.spec_from_file_location('f', 'tools/ferry.py');
    //                  f=importlib.util.module_from_spec(spec); spec.loader.exec_module(f); print(f.transfer_id(SID, FILES))"
    [Fact]
    public void MatchesFerryPy()
    {
        Assert.Equal("f433ff33249fb415233d2bf4ba25d97c",
            TransferIdentity.Compute("3f2504e0-4f89-11d3-9a0c-0305e82c3301", [("a.txt", 12, 1700000000123)]));
        Assert.Equal("177a620502a1403cce02738073b53dec",
            TransferIdentity.Compute("3f2504e0-4f89-11d3-9a0c-0305e82c3301",
                [("Photos/IMG_001.jpg", 3145728, 1712345678901), ("notes.pdf", 52011, 0), ("empty.bin", 0, 1)]));
        Assert.Equal("ef0e5d43f601253bdc568593e51acd76",
            TransferIdentity.Compute("e1e64576-e313-49cc-bf28-4897a735760a",
                [("naïve café ✓.txt", 5, 1600000000000), ("📷/日本語.bin", long.MaxValue, -5)]));
        Assert.Equal("73cb3858a687a8494ca3323053016282", TransferIdentity.Compute("x", []));
    }

    [Fact]
    public void IsLowercaseHex32AndOrderSensitive()
    {
        var a = TransferIdentity.Compute("s", [("a", 1, 1), ("b", 2, 2)]);
        var b = TransferIdentity.Compute("s", [("b", 2, 2), ("a", 1, 1)]);
        Assert.True(V11.IsValidHex32(a));
        Assert.NotEqual(a, b);
        Assert.NotEqual(a, TransferIdentity.Compute("t", [("a", 1, 1), ("b", 2, 2)]));
    }

    [Fact]
    public void MtimeMillisFloors()
    {
        var epoch = DateTime.UnixEpoch;
        Assert.Equal(0, TransferIdentity.MtimeMillis(epoch));
        Assert.Equal(123, TransferIdentity.MtimeMillis(epoch.AddTicks(1_234_567)));     // 123.4567 ms
        Assert.Equal(-1, TransferIdentity.MtimeMillis(epoch.AddTicks(-1)));            // floor, like Python //
        Assert.Equal(-2, TransferIdentity.MtimeMillis(epoch.AddTicks(-10_001)));
        Assert.Equal(1700000000123, TransferIdentity.MtimeMillis(DateTimeOffset.FromUnixTimeMilliseconds(1700000000123).UtcDateTime.AddTicks(9999)));
    }
}

public class NetInfoTests
{
    static IPAddress A(string s) => IPAddress.Parse(s);

    [Theory]
    [InlineData("192.168.1.23", "255.255.255.0", "192.168.1.255")]
    [InlineData("10.20.30.40", "255.255.0.0", "10.20.255.255")]
    [InlineData("10.0.0.5", "255.255.255.252", "10.0.0.7")]
    [InlineData("10.0.0.5", "255.255.255.255", "10.0.0.5")]
    [InlineData("192.168.137.1", "255.255.255.0", "192.168.137.255")]
    [InlineData("172.20.10.2", "255.255.255.240", "172.20.10.15")]
    public void BroadcastAddress(string ip, string mask, string expected) =>
        Assert.Equal(A(expected), NetInfo.BroadcastAddress(A(ip), A(mask)));

    [Fact]
    public void PrefixToMask()
    {
        Assert.Equal(A("255.255.255.0"), NetInfo.PrefixToMask(24));
        Assert.Equal(A("255.255.0.0"), NetInfo.PrefixToMask(16));
        Assert.Equal(A("255.255.255.252"), NetInfo.PrefixToMask(30));
        Assert.Equal(A("255.255.255.255"), NetInfo.PrefixToMask(32));
        Assert.Equal(A("0.0.0.0"), NetInfo.PrefixToMask(0));
        Assert.Equal(A("255.255.240.0"), NetInfo.PrefixToMask(20));
        Assert.Throws<ArgumentOutOfRangeException>(() => NetInfo.PrefixToMask(33));
    }

    static LocalInterface If(string ip, int prefix, InterfaceKind k = InterfaceKind.WiFi)
    {
        var m = NetInfo.PrefixToMask(prefix);
        return new LocalInterface("if", "", A(ip), m, NetInfo.BroadcastAddress(A(ip), m), k);
    }

    [Fact]
    public void BroadcastTargets()
    {
        var t = NetInfo.BroadcastTargets([If("192.168.1.5", 24), If("192.168.137.1", 24, InterfaceKind.Hotspot),
            If("10.0.0.1", 31), If("10.9.9.9", 32), If("192.168.1.6", 24)]);
        Assert.Equal([A("255.255.255.255"), A("192.168.1.255"), A("192.168.137.255")], t);
        Assert.Equal([A("255.255.255.255")], NetInfo.BroadcastTargets([]));
    }

    [Fact]
    public void Usability()
    {
        Assert.True(If("192.168.1.5", 24).IsUsable);
        Assert.True(If("192.168.137.1", 24, InterfaceKind.Hotspot).IsUsable);
        Assert.False(If("169.254.3.4", 16, InterfaceKind.Ethernet).IsUsable);
        Assert.False(If("10.8.0.2", 24, InterfaceKind.Vpn).IsUsable);
        Assert.False(If("100.64.1.1", 24, InterfaceKind.Cellular).IsUsable);
        Assert.False(NetInfo.HasUsableNetwork([If("10.8.0.2", 24, InterfaceKind.Vpn)]));
        Assert.True(NetInfo.HasUsableNetwork([If("10.8.0.2", 24, InterfaceKind.Vpn), If("192.168.1.5", 24)]));
    }

    [Theory]
    [InlineData("192.168.1.5", true, "192.168.1.5", 47000)]
    [InlineData(" 192.168.1.5:47010 ", true, "192.168.1.5", 47010)]
    [InlineData("[fe80::1]:5000", true, "fe80::1", 5000)]
    [InlineData("fe80::1", true, "fe80::1", 47000)]
    [InlineData("my-pc.local", true, "my-pc.local", 47000)]
    [InlineData("192.168.1.5:0", false, "", 0)]
    [InlineData("192.168.1.5:70000", false, "", 0)]
    [InlineData("192.168.1.5:abc", false, "", 0)]
    [InlineData("", false, "", 0)]
    [InlineData("hello world", false, "", 0)]
    [InlineData("1234", false, "", 0)]
    [InlineData("10.1", false, "", 0)]
    [InlineData("192.168.1.300", false, "", 0)]
    public void ParseHostPort(string s, bool ok, string host, int port)
    {
        Assert.Equal(ok, NetInfo.TryParseHostPort(s, 47000, out var h, out var p));
        if (ok) { Assert.Equal(host, h); Assert.Equal(port, p); }
    }
}

public class FrameTests
{
    static MemoryStream Framed(byte[] body, uint? len = null)
    {
        var ms = new MemoryStream();
        var l = new byte[4];
        BinaryPrimitives.WriteUInt32BigEndian(l, len ?? (uint)body.Length);
        ms.Write(l);
        ms.Write(body);
        ms.Position = 0;
        return ms;
    }

    static MemoryStream Framed(string json) => Framed(Encoding.UTF8.GetBytes(json));

    [Fact]
    public void RoundTrip()
    {
        var o = new JsonObject { ["type"] = "response", ["accepted"] = true, ["text"] = "héllo 👋" };
        var ms = new MemoryStream(Frames.Encode(o));
        var back = Frames.Read(ms);
        Assert.Equal(o.ToJsonString(), back.ToJsonString());
        Assert.Equal((uint)(ms.Length - 4), BinaryPrimitives.ReadUInt32BigEndian(ms.ToArray()));
    }

    [Fact]
    public void RejectsOversizedLengthWithoutReadingBody()
    {
        var e = Assert.Throws<ProtocolException>(() => Frames.Read(Framed([], (uint)FerryProtocol.MaxFrame + 1)));
        Assert.Contains("too large", e.Message);
        Assert.Throws<ProtocolException>(() => Frames.Read(Framed([], uint.MaxValue)));
        // exactly 1 MiB is allowed (if it is valid JSON)
        var body = Encoding.UTF8.GetBytes("{\"p\":\"" + new string('x', FerryProtocol.MaxFrame - 8) + "\"}");
        Assert.Equal(FerryProtocol.MaxFrame, body.Length);
        Assert.NotNull(Frames.Read(Framed(body)));
    }

    [Fact]
    public void TruncatedInputIsPeerClosed()
    {
        Assert.Throws<PeerClosedException>(() => Frames.Read(new MemoryStream([0, 0])));
        Assert.Throws<PeerClosedException>(() => Frames.Read(new MemoryStream()));
        Assert.Throws<PeerClosedException>(() => Frames.Read(Framed(Encoding.UTF8.GetBytes("{\"a\":1}"), 50)));
    }

    [Theory]
    [InlineData("not json")]
    [InlineData("[1,2,3]")]
    [InlineData("42")]
    [InlineData("\"string\"")]
    [InlineData("null")]
    [InlineData("")]
    [InlineData("{\"a\":1} trailing")]
    [InlineData("{\"a\":")]
    public void NonObjectsAreProtocolErrors(string body) => Assert.Throws<ProtocolException>(() => Frames.Read(Framed(body)));

    [Fact]
    public void InvalidUtf8AndDeepNesting()
    {
        Assert.Throws<ProtocolException>(() => Frames.Read(Framed([(byte)'{', (byte)'"', (byte)'k', (byte)'"', (byte)':', (byte)'"', 0xc3, (byte)'"', (byte)'}'])));
        Assert.Throws<ProtocolException>(() => Frames.Read(Framed([(byte)'{', (byte)'"', 0xff, 0xfe, (byte)'"', (byte)':', (byte)'1', (byte)'}'])));
        var deep = new string('[', 200) + new string(']', 200);
        Assert.Throws<ProtocolException>(() => Frames.Read(Framed("{\"a\":" + deep + "}")));
    }

    [Fact]
    public void Header()
    {
        Assert.True(Frames.IsValidHeader(Frames.Header()));
        Assert.True(Frames.IsValidHeader("FERY\x01"u8));
        Assert.False(Frames.IsValidHeader("FERY\x02"u8));
        Assert.False(Frames.IsValidHeader("FERX\x01"u8));
        Assert.False(Frames.IsValidHeader("GET /"u8));
        Assert.False(Frames.IsValidHeader("FERY"u8));
    }
}

public class OfferTests
{
    static Offer P(string json) => Offer.Parse((JsonObject)JsonNode.Parse(json)!);

    [Fact]
    public void ParsesSpecExample()
    {
        var o = P("""
            {"type":"offer","senderId":"u","senderName":"Pixel 9","platform":"android",
             "files":[{"name":"Photos/IMG_001.jpg","size":3145728,"mime":"image/jpeg"},{"name":"notes.pdf","size":52011,"mime":null},
                      {"name":"zero","size":0}],
             "totalSize":3197739,"text":null}
            """);
        Assert.Equal(3, o.Files.Count);
        Assert.Equal(3197739, o.TotalSize);
        Assert.Equal("image/jpeg", o.Files[0].Mime);
        Assert.Null(o.Files[1].Mime);
        Assert.False(o.IsText);
        Assert.Null(o.Text);
        Assert.False(o.TryV11(out _, out _));
    }

    [Fact]
    public void TextOffer()
    {
        var o = P("""{"type":"offer","senderId":"u","senderName":"n","platform":"mac","files":[],"totalSize":0,"text":"héllo 👋 https://example.com"}""");
        Assert.True(o.IsText);
        Assert.Equal("héllo 👋 https://example.com", o.Text);
        var o2 = P("""{"type":"offer","files":null,"text":"x"}""");
        Assert.True(o2.IsText);
    }

    [Theory]
    [InlineData("""{"type":"offer","files":[{"name":"a","size":-1}]}""")]
    [InlineData("""{"type":"offer","files":[{"name":"a","size":1.5}]}""")]
    [InlineData("""{"type":"offer","files":[{"name":"a","size":1.0}]}""")]
    [InlineData("""{"type":"offer","files":[{"name":"a","size":1e3}]}""")]
    [InlineData("""{"type":"offer","files":[{"name":"a","size":true}]}""")]
    [InlineData("""{"type":"offer","files":[{"name":"a","size":"5"}]}""")]
    [InlineData("""{"type":"offer","files":[{"name":"a","size":null}]}""")]
    [InlineData("""{"type":"offer","files":[{"name":"a"}]}""")]
    [InlineData("""{"type":"offer","files":[{"name":"a","size":99999999999999999999}]}""")]
    [InlineData("""{"type":"offer","files":[{"name":"a","size":9223372036854775807},{"name":"b","size":1}]}""")]
    [InlineData("""{"type":"offer","files":{"name":"a","size":1}}""")]
    [InlineData("""{"type":"offer","files":"a"}""")]
    [InlineData("""{"type":"offer","files":[5]}""")]
    [InlineData("""{"type":"offer","files":[null]}""")]
    [InlineData("""{"type":"join","files":[]}""")]
    [InlineData("""{"files":[]}""")]
    public void RejectsHostileOffers(string json) => Assert.Throws<ProtocolException>(() => P(json));

    [Fact]
    public void NonStringNamesAreStringified()
    {
        var o = P("""{"type":"offer","files":[{"name":5,"size":1},{"size":2},{"name":null,"size":3}]}""");
        Assert.Equal(["5", "", ""], o.Files.Select(f => f.Name));
        Assert.Equal(6, o.TotalSize);
    }

    static string V11Offer(string tid, long cs, long size, string caps = "[\"resume\",\"multistream\"]") =>
        $"{{\"type\":\"offer\",\"senderId\":\"s\",\"files\":[{{\"name\":\"a\",\"size\":{size}}}],\"caps\":{caps},\"transferId\":\"{tid}\",\"chunkSize\":{cs}}}";

    [Fact]
    public void TryV11Validation()
    {
        const string tid = "0123456789abcdef0123456789abcdef";
        Assert.True(P(V11Offer(tid, 4 << 20, 100)).TryV11(out var t, out var c));
        Assert.Equal(tid, t);
        Assert.Equal(4 << 20, c);
        Assert.False(P(V11Offer(tid.ToUpperInvariant(), 4 << 20, 100)).TryV11(out _, out _));
        Assert.False(P(V11Offer(tid[..31], 4 << 20, 100)).TryV11(out _, out _));
        Assert.False(P(V11Offer("../../../../etc/passwd/xxxxxxxxxx", 4 << 20, 100)).TryV11(out _, out _));
        Assert.False(P(V11Offer(tid, (64 << 10) - 1, 100)).TryV11(out _, out _));
        Assert.False(P(V11Offer(tid, (64L << 20) + 1, 100)).TryV11(out _, out _));
        Assert.True(P(V11Offer(tid, 64 << 10, 100)).TryV11(out _, out _));
        Assert.False(P(V11Offer(tid, 4 << 20, 100, "[\"resume\"]")).TryV11(out _, out _));
        Assert.False(P(V11Offer(tid, 4 << 20, 100, "\"multistream\"")).TryV11(out _, out _));
        // Too many chunks → sequential v1 instead of an enormous bitmap.
        Assert.False(P(V11Offer(tid, 64 << 10, (64L << 10) * V11.MaxTotalChunks + 1)).TryV11(out _, out _));
        Assert.False(P(V11Offer(tid, 64 << 10, long.MaxValue)).TryV11(out _, out _));
        var text = P($"{{\"type\":\"offer\",\"files\":[],\"text\":\"x\",\"caps\":[\"multistream\"],\"transferId\":\"{tid}\",\"chunkSize\":4194304}}");
        Assert.False(text.TryV11(out _, out _));
    }

    [Fact]
    public void BuildOfferRoundTrips()
    {
        var me = new LocalIdentity("3f2504e0-4f89-11d3-9a0c-0305e82c3301", "PC", "windows", 0);
        var items = new List<SendItem> { new("a.txt", "/x/a.txt", 12, 1700000000123) };
        var o = TransferClient.BuildOffer(me, items, null, true);
        Assert.Equal("f433ff33249fb415233d2bf4ba25d97c", o.TransferId);
        var back = Offer.Parse(o.ToJson());
        Assert.True(back.TryV11(out var tid, out var cs));
        Assert.Equal(o.TransferId, tid);
        Assert.Equal(V11.DefaultChunkSize, cs);
        Assert.Equal("windows", back.Platform);
        Assert.Equal("text/plain", back.Files[0].Mime);
        var v1 = TransferClient.BuildOffer(me, items, null, false);
        Assert.Null(v1.ToJson()["caps"]);
        Assert.Null(v1.ToJson()["transferId"]);
        var text = TransferClient.BuildOffer(me, [], "hi", true);
        Assert.Equal("hi", text.ToJson()["text"]!.GetValue<string>());
        Assert.Null(text.TransferId);
    }

    [Fact]
    public void ResponsesShape()
    {
        Assert.Equal("""{"type":"response","accepted":false,"reason":"busy"}""", Responses.Decline("busy").ToJsonString());
        Assert.Equal("""{"type":"done","ok":true}""", Responses.Done(true).ToJsonString());
        Assert.Equal("""{"type":"done","ok":false,"reason":"incomplete"}""", Responses.Done(false, "incomplete").ToJsonString());
        var a = Responses.AcceptV11("abc", 4, new JsonArray());
        Assert.Equal("""{"type":"response","accepted":true,"caps":["resume","multistream"],"session":"abc","streams":4,"have":[]}""", a.ToJsonString());
    }

    [Fact]
    public void HeadlessParseBytes()
    {
        Assert.Equal(120L << 20, Headless.ParseBytes("120M"));
        Assert.Equal(125829120, Headless.ParseBytes("125829120"));
        Assert.Equal((long)(1.5 * (1 << 30)), Headless.ParseBytes("1.5G"));
        Assert.Equal(64 << 10, Headless.ParseBytes("64k"));
        Assert.Equal(16L << 20, Headless.ParseBytes("16MiB"));
        Assert.Null(Headless.ParseBytes("abc"));
        Assert.Null(Headless.ParseBytes("-5"));
    }
}
