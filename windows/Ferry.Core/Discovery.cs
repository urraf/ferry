using System.Diagnostics;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;
using System.Text.Json.Nodes;
using Makaretu.Dns;

namespace Ferry.Core;

public sealed class Peer
{
    public required string Id { get; init; }
    public string Name { get; set; } = "";
    public string Platform { get; set; } = "";
    public string Host { get; set; } = "";
    public int Port { get; set; }
    public bool ViaBeacon { get; set; }
    public bool ViaMdns { get; set; }
    public override string ToString() => $"{Name} ({Platform}) {Host}:{Port}";
}

/// <summary>
/// Both discovery mechanisms of PROTOCOL.md, deduped by id:
/// A) mDNS/DNS-SD "_ferry._tcp" (Makaretu.Dns.Multicast) — advertise + browse;
/// B) UDP beacon on 47001 — announce every 2 s to 255.255.255.255 and every interface's directed
///    broadcast, reply unicast to announces, beacon-only peers expire after 8 s.
/// </summary>
public sealed class Discovery : IDisposable
{
    sealed class Entry
    {
        public required string Id;
        public string Name = "", Platform = "";
        public string? BeaconHost, MdnsHost;
        public int BeaconPort, MdnsPort;
        public double BeaconSeen = double.NegativeInfinity, MdnsSeen = double.NegativeInfinity;
        public string? MdnsInstance;
    }

    static readonly TimeSpan MdnsRequery = TimeSpan.FromSeconds(30);
    /// <summary>Safety net for responders that vanish without a goodbye packet.</summary>
    static readonly TimeSpan MdnsTtl = TimeSpan.FromSeconds(150);

    readonly object _lock = new();
    readonly Dictionary<string, Entry> _peers = new();
    readonly Stopwatch _clock = Stopwatch.StartNew();
    readonly AutoResetEvent _wake = new(false);
    readonly bool _enableMdns;
    LocalIdentity _me;
    bool _advertising = true;
    volatile bool _stopped = true;
    Socket? _udp;
    List<LocalInterface> _ifs = [];
    int _burst;
    string _lastSignature = "";

    MulticastService? _mdns;
    ServiceDiscovery? _sd;
    ServiceProfile? _profile;
    readonly Dictionary<string, (string Target, int Port, double Seen)> _srv = new(StringComparer.OrdinalIgnoreCase);
    readonly Dictionary<string, Dictionary<string, string>> _txt = new(StringComparer.OrdinalIgnoreCase);
    readonly Dictionary<string, List<IPAddress>> _addrs = new(StringComparer.OrdinalIgnoreCase);
    double _lastQuery = double.NegativeInfinity;

    public event Action<IReadOnlyList<Peer>>? PeersChanged;
    /// <summary>Interfaces changed (network up/down, hotspot on/off).</summary>
    public event Action<IReadOnlyList<LocalInterface>>? NetworkChanged;
    public Action<string>? Log { get; set; }
    public bool UdpBound { get; private set; }
    public bool MdnsRunning => _mdns is not null;

    public Discovery(LocalIdentity me, bool enableMdns = true)
    {
        _me = me;
        _enableMdns = enableMdns;
    }

    public LocalIdentity Identity
    {
        get { lock (_lock) return _me; }
        set
        {
            lock (_lock) _me = value;
            if (!_stopped) RestartMdnsAdvertising();
            Announce(3);
        }
    }

    /// <summary>false: listen only (no announces, no replies, no mDNS advertisement).</summary>
    public bool Advertising
    {
        get { lock (_lock) return _advertising; }
        set
        {
            lock (_lock)
            {
                if (_advertising == value) return;
                _advertising = value;
            }
            if (!_stopped) RestartMdnsAdvertising();
            if (value) Announce(3);
        }
    }

    public IReadOnlyList<LocalInterface> Interfaces { get { lock (_lock) return _ifs.ToList(); } }

    double Now => _clock.Elapsed.TotalSeconds;

