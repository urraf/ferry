using System.Collections.ObjectModel;
using Avalonia.Threading;
using CommunityToolkit.Mvvm.ComponentModel;
using Ferry.App.Services;
using Ferry.Core;

namespace Ferry.App.ViewModels;

/// <summary>What the model needs from the UI layer (windows, popups, clipboard).</summary>
public interface IUiHost
{
    /// <summary>Show the incoming-offer popup; completes with the user's choice (or false when withdrawn).</summary>
    Task<(bool Accept, bool Trust)> AskIncomingAsync(IncomingOffer offer, CancellationToken withdrawn);
    void ShowReceived(TransferItem item);
    void ShowReceivedText(string from, string platform, string text);
    void ShowChooser(SendContent content);
    void ShowMain();
    Task CopyToClipboardAsync(string text);
}

/// <summary>The app's brain: identity, receiver, discovery, devices, transfers and settings.</summary>
public sealed partial class AppModel : ObservableObject, ITransferServerHandler
{
    public AppSettings Settings { get; }
    public IUiHost? Ui { get; set; }
    public ObservableCollection<DeviceItem> Devices { get; } = [];
    public ObservableCollection<TransferItem> Transfers { get; } = [];
    public ObservableCollection<TrustedDevice> TrustedDevices { get; } = [];

    TransferServer? _server;
    Discovery? _discovery;
    readonly bool _live;
    DispatcherTimer? _timer;
    DateTime _noPeersSince = DateTime.UtcNow;
    DateTime _scanUntil = DateTime.MinValue;

    [ObservableProperty] private string _deviceName;
    [ObservableProperty] private bool _receiving;
    [ObservableProperty] private bool _playSounds;
    [ObservableProperty] private bool _showPopups;
    [ObservableProperty] private bool _startWithWindows;
    [ObservableProperty] private string _downloadDirectory;
    [ObservableProperty] private bool _scanning;
    [ObservableProperty] private bool _networkAvailable = true;
    [ObservableProperty] private bool _showNoPeerHint;
    [ObservableProperty] private string _localAddresses = "";
    [ObservableProperty] private string _statusText = "";
    [ObservableProperty] private int _listenPort;
    [ObservableProperty] private string? _receiveError;
    [ObservableProperty] private bool _hasDevices;
    [ObservableProperty] private bool _hasTransfers;
    [ObservableProperty] private bool _hasFinishedTransfers;

    public string Version => PlatformServices.AppVersion;
    public bool StartWithWindowsSupported => PlatformServices.StartWithWindowsSupported;
    public string DeviceId => Settings.DeviceId;

    public AppModel(AppSettings settings, bool live = true)
    {
        Settings = settings;
        _live = live;
        _deviceName = settings.DeviceName;
        _receiving = settings.Receiving;
        _playSounds = settings.PlaySounds;
        _showPopups = settings.ShowPopups;
        _downloadDirectory = settings.DownloadDirectory;
        _startWithWindows = PlatformServices.GetStartWithWindows();
        Sounds.Enabled = settings.PlaySounds;
        foreach (var t in settings.Trusted) TrustedDevices.Add(t);
        Devices.CollectionChanged += (_, _) => HasDevices = Devices.Count > 0;
        Transfers.CollectionChanged += (_, _) => UpdateTransferFlags();
        UpdateNetwork(NetInfo.Interfaces());
        UpdateStatus();
    }

    public LocalIdentity Identity => new(Settings.DeviceId, DeviceName, FerryProtocol.Platform, ListenPort);

    // ------------------------------------------------------------ lifecycle

