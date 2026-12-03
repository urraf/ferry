using Avalonia;
using Avalonia.Controls;
using Avalonia.Controls.ApplicationLifetimes;
using Avalonia.Threading;
using Ferry.App.Services;
using Ferry.App.ViewModels;
using Ferry.App.Views;
using Ferry.Core;

namespace Ferry.App;

/// <summary>Owns the windows, popups and the tray icon; implements the model's UI callbacks.</summary>
public sealed class UiHost : IUiHost
{
    public static UiHost? Instance { get; set; }

    readonly AppModel _model;
    readonly IClassicDesktopStyleApplicationLifetime? _life;
    public MainWindow Main { get; }
    TrayIcon? _tray;
    NativeMenu? _devicesMenu;
    NativeMenuItem? _receivingItem;
    DeviceChooserWindow? _chooser;
    SettingsWindow? _settings;
    SetupGuideWindow? _setup;
    ShareWindow? _share;
    readonly List<string> _pendingFiles = [];
    DispatcherTimer? _batch;

    public UiHost(AppModel model, MainWindow main, IClassicDesktopStyleApplicationLifetime? life)
    {
        _model = model;
        Main = main;
        _life = life;
    }

    // ------------------------------------------------------------ windows

    public void ShowMain()
    {
        if (!Main.IsVisible) Main.Show();
        if (Main.WindowState == WindowState.Minimized) Main.WindowState = WindowState.Normal;
        Main.Activate();
    }

    static T Present<T>(ref T? field, Func<T> make) where T : Window
    {
        if (field is { IsVisible: true })
        {
            if (field.WindowState == WindowState.Minimized) field.WindowState = WindowState.Normal;
            field.Activate();
            return field;
        }
        var w = make();
        field = w;
        w.Show();
        w.Activate();
        return w;
    }

    public void ShowChooser(SendContent content) => Present(ref _chooser, () => new DeviceChooserWindow(_model, content))
        .SetContent(content);

    public void ShowSettings() => Present(ref _settings, () => new SettingsWindow(_model));
    public void ShowSetupGuide() => Present(ref _setup, () => new SetupGuideWindow(_model));
    public void ShowShareFerry() => Present(ref _share, () => new ShareWindow(_model));

    public void OnMainHidden()
    {
        if (_model.Settings.TrayHintShown) return;
        _model.Settings.TrayHintShown = true;
        _model.Settings.Save();
        new NoticePopup("Ferry is still running",
            "It keeps receiving in the background. Find it in the tray by the clock; right-click it to quit.").ShowToast();
    }

    public void Quit()
    {
        Main.AllowClose = true;
        _model.Shutdown();
        try { _tray?.Dispose(); } catch { }
        if (_life is not null) _life.Shutdown();
        else Environment.Exit(0);
    }

    // ------------------------------------------------------------ IUiHost

    public Task<(bool Accept, bool Trust)> AskIncomingAsync(IncomingOffer offer, CancellationToken withdrawn)
    {
        Sounds.Play(Sounds.Incoming);
        var p = new IncomingPopup(offer, withdrawn);
        p.ShowToast();
        return p.Result;
    }

    public void ShowReceived(TransferItem item) => ReceivedPopup.ForTransfer(item).ShowToast();

    public void ShowReceivedText(string from, string platform, string text)
    {
        if (!_model.ShowPopups) return;
        new ReceivedPopup(from, platform, text, () => CopyToClipboardAsync(text)).ShowToast();
    }

    public async Task CopyToClipboardAsync(string text)
    {
        var cb = Main.Clipboard;
        if (cb is not null) await cb.SetTextAsync(text);
    }

    // ------------------------------------------------------------ command line / IPC

    /// <summary>"--send a b c" (from Send to / the context menu, possibly one process per file) or a plain launch.</summary>
    public void HandleArgs(string[] args)
    {
        var files = new List<string>();
        bool send = false;
        foreach (var a in args)
        {
            if (a == "--send") { send = true; continue; }
            if (a.StartsWith("--", StringComparison.Ordinal)) continue;
            if (File.Exists(a) || Directory.Exists(a)) files.Add(Path.GetFullPath(a));
        }
        if (files.Count == 0)
        {
            if (!args.Contains("--background")) ShowMain();
            return;
        }
        _ = send;
        // Batch: Explorer starts one process per selected item for a "%1" verb.
        foreach (var f in files) if (!_pendingFiles.Contains(f)) _pendingFiles.Add(f);
        _batch ??= new DispatcherTimer(TimeSpan.FromMilliseconds(700), DispatcherPriority.Normal, (_, _) => FlushBatch());
        _batch.Stop();
        _batch.Start();
    }