    public void Start()
    {
        if (!_stopped) return;
        _stopped = false;
        _ifs = NetInfo.Interfaces();
        OpenUdp();
        new Thread(ReceiveLoop) { IsBackground = true, Name = "ferry-beacon-rx" }.Start();
        new Thread(AnnounceLoop) { IsBackground = true, Name = "ferry-beacon-tx" }.Start();
        try
        {
            NetworkChange.NetworkAddressChanged += OnNetworkChanged;
            NetworkChange.NetworkAvailabilityChanged += OnNetworkAvailabilityChanged;
        }
        catch (Exception e) { Log?.Invoke($"network change events unavailable: {e.Message}"); }
        if (_enableMdns) StartMdns();
        Announce(3);
    }

    void OpenUdp()
    {
        var s = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
        try
        {
            s.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
            if (OperatingSystem.IsMacOS() || OperatingSystem.IsIOS() || OperatingSystem.IsFreeBSD())
                s.SetRawSocketOption(0xffff, 0x0200, BitConverter.GetBytes(1));     // SOL_SOCKET, SO_REUSEPORT
            else if (OperatingSystem.IsLinux() || OperatingSystem.IsAndroid())
                s.SetRawSocketOption(1, 15, BitConverter.GetBytes(1));
        }
        catch (Exception e) { Log?.Invoke($"reuse option: {e.Message}"); }
        s.EnableBroadcast = true;
        try
        {
            s.Bind(new IPEndPoint(IPAddress.Any, FerryProtocol.UdpPort));
            UdpBound = true;
        }
        catch (SocketException e)
        {
            Log?.Invoke($"warning: cannot bind UDP {FerryProtocol.UdpPort} ({e.Message}); only announcing");
            try { s.Bind(new IPEndPoint(IPAddress.Any, 0)); } catch { }
            UdpBound = false;
        }
        if (OperatingSystem.IsWindows())
        {
            // Don't let an ICMP "port unreachable" from one peer kill the receive loop (WSAECONNRESET).
            try { s.IOControl(unchecked((int)0x9800000C), [0, 0, 0, 0], null); } catch { }
        }
        s.ReceiveTimeout = 500;
        _udp = s;
    }

    byte[] Message(string type)
    {
        LocalIdentity me;
        lock (_lock) me = _me;
        var o = new JsonObject
        {
            ["app"] = "ferry", ["v"] = 1, ["type"] = type, ["id"] = me.Id, ["name"] = me.Name,
            ["platform"] = me.Platform, ["port"] = me.Port,
        };
        return Json.Serialize(o);
    }

    /// <summary>Send <paramref name="count"/> announces 300 ms apart (Refresh / network change).</summary>
    public void Announce(int count = 1)
    {
        Interlocked.Exchange(ref _burst, Math.Max(count, 1));
        _wake.Set();
    }

    void AnnounceLoop()
    {
        var lastIfRefresh = Now;
        var lastAnnounce = double.NegativeInfinity;
        while (!_stopped)
        {
            if (Now - lastIfRefresh > 10)
            {
                RefreshInterfaces(raise: true);
                lastIfRefresh = Now;
            }
            int burst = Interlocked.Exchange(ref _burst, 0);
            if (burst > 0 || Now - lastAnnounce >= FerryProtocol.BeaconInterval.TotalSeconds)
            {
                if (Advertising) SendAnnounce();
                lastAnnounce = Now;
                if (burst > 1)
                {
                    for (int i = 1; i < burst && !_stopped; i++)
                    {
                        Thread.Sleep(300);
                        if (Advertising) SendAnnounce();
                    }
                    lastAnnounce = Now;
                }
            }
            Expire();
            MdnsMaintenance();
            _wake.WaitOne(500);
        }
    }

    void SendAnnounce()
    {
        var s = _udp;
        if (s is null) return;
        var msg = Message("announce");
        List<LocalInterface> ifs;
        lock (_lock) ifs = _ifs;
        foreach (var t in NetInfo.BroadcastTargets(ifs))
        {
            try { s.SendTo(msg, new IPEndPoint(t, FerryProtocol.UdpPort)); }
            catch (Exception) { }    // non-fatal (e.g. no route on this interface)
        }
    }