    public void Start()
    {
        if (!_live) return;
        _discovery = new Discovery(Identity);
        _discovery.PeersChanged += _ => Dispatcher.UIThread.Post(RebuildDevices);
        _discovery.NetworkChanged += ifs => Dispatcher.UIThread.Post(() => UpdateNetwork(ifs));
        if (Receiving) StartServer();
        _discovery.Advertising = Receiving && ListenPort > 0;
        _discovery.Identity = Identity;
        _discovery.Start();
        _scanUntil = DateTime.UtcNow.AddSeconds(5);
        Scanning = true;
        RebuildDevices();
        _timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(250) };
        _timer.Tick += (_, _) => Tick();
        _timer.Start();
    }

    public void Shutdown()
    {
        _timer?.Stop();
        try { _discovery?.Dispose(); } catch { }
        try { _server?.Stop(); } catch { }
        foreach (var t in Transfers.Where(t => t.Session.IsActive && !t.IsIncoming)) t.Cancel();
        Settings.Save();
    }

    void StartServer()
    {
        try
        {
            Directory.CreateDirectory(DownloadDirectory);
            _server = new TransferServer(this);
            ListenPort = _server.Start(FerryProtocol.TcpPort);
            ReceiveError = null;
        }
        catch (Exception e)
        {
            _server = null;
            ListenPort = 0;
            ReceiveError = e.Message;
        }
        UpdateStatus();
    }

    void StopServer()
    {
        try { _server?.Stop(); } catch { }
        _server = null;
        ListenPort = 0;
        UpdateStatus();
    }

    int _tick;

    void Tick()
    {
        foreach (var t in Transfers) if (t.Session.IsActive || t.StatusText.Length == 0) t.Refresh();
        if (Scanning && DateTime.UtcNow > _scanUntil) Scanning = false;
        if (Devices.Count > 0 || !NetworkAvailable) _noPeersSince = DateTime.UtcNow;
        ShowNoPeerHint = NetworkAvailable && Devices.Count == 0 && DateTime.UtcNow - _noPeersSince > TimeSpan.FromSeconds(10);
        if (++_tick % 20 == 0) UpdateNetwork(NetInfo.Interfaces());   // every 5 s, in case events are missed
        UpdateTransferFlags();
    }

    void UpdateTransferFlags()
    {
        HasTransfers = Transfers.Count > 0;
        HasFinishedTransfers = Transfers.Any(t => t.CanDismiss);
    }

    public void UpdateNetwork(IReadOnlyList<LocalInterface> ifs)
    {
        var usable = ifs.Where(i => i.IsUsable).ToList();
        NetworkAvailable = usable.Count > 0;
        LocalAddresses = usable.Count > 0
            ? string.Join("  ·  ", usable.Select(i => $"{i.Address} ({i.KindLabel})"))
            : "no local network";
    }

    void UpdateStatus()
    {
        StatusText = !Receiving ? "Receiving is off — nearby devices can't see this PC"
            : ReceiveError is not null ? $"Can't receive: {ReceiveError}"
            : ListenPort > 0 ? $"Visible to nearby devices · port {ListenPort}"
            : "Starting…";
    }

    // ------------------------------------------------------------ settings

    partial void OnDeviceNameChanged(string value)
    {
        var name = value.Trim();
        if (name.Length == 0) return;
        Settings.DeviceName = name;
        Settings.Save();
        if (_discovery is not null) _discovery.Identity = Identity;
    }

    partial void OnReceivingChanged(bool value)
    {
        Settings.Receiving = value;
        Settings.Save();
        if (_live)
        {
            if (value && _server is null) StartServer();
            if (!value) StopServer();
            if (_discovery is not null)
            {
                _discovery.Identity = Identity;
                _discovery.Advertising = value && ListenPort > 0;
            }
        }
        UpdateStatus();
    }

    partial void OnListenPortChanged(int value) => UpdateStatus();
    partial void OnReceiveErrorChanged(string? value) => UpdateStatus();

    partial void OnPlaySoundsChanged(bool value)
    {
        Settings.PlaySounds = value;
        Sounds.Enabled = value;
        Settings.Save();
    }

    partial void OnShowPopupsChanged(bool value)
    {
        Settings.ShowPopups = value;
        Settings.Save();
    }

    partial void OnStartWithWindowsChanged(bool value) => PlatformServices.SetStartWithWindows(value);

    partial void OnDownloadDirectoryChanged(string value)
    {
        Settings.DownloadDirectory = value;
        Settings.Save();
        try { Directory.CreateDirectory(value); } catch { }
    }

    public void ResetDownloadDirectory() => DownloadDirectory = PlatformServices.DefaultDownloadDirectory();
    public void OpenDownloads() => PlatformServices.OpenFolder(DownloadDirectory);

    public bool IsTrusted(string id) => TrustedDevices.Any(t => t.Id == id);

    public void Trust(string id, string name, string platform)
    {
        if (id.Length == 0 || IsTrusted(id)) return;
        var t = new TrustedDevice { Id = id, Name = name, Platform = platform };
        TrustedDevices.Add(t);
        Settings.Trusted = TrustedDevices.ToList();
        Settings.Save();
    }

    public void Untrust(TrustedDevice t)
    {
        TrustedDevices.Remove(t);
        Settings.Trusted = TrustedDevices.ToList();
        Settings.Save();
    }

    public void MarkSetupDone()
    {
        Settings.SetupDone = true;
        Settings.Save();
    }

    // ------------------------------------------------------------ devices

    public void Refresh()
    {
        _scanUntil = DateTime.UtcNow.AddSeconds(5);
        Scanning = true;
        _noPeersSince = DateTime.UtcNow;
        ShowNoPeerHint = false;
        _discovery?.Refresh();
        UpdateNetwork(NetInfo.Interfaces());
        RebuildDevices();
    }

    public void AddManualDevice(string host, int port)
    {
        if (Settings.ManualDevices.Any(m => m.Host == host && m.Port == port)) return;
        Settings.ManualDevices.Add(new ManualDevice { Host = host, Port = port, Name = host });
        Settings.Save();
        RebuildDevices();
    }

    public void RemoveManualDevice(DeviceItem d)
    {
        Settings.ManualDevices.RemoveAll(m => m.Host == d.Host && m.Port == d.Port);
        Settings.Save();
        RebuildDevices();
    }

    /// <summary>Merge discovered peers and manual devices into <see cref="Devices"/>, keeping item instances.</summary>
    public void RebuildDevices()
    {
        var peers = _discovery?.Peers ?? [];
        var wanted = new List<(string Key, Action<DeviceItem> Apply, Func<DeviceItem> Make)>();
        foreach (var p in peers)
        {
            var peer = p;
            wanted.Add((peer.Id, d => { d.Name = peer.Name; d.Platform = peer.Platform; d.Host = peer.Host; d.Port = peer.Port; },
                () => new DeviceItem { Id = peer.Id, Name = peer.Name, Platform = peer.Platform, Host = peer.Host, Port = peer.Port }));
        }
        foreach (var m in Settings.ManualDevices)
        {
            if (peers.Any(p => p.Host == m.Host && p.Port == m.Port)) continue;   // discovered anyway
            var man = m;
            wanted.Add(($"manual:{man.Host}:{man.Port}", d => { d.Host = man.Host; d.Port = man.Port; },
                () => new DeviceItem { Name = man.Name.Length > 0 ? man.Name : man.Host, Host = man.Host, Port = man.Port, IsManual = true }));
        }
        SyncDevices(wanted);
    }

    void SyncDevices(List<(string Key, Action<DeviceItem> Apply, Func<DeviceItem> Make)> wanted)
    {
        var keys = wanted.Select(w => w.Key).ToHashSet();
        for (int i = Devices.Count - 1; i >= 0; i--)
            if (!keys.Contains(Devices[i].Key)) Devices.RemoveAt(i);
        for (int i = 0; i < wanted.Count; i++)
        {
            var existing = Devices.FirstOrDefault(d => d.Key == wanted[i].Key);
            if (existing is null)
            {
                var d = wanted[i].Make();
                Devices.Insert(Math.Min(i, Devices.Count), d);
            }
            else
            {
                wanted[i].Apply(existing);
                var idx = Devices.IndexOf(existing);
                if (idx != i && i < Devices.Count) Devices.Move(idx, i);
            }
        }
    }

    /// <summary>Screenshots / tests: show these devices without running discovery.</summary>
    public void SetDemoDevices(IEnumerable<DeviceItem> items)
    {
        Devices.Clear();
        foreach (var d in items) Devices.Add(d);
    }

    // ------------------------------------------------------------ sending

    public async Task SendAsync(IEnumerable<DeviceItem> devices, SendContent content)
    {
        var targets = devices.ToList();
        if (targets.Count == 0) return;
        List<SendItem> items = [];
        if (!content.IsText)
        {
            try { items = await Task.Run(() => TransferClient.Collect(content.Files!)); }
            catch (Exception e)
            {
                foreach (var d in targets) AddFailed(d, content, e.Message);
                return;
            }
            if (items.Count == 0)
            {
                foreach (var d in targets) AddFailed(d, content, "nothing to send (empty folders?)");
                return;
            }
        }
        foreach (var d in targets) StartSend(d, items, content);
    }

    void AddFailed(DeviceItem d, SendContent content, string error)
    {
        var s = new TransferSession(TransferDirection.Send, d.Name, 0, 0) { Summary = content.Summary, PeerPlatform = d.Platform };
        s.SetState(TransferState.Failed, error: error);
        Transfers.Insert(0, new TransferItem(s));
    }

    void StartSend(DeviceItem d, List<SendItem> items, SendContent content)
    {
        var session = new TransferSession(TransferDirection.Send, d.Name, items.Count, items.Sum(i => i.Size))
        {
            PeerPlatform = d.Platform, PeerId = d.Id, IsText = content.IsText,
            Summary = content.IsText ? (SendContent.IsUrl(content.Text) ? "Link" : "Text") : content.Summary,
        };
        string id = d.Id ?? "";
        string lastHost = d.Host;
        int lastPort = d.Port;
        (string, int) Locate()
        {
            // Re-find the peer by id: its IP may have changed after a Wi-Fi reconnect.
            var p = id.Length > 0 ? _discovery?.Find(id) : null;
            if (p is not null) { lastHost = p.Host; lastPort = p.Port; }
            return (lastHost, lastPort);
        }
        var sender = new Sender(Identity, items, content.Text, Locate, new SendOptions(), session);
        var item = new TransferItem(session);
        session.Updated += _ => Dispatcher.UIThread.Post(() =>
        {
            item.Refresh();
            UpdateDeviceActivity();
        });
        Transfers.Insert(0, item);
        _ = sender.RunAsync();
    }

    void UpdateDeviceActivity()
    {
        foreach (var d in Devices)
        {
            var active = Transfers.FirstOrDefault(t => t.Session.IsActive && !t.IsIncoming &&
                                                       (t.Session.PeerId is not null ? t.Session.PeerId == d.Id : t.Session.PeerName == d.Name));
            d.Activity = active is null ? "" : active.Session.State switch
            {
                TransferState.WaitingForAcceptance => "Waiting…",
                TransferState.Transferring => $"Sending {active.Session.Fraction * 100:0}%",
                TransferState.Reconnecting => "Reconnecting…",
                _ => "",
            };
        }
    }

    public void ClearFinished()
    {
        foreach (var t in Transfers.Where(t => t.CanDismiss).ToList()) Transfers.Remove(t);
    }

    public void Dismiss(TransferItem t) => Transfers.Remove(t);

    // ------------------------------------------------------------ receiving (ITransferServerHandler, background threads)

    string ITransferServerHandler.DownloadDirectory => Settings.DownloadDirectory;

    async Task<OfferDecision> ITransferServerHandler.DecideAsync(IncomingOffer offer, CancellationToken withdrawn)
    {
        var o = offer.Offer;
        if (IsTrusted(o.SenderId)) return OfferDecision.Accepted;
        var ui = Ui;
        if (ui is null) return OfferDecision.Declined;
        var (accept, trust) = await Dispatcher.UIThread.InvokeAsync(() => ui.AskIncomingAsync(offer, withdrawn));
        if (accept && trust) Dispatcher.UIThread.Post(() => Trust(o.SenderId, o.SenderName, o.Platform));
        return accept ? OfferDecision.Accepted : OfferDecision.Declined;
    }

    void ITransferServerHandler.OfferWithdrawn(IncomingOffer offer, bool timedOut) { }

    void ITransferServerHandler.TransferStarted(IncomingOffer offer, TransferSession session)
    {
        Dispatcher.UIThread.Post(() =>
        {
            var item = new TransferItem(session);
            session.Updated += _ => Dispatcher.UIThread.Post(item.Refresh);
            Transfers.Insert(0, item);
        });
    }

    void ITransferServerHandler.TextReceived(IncomingOffer offer, string text)
    {
        var o = offer.Offer;
        Dispatcher.UIThread.Post(async () =>
        {
            var s = new TransferSession(TransferDirection.Receive, o.SenderName.Length > 0 ? o.SenderName : offer.RemoteAddress, 0, 0)
            {
                IsText = true, PeerPlatform = o.Platform, PeerId = o.SenderId,
                Summary = SendContent.IsUrl(text) ? "Link: " + text.Trim() : "Text: " + Preview(text),
            };
            s.SetState(TransferState.Done);
            Transfers.Insert(0, new TransferItem(s, text));
            try { if (Ui is not null) await Ui.CopyToClipboardAsync(text); } catch { }
            Sounds.Play(Sounds.Done);
            Ui?.ShowReceivedText(s.PeerName, o.Platform, text);
        });
    }

    static string Preview(string t)
    {
        t = t.ReplaceLineEndings(" ").Trim();
        return t.Length > 60 ? t[..60] + "…" : t;
    }

    void ITransferServerHandler.TransferFinished(IncomingOffer offer, TransferSession session, IReadOnlyList<string>? saved,
        Exception? error)
    {
        Dispatcher.UIThread.Post(() =>
        {
            var item = Transfers.FirstOrDefault(t => t.Session == session);
            item?.Refresh();
            if (saved is null || item is null) return;
            Sounds.Play(Sounds.Done);
            if (ShowPopups) Ui?.ShowReceived(item);
        });
    }
}