    void FlushBatch()
    {
        _batch?.Stop();
        if (_pendingFiles.Count == 0) return;
        var files = _pendingFiles.ToList();
        _pendingFiles.Clear();
        if (_chooser is { IsVisible: true } c && !c.Payload.IsText)
            files = c.Payload.Files!.Concat(files).Distinct().ToList();
        ShowChooser(SendContent.FromFiles(files));
    }

    // ------------------------------------------------------------ tray

    public void CreateTray()
    {
        try
        {
            using var s = Avalonia.Platform.AssetLoader.Open(new Uri(OperatingSystem.IsWindows()
                ? "avares://Ferry/Assets/ferry.ico" : "avares://Ferry/Assets/tray.png"));
            var menu = new NativeMenu();
            _devicesMenu = new NativeMenu();
            menu.Items.Add(new NativeMenuItem("Nearby devices") { Menu = _devicesMenu });
            var sendFiles = new NativeMenuItem("Send Files…");
            sendFiles.Click += async (_, _) =>
            {
                ShowMain();
                var files = await MainWindow.PickFilesAsync(Main, folder: false);
                if (files is not null) ShowChooser(SendContent.FromFiles(files));
            };
            menu.Items.Add(sendFiles);
            _receivingItem = new NativeMenuItem("Receiving") { ToggleType = NativeMenuItemToggleType.CheckBox, IsChecked = _model.Receiving };
            _receivingItem.Click += (_, _) => _model.Receiving = !_model.Receiving;
            menu.Items.Add(_receivingItem);
            menu.Items.Add(new NativeMenuItemSeparator());
            var open = new NativeMenuItem("Open Ferry");
            open.Click += (_, _) => ShowMain();
            menu.Items.Add(open);
            var downloads = new NativeMenuItem(OperatingSystem.IsWindows() ? "Open Downloads\\Ferry" : "Open Received Files");
            downloads.Click += (_, _) => _model.OpenDownloads();
            menu.Items.Add(downloads);
            menu.Items.Add(new NativeMenuItemSeparator());
            var quit = new NativeMenuItem("Quit Ferry");
            quit.Click += (_, _) => Quit();
            menu.Items.Add(quit);

            _tray = new TrayIcon { Icon = new WindowIcon(s), ToolTipText = "Ferry", Menu = menu, IsVisible = true };
            _tray.Clicked += (_, _) => ShowMain();
            TrayIcon.SetIcons(Application.Current!, [_tray]);
            _model.Devices.CollectionChanged += (_, _) => UpdateTrayDevices();
            _model.PropertyChanged += (_, e) =>
            {
                if (e.PropertyName == nameof(AppModel.Receiving) && _receivingItem is not null) _receivingItem.IsChecked = _model.Receiving;
                if (e.PropertyName == nameof(AppModel.StatusText) && _tray is not null) _tray.ToolTipText = "Ferry — " + _model.StatusText;
            };
            UpdateTrayDevices();
        }
        catch (Exception e)
        {
            Console.Error.WriteLine($"tray icon unavailable: {e.Message}");
        }
    }

    void UpdateTrayDevices()
    {
        if (_devicesMenu is null) return;
        _devicesMenu.Items.Clear();
        if (_model.Devices.Count == 0)
        {
            _devicesMenu.Items.Add(new NativeMenuItem("Looking for devices…") { IsEnabled = false });
        }
        foreach (var d in _model.Devices)
        {
            var dev = d;
            var item = new NativeMenuItem($"Send to {dev.Name}…");
            item.Click += async (_, _) =>
            {
                ShowMain();
                var files = await MainWindow.PickFilesAsync(Main, folder: false);
                if (files is not null) await _model.SendAsync([dev], SendContent.FromFiles(files));
            };
            _devicesMenu.Items.Add(item);
        }
        _devicesMenu.Items.Add(new NativeMenuItemSeparator());
        var refresh = new NativeMenuItem("Refresh");
        refresh.Click += (_, _) => _model.Refresh();
        _devicesMenu.Items.Add(refresh);
    }
}

/// <summary>A small informational toast.</summary>
public sealed class NoticePopup : ToastWindow
{
    public NoticePopup() : this("Ferry is still running", "It keeps receiving in the background.") { }

    public NoticePopup(string title, string message) : base(title)
    {
        Body.Children.Add(Ui.Text(title, 15, Avalonia.Media.FontWeight.SemiBold));
        Body.Children.Add(Ui.Text(message, 13, cls: "subtle"));
        var t = new DispatcherTimer { Interval = TimeSpan.FromSeconds(8) };
        t.Tick += (_, _) => { t.Stop(); Close(); };
        Opened += (_, _) => t.Start();
    }
}