    void ReceiveLoop()
    {
        var buf = new byte[65535];
        while (!_stopped)
        {
            var s = _udp;
            if (s is null) return;
            EndPoint from = new IPEndPoint(IPAddress.Any, 0);
            int n;
            try { n = s.ReceiveFrom(buf, ref from); }
            catch (SocketException e) when (e.SocketErrorCode is SocketError.TimedOut or SocketError.WouldBlock
                                             or SocketError.ConnectionReset or SocketError.Interrupted)
            {
                continue;
            }
            catch (Exception)
            {
                if (_stopped) return;
                Thread.Sleep(50);
                continue;
            }
            try { HandleDatagram(buf.AsSpan(0, n), ((IPEndPoint)from).Address); }
            catch (Exception) { }
        }
    }

    void HandleDatagram(ReadOnlySpan<byte> data, IPAddress from)
    {
        JsonObject m;
        try { m = Json.ParseObject(data); }
        catch { return; }
        if (Json.Str(m["app"]) != "ferry") return;
        var type = Json.Str(m["type"]);
        if (type is not ("announce" or "reply")) return;
        var id = Json.Str(m["id"]) ?? m["id"]?.ToJsonString();
        LocalIdentity me;
        lock (_lock) me = _me;
        if (id is null || id == me.Id) return;
        if (from.IsIPv4MappedToIPv6) from = from.MapToIPv4();
        var ip = from.ToString();
        if (type == "announce" && Advertising && _udp is { } s)
        {
            try { s.SendTo(Message("reply"), new IPEndPoint(from, FerryProtocol.UdpPort)); }
            catch { }
        }
        if (!Json.TryInt(m["port"], out var port) || port is < 1 or > 65535) return;  // listen-only peers can't receive
        bool changed;
        lock (_lock)
        {
            if (!_peers.TryGetValue(id, out var e)) _peers[id] = e = new Entry { Id = id };
            var name = Json.Str(m["name"]) ?? "";
            var plat = Json.Str(m["platform"]) ?? "";
            changed = e.BeaconSeen < Now - FerryProtocol.BeaconPeerTtl.TotalSeconds || e.BeaconHost != ip
                      || e.BeaconPort != port || e.Name != name || e.Platform != plat;
            if (changed && !(e.BeaconSeen >= Now - FerryProtocol.BeaconPeerTtl.TotalSeconds))
                Log?.Invoke($"[beacon] '{name}' ({plat}) at {ip}:{port} id={id}");
            e.BeaconHost = ip;
            e.BeaconPort = (int)port;
            e.BeaconSeen = Now;
            if (name.Length > 0) e.Name = name;
            if (plat.Length > 0) e.Platform = plat;
        }
        if (changed) RaiseIfChanged();
    }

    void Expire()
    {
        lock (_lock)
        {
            var now = Now;
            foreach (var key in _peers.Keys.ToList())
            {
                var e = _peers[key];
                bool beacon = now - e.BeaconSeen < FerryProtocol.BeaconPeerTtl.TotalSeconds;
                bool mdns = now - e.MdnsSeen < MdnsTtl.TotalSeconds;
                if (!beacon && !mdns) _peers.Remove(key);
            }
        }
        RaiseIfChanged();
    }

    public IReadOnlyList<Peer> Peers
    {
        get
        {
            lock (_lock)
            {
                var now = Now;
                var list = new List<Peer>();
                foreach (var e in _peers.Values)
                {
                    bool beacon = e.BeaconHost is not null && now - e.BeaconSeen < FerryProtocol.BeaconPeerTtl.TotalSeconds;
                    bool mdns = e.MdnsHost is not null && now - e.MdnsSeen < MdnsTtl.TotalSeconds;
                    if (!beacon && !mdns) continue;
                    // Prefer the most recently confirmed address.
                    bool useBeacon = beacon && (!mdns || e.BeaconSeen >= e.MdnsSeen);
                    list.Add(new Peer
                    {
                        Id = e.Id, Name = e.Name.Length > 0 ? e.Name : "Unknown device", Platform = e.Platform,
                        Host = useBeacon ? e.BeaconHost! : e.MdnsHost!, Port = useBeacon ? e.BeaconPort : e.MdnsPort,
                        ViaBeacon = beacon, ViaMdns = mdns,
                    });
                }
                return list.OrderBy(p => p.Name, StringComparer.CurrentCultureIgnoreCase).ThenBy(p => p.Id).ToList();
            }
        }
    }

    public Peer? Find(string id) => Peers.FirstOrDefault(p => p.Id == id);

