using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;

namespace Ferry.Core;

public enum InterfaceKind { WiFi, Ethernet, Hotspot, Cellular, Vpn, Other }

public sealed record LocalInterface(string Name, string Description, IPAddress Address, IPAddress Mask, IPAddress Broadcast,
    InterfaceKind Kind)
{
    /// <summary>A real local network (not cellular/VPN, not link-local).</summary>
    public bool IsUsable => Kind is not (InterfaceKind.Cellular or InterfaceKind.Vpn) && !NetInfo.IsLinkLocal(Address);

    public string KindLabel => Kind switch
    {
        InterfaceKind.WiFi => "Wi-Fi",
        InterfaceKind.Ethernet => "Ethernet",
        InterfaceKind.Hotspot => "Hotspot",
        InterfaceKind.Cellular => "Cellular",
        InterfaceKind.Vpn => "VPN",
        _ => "Network",
    };
}

/// <summary>Enumerates up, non-loopback IPv4 interfaces (including the Windows Mobile Hotspot adapter).</summary>
public static class NetInfo
{
    public static List<LocalInterface> Interfaces()
    {
        var list = new List<LocalInterface>();
        NetworkInterface[] all;
        try { all = NetworkInterface.GetAllNetworkInterfaces(); }
        catch { return list; }
        foreach (var ni in all)
        {
            try
            {
                if (ni.OperationalStatus != OperationalStatus.Up) continue;
                if (ni.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
                var props = ni.GetIPProperties();
                foreach (var ua in props.UnicastAddresses)
                {
                    if (ua.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                    if (IPAddress.IsLoopback(ua.Address)) continue;
                    var mask = ua.IPv4Mask;
                    if (mask is null || mask.Equals(IPAddress.Any))
                        mask = ua.PrefixLength is > 0 and <= 32 ? PrefixToMask(ua.PrefixLength) : PrefixToMask(24);
                    list.Add(new LocalInterface(ni.Name, ni.Description, ua.Address, mask,
                        BroadcastAddress(ua.Address, mask), Classify(ni, ua.Address)));
                }
            }
            catch { }
        }
        // Usable first, Wi-Fi/hotspot/ethernet before the rest.
        return list.OrderBy(i => i.IsUsable ? 0 : 1).ThenBy(i => i.Kind).ThenBy(i => i.Name, StringComparer.Ordinal).ToList();
    }

    public static bool HasUsableNetwork(IEnumerable<LocalInterface>? ifs = null) => (ifs ?? Interfaces()).Any(i => i.IsUsable);

    public static bool IsLinkLocal(IPAddress a)
    {
        var b = a.GetAddressBytes();
        return b.Length == 4 && b[0] == 169 && b[1] == 254;
    }

    public static InterfaceKind Classify(NetworkInterface ni, IPAddress addr)
    {
        var name = ni.Name ?? "";
        var desc = ni.Description ?? "";
        string both = (name + " " + desc).ToLowerInvariant();
        // Windows Mobile Hotspot: "Microsoft Wi-Fi Direct Virtual Adapter" with 192.168.137.1 (ICS),
        // or the legacy hosted network adapter. macOS Internet Sharing: bridge100 192.168.2.1.
        if (both.Contains("wi-fi direct virtual") || both.Contains("hosted network") || both.Contains("virtual wifi")
            || addr.ToString().StartsWith("192.168.137.", StringComparison.Ordinal) || name.StartsWith("bridge1", StringComparison.Ordinal))
            return InterfaceKind.Hotspot;
        if (ni.NetworkInterfaceType is NetworkInterfaceType.Ppp or NetworkInterfaceType.Tunnel
            || both.Contains("vpn") || both.Contains("tap-windows") || both.Contains("wireguard") || both.Contains("tailscale")
            || both.Contains("zerotier") || name.StartsWith("utun", StringComparison.Ordinal) || name.StartsWith("ipsec", StringComparison.Ordinal)
            || name.StartsWith("ppp", StringComparison.Ordinal) || name.StartsWith("tun", StringComparison.Ordinal))
            return InterfaceKind.Vpn;
        if (ni.NetworkInterfaceType is NetworkInterfaceType.Wwanpp or NetworkInterfaceType.Wwanpp2
            || both.Contains("mobile broadband") || both.Contains("cellular") || name.StartsWith("pdp_ip", StringComparison.Ordinal))
            return InterfaceKind.Cellular;
        if (ni.NetworkInterfaceType == NetworkInterfaceType.Wireless80211 || both.Contains("wi-fi") || both.Contains("wireless")
            || both.Contains("wlan"))
            return InterfaceKind.WiFi;
        // macOS: en0 is Wi-Fi on laptops; anything "en*" is ethernet-like.
        if (ni.NetworkInterfaceType is NetworkInterfaceType.Ethernet or NetworkInterfaceType.GigabitEthernet
            or NetworkInterfaceType.FastEthernetT or NetworkInterfaceType.FastEthernetFx || name.StartsWith("en", StringComparison.Ordinal))
            return name == "en0" && OperatingSystem.IsMacOS() ? InterfaceKind.WiFi : InterfaceKind.Ethernet;
        return InterfaceKind.Other;
    }

    public static IPAddress PrefixToMask(int prefix)
    {
        if (prefix < 0 || prefix > 32) throw new ArgumentOutOfRangeException(nameof(prefix));
        uint m = prefix == 0 ? 0u : uint.MaxValue << (32 - prefix);
        return new IPAddress([(byte)(m >> 24), (byte)(m >> 16), (byte)(m >> 8), (byte)m]);
    }

    /// <summary>Directed broadcast address: ip | ~mask (e.g. 192.168.1.23/24 → 192.168.1.255).</summary>
    public static IPAddress BroadcastAddress(IPAddress ip, IPAddress mask)
    {
        var a = ip.GetAddressBytes();
        var m = mask.GetAddressBytes();
        if (a.Length != 4 || m.Length != 4) throw new ArgumentException("IPv4 only");
        var b = new byte[4];
        for (int i = 0; i < 4; i++) b[i] = (byte)(a[i] | ~m[i]);
        return new IPAddress(b);
    }

    /// <summary>Broadcast targets for the beacon: 255.255.255.255 plus each interface's directed broadcast.
    /// /31 and /32 interfaces have no broadcast address and are skipped.</summary>
    public static List<IPAddress> BroadcastTargets(IEnumerable<LocalInterface> ifs)
    {
        var set = new List<IPAddress> { IPAddress.Broadcast };
        foreach (var i in ifs)
        {
            var maskBytes = i.Mask.GetAddressBytes();
            int prefix = maskBytes.Sum(b => System.Numerics.BitOperations.PopCount(b));
            if (prefix >= 31) continue;
            if (!set.Contains(i.Broadcast)) set.Add(i.Broadcast);
        }
        return set;
    }

    /// <summary>"192.168.1.5", "192.168.1.5:47000" → (host, port).</summary>
    public static bool TryParseHostPort(string s, int defaultPort, out string host, out int port)
    {
        host = "";
        port = defaultPort;
        s = s.Trim();
        if (s.Length == 0) return false;
        if (s.StartsWith('['))
        {
            int close = s.IndexOf(']');
            if (close < 0) return false;
            host = s[1..close];
            var rest = s[(close + 1)..];
            if (rest.StartsWith(':') && !int.TryParse(rest[1..], out port)) return false;
        }
        else if (s.Count(c => c == ':') == 1)
        {
            var i = s.IndexOf(':');
            host = s[..i];
            if (!int.TryParse(s[(i + 1)..], out port)) return false;
        }
        else host = s;
        if (port is < 1 or > 65535 || host.Length == 0) return false;
        if (IPAddress.TryParse(host, out var ip))
        {
            // IPAddress.TryParse also accepts "1234" or "10.1" (inet_aton forms); require a dotted quad.
            if (ip.AddressFamily == AddressFamily.InterNetworkV6) return true;
            var parts = host.Split('.');
            return parts.Length == 4 && parts.All(p => p.Length is > 0 and <= 3 && p.All(char.IsAsciiDigit));
        }
        // hostnames: letters, digits, '-', '.'
        return host.All(c => char.IsAsciiLetterOrDigit(c) || c is '-' or '.') && host.Any(char.IsAsciiLetter);
    }
}