    void RaiseIfChanged()
    {
        var peers = Peers;
        var sig = string.Join("|", peers.Select(p => $"{p.Id},{p.Name},{p.Platform},{p.Host},{p.Port}"));
        lock (_lock)
        {
            if (sig == _lastSignature) return;
            _lastSignature = sig;
        }
        try { PeersChanged?.Invoke(peers); } catch { }
    }

    /// <summary>"Refresh": drop beacon-only peers, 3 announces 300 ms apart, restart the mDNS browse.</summary>
    public void Refresh()
    {
        lock (_lock)
        {
            foreach (var key in _peers.Keys.ToList())
            {
                var e = _peers[key];
                if (Now - e.MdnsSeen >= MdnsTtl.TotalSeconds) _peers.Remove(key);
                else { e.BeaconSeen = double.NegativeInfinity; e.BeaconHost = null; }
            }
        }
        RefreshInterfaces(raise: true);
        RaiseIfChanged();
        Announce(3);
        _lastQuery = double.NegativeInfinity;
        _wake.Set();
    }

    void OnNetworkChanged(object? sender, EventArgs e)
    {
        RefreshInterfaces(raise: true);
        RestartMdnsAdvertising();
        Announce(3);
    }

    void OnNetworkAvailabilityChanged(object? sender, NetworkAvailabilityEventArgs e) => OnNetworkChanged(sender, e);

    void RefreshInterfaces(bool raise)
    {
        var ifs = NetInfo.Interfaces();
        bool changed;
        lock (_lock)
        {
            changed = !ifs.Select(i => i.Address.ToString() + i.Mask).SequenceEqual(_ifs.Select(i => i.Address.ToString() + i.Mask));
            _ifs = ifs;
        }
        if (changed && raise)
        {
            try { NetworkChanged?.Invoke(ifs); } catch { }
        }
    }

    // ------------------------------------------------------------ mDNS / DNS-SD

    static readonly DomainName ServiceName = new("_ferry._tcp");
    static readonly DomainName ServiceFqdn = new("_ferry._tcp.local");

    void StartMdns()
    {
        try
        {
            _mdns = new MulticastService(nics => nics.Where(n =>
                n.NetworkInterfaceType != NetworkInterfaceType.Loopback && n.OperationalStatus == OperationalStatus.Up))
            {
                UseIpv6 = false,
                UseIpv4 = true,
            };
            _mdns.AnswerReceived += OnMdnsAnswer;
            _sd = new ServiceDiscovery(_mdns);
            _sd.ServiceInstanceDiscovered += (_, e) => OnInstance(e.ServiceInstanceName, e.Message);
            _sd.ServiceInstanceShutdown += (_, e) => OnInstanceGone(e.ServiceInstanceName);
            _mdns.Start();
            RestartMdnsAdvertising();
            _lastQuery = double.NegativeInfinity;
            Log?.Invoke("[mdns] started");
        }
        catch (Exception e)
        {
            Log?.Invoke($"[mdns] unavailable ({e.Message}); using the UDP beacon only");
            try { _sd?.Dispose(); } catch { }
            try { _mdns?.Dispose(); } catch { }
            _sd = null;
            _mdns = null;
        }
    }

    void RestartMdnsAdvertising()
    {
        var sd = _sd;
        if (sd is null) return;
        try
        {
            if (_profile is not null)
            {
                try { sd.Unadvertise(_profile); } catch { }
                _profile = null;
            }
            LocalIdentity me;
            bool adv;
            List<LocalInterface> ifs;
            lock (_lock) { me = _me; adv = _advertising; ifs = _ifs; }
            if (!adv || me.Port <= 0) return;
            var profile = MakeProfile(me, ifs);
            sd.Advertise(profile);
            sd.Announce(profile);
            _profile = profile;
        }
        catch (Exception e) { Log?.Invoke($"[mdns] advertise failed: {e.Message}"); }
    }

    /// <summary>Service instance "&lt;name&gt;._ferry._tcp.local" with TXT id/name/platform/v, SRV → a safe
    /// host name ("ferry-&lt;id8&gt;.local") whose A records are our IPv4 addresses.</summary>
    internal static ServiceProfile MakeProfile(LocalIdentity me, IEnumerable<LocalInterface> ifs)
    {
        var instanceLabel = Sanitizer.TrimUtf8(me.Name.Length > 0 ? me.Name : "Ferry", 63);
        var instance = new DomainName(instanceLabel);   // single label, may contain dots/spaces
        var host = new DomainName("ferry-" + new string(me.Id.Where(char.IsAsciiLetterOrDigit).Take(12).ToArray()).ToLowerInvariant(), "local");
        var fqn = DomainName.Join(instance, ServiceName, new DomainName("local"));
        var p = new ServiceProfile
        {
            InstanceName = instance,
            ServiceName = ServiceName,
            HostName = host,
        };
        p.Resources.Add(new SRVRecord { Name = fqn, Port = (ushort)me.Port, Target = host });
        var txt = new TXTRecord { Name = fqn };
        txt.Strings.Add("id=" + me.Id);
        txt.Strings.Add("name=" + Sanitizer.TrimUtf8(me.Name, 200));
        txt.Strings.Add("platform=" + me.Platform);
        txt.Strings.Add("v=1");
        p.Resources.Add(txt);
        foreach (var i in ifs.Where(i => i.IsUsable || i.Kind == InterfaceKind.Hotspot))
            p.Resources.Add(new ARecord { Name = host, Address = i.Address });
        return p;
    }

    void MdnsMaintenance()
    {
        var sd = _sd;
        if (sd is null) return;
        if (Now - _lastQuery < MdnsRequery.TotalSeconds) return;
        _lastQuery = Now;
        try { sd.QueryServiceInstances(ServiceName); }
        catch (Exception e) { Log?.Invoke($"[mdns] query failed: {e.Message}"); }
    }

    void OnInstance(DomainName instance, Message? msg)
    {
        if (msg is not null) Absorb(msg);
        var key = instance.ToString();
        bool needSrv, needTxt;
        lock (_lock)
        {
            needSrv = !_srv.ContainsKey(key);
            needTxt = !_txt.ContainsKey(key);
        }
        try
        {
            if (needSrv) _mdns?.SendQuery(instance, DnsClass.IN, DnsType.SRV);
            if (needTxt) _mdns?.SendQuery(instance, DnsClass.IN, DnsType.TXT);
        }
        catch { }
        Resolve(key);
    }

    void OnInstanceGone(DomainName instance)
    {
        var key = instance.ToString();
        lock (_lock)
        {
            _srv.Remove(key);
            _txt.Remove(key);
            foreach (var e in _peers.Values.Where(e => string.Equals(e.MdnsInstance, key, StringComparison.OrdinalIgnoreCase)))
            {
                e.MdnsSeen = double.NegativeInfinity;
                e.MdnsHost = null;
            }
        }
        Expire();
    }

    void OnMdnsAnswer(object? sender, MessageEventArgs e)
    {
        try
        {
            var touched = Absorb(e.Message);
            foreach (var k in touched) Resolve(k);
        }
        catch { }
    }

    /// <summary>Collect SRV/TXT/A records; returns the instance names that got new data.</summary>
    List<string> Absorb(Message msg)
    {
        var touched = new List<string>();
        var records = msg.Answers.Concat(msg.AdditionalRecords).ToList();
        lock (_lock)
        {
            foreach (var r in records)
            {
                switch (r)
                {
                    case SRVRecord srv when IsFerry(srv.Name):
                    {
                        var k = srv.Name.ToString();
                        if (srv.TTL == TimeSpan.Zero) { _srv.Remove(k); touched.Add(k); break; }
                        _srv[k] = (srv.Target.ToString(), srv.Port, Now);
                        touched.Add(k);
                        break;
                    }
                    case TXTRecord txt when IsFerry(txt.Name):
                    {
                        var k = txt.Name.ToString();
                        var d = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                        foreach (var s in txt.Strings)
                        {
                            int eq = s.IndexOf('=');
                            if (eq > 0) d[s[..eq]] = s[(eq + 1)..];
                        }
                        _txt[k] = d;
                        touched.Add(k);
                        break;
                    }
                    case ARecord a:
                    {
                        var h = a.Name.ToString();
                        if (!_addrs.TryGetValue(h, out var l)) _addrs[h] = l = [];
                        if (!l.Contains(a.Address)) l.Add(a.Address);
                        foreach (var (k, v) in _srv)
                            if (string.Equals(v.Target, h, StringComparison.OrdinalIgnoreCase)) touched.Add(k);
                        break;
                    }
                    case PTRRecord ptr when ptr.Name.ToString().Equals(ServiceFqdn.ToString(), StringComparison.OrdinalIgnoreCase)
                                            && ptr.TTL == TimeSpan.Zero:
                        OnInstanceGoneLocked(ptr.DomainName.ToString());
                        break;
                }
            }
        }
        return touched;
    }

    void OnInstanceGoneLocked(string key)
    {
        _srv.Remove(key);
        _txt.Remove(key);
        foreach (var e in _peers.Values.Where(e => string.Equals(e.MdnsInstance, key, StringComparison.OrdinalIgnoreCase)))
        {
            e.MdnsSeen = double.NegativeInfinity;
            e.MdnsHost = null;
        }
    }

    static bool IsFerry(DomainName name) =>
        name.ToString().EndsWith("._ferry._tcp.local", StringComparison.OrdinalIgnoreCase);

    void Resolve(string key)
    {
        string? target = null;
        int port = 0;
        Dictionary<string, string>? txt;
        List<IPAddress>? addrs = null;
        lock (_lock)
        {
            if (_srv.TryGetValue(key, out var srv)) { target = srv.Target; port = srv.Port; }
            _txt.TryGetValue(key, out txt);
            if (target is not null) _addrs.TryGetValue(target, out addrs);
        }
        if (target is null || txt is null)
            return;
        if (addrs is null || addrs.Count == 0)
        {
            try { _mdns?.SendQuery(new DomainName(target), DnsClass.IN, DnsType.A); } catch { }
            return;
        }
        if (!txt.TryGetValue("id", out var id) || id.Length == 0) return;
        LocalIdentity me;
        lock (_lock) me = _me;
        if (id == me.Id || port <= 0) return;
        var ip = PickAddress(addrs);
        lock (_lock)
        {
            if (!_peers.TryGetValue(id, out var e)) _peers[id] = e = new Entry { Id = id };
            bool fresh = Now - e.MdnsSeen >= MdnsTtl.TotalSeconds;
            e.MdnsHost = ip.ToString();
            e.MdnsPort = port;
            e.MdnsSeen = Now;
            e.MdnsInstance = key;
            if (txt.TryGetValue("name", out var n) && n.Length > 0) e.Name = n;
            else if (e.Name.Length == 0) e.Name = key.Split("._ferry")[0];
            if (txt.TryGetValue("platform", out var pl) && pl.Length > 0) e.Platform = pl;
            if (fresh) Log?.Invoke($"[mdns] '{e.Name}' ({e.Platform}) at {ip}:{port} id={id}");
        }
        RaiseIfChanged();
    }

    /// <summary>Prefer an address in one of our subnets.</summary>
    IPAddress PickAddress(List<IPAddress> addrs)
    {
        List<LocalInterface> ifs;
        lock (_lock) ifs = _ifs;
        foreach (var a in addrs)
        {
            var ab = a.GetAddressBytes();
            foreach (var i in ifs)
            {
                var ib = i.Address.GetAddressBytes();
                var mb = i.Mask.GetAddressBytes();
                if (ab.Length == 4 && Enumerable.Range(0, 4).All(k => (ab[k] & mb[k]) == (ib[k] & mb[k]))) return a;
            }
        }
        return addrs.FirstOrDefault(a => !NetInfo.IsLinkLocal(a)) ?? addrs[0];
    }

    public void Dispose()
    {
        if (_stopped) return;
        _stopped = true;
        try
        {
            NetworkChange.NetworkAddressChanged -= OnNetworkChanged;
            NetworkChange.NetworkAvailabilityChanged -= OnNetworkAvailabilityChanged;
        }
        catch { }
        _wake.Set();
        try
        {
            if (_profile is not null) _sd?.Unadvertise(_profile);
        }
        catch { }
        try { _sd?.Dispose(); } catch { }
        try { _mdns?.Stop(); _mdns?.Dispose(); } catch { }
        _sd = null;
        _mdns = null;
        try { _udp?.Close(); } catch { }
        _udp = null;
    }
}
