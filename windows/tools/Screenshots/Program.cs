// Renders every Ferry window/popup with Avalonia.Headless (Skia) to PNG files.
// Usage: Screenshots OUTPUT_DIR
using Avalonia;
using Avalonia.Controls;
using Avalonia.Headless;
using Avalonia.Media;
using Avalonia.Styling;
using Avalonia.Threading;
using Ferry.App;
using Ferry.App.Services;
using Ferry.App.ViewModels;
using Ferry.App.Views;
using Ferry.Core;

var outDir = args.Length > 0 ? args[0] : "screenshots";
Directory.CreateDirectory(outDir);

AppBuilder.Configure<App>()
    .UseSkia()
    .UseHeadless(new AvaloniaHeadlessPlatformOptions { UseHeadlessDrawing = false })
    .WithInterFont()
    .With(new FontManagerOptions { DefaultFamilyName = "fonts:Inter#Inter" })
    .SetupWithoutStarting();

int shots = 0;

void Pump()
{
    for (int i = 0; i < 5; i++)
    {
        Dispatcher.UIThread.RunJobs();
        AvaloniaHeadlessPlatform.ForceRenderTimerTick();
    }
}

void Capture(Window w, string name, double width, double? height = null)
{
    w.Width = width;
    if (height is { } h) w.Height = h;
    w.Show();
    Pump();
    if (w is ToastWindow) { w.Opacity = 1; }
    if (w is MainWindow mw) mw.ApplyLayout(width);
    Pump();
    var frame = w.CaptureRenderedFrame();
    if (frame is null) { Console.Error.WriteLine($"no frame for {name}"); return; }
    var path = Path.Combine(outDir, name + ".png");
    frame.Save(path);
    Console.WriteLine($"wrote {path} ({frame.PixelSize.Width}x{frame.PixelSize.Height})");
    shots++;
    w.Close();
    Pump();
}

AppModel Model(bool devices = true, bool transfers = true, bool network = true)
{
    var settings = AppSettings.Ephemeral("Farhan's Desktop PC", @"C:\Users\Farhan\Downloads\Ferry");
    settings.Trusted.Add(new TrustedDevice { Id = "1", Name = "Pixel 9", Platform = "android" });
    settings.Trusted.Add(new TrustedDevice { Id = "2", Name = "Farhan's MacBook Air", Platform = "mac" });
    var m = new AppModel(settings, live: false);
    m.ListenPort = 47000;
    m.NetworkAvailable = network;
    m.LocalAddresses = network ? "192.168.1.42 (Wi-Fi)  ·  192.168.137.1 (Hotspot)" : "no local network";
    if (devices)
        m.SetDemoDevices(
        [
            new DeviceItem { Id = "a", Name = "Pixel 9", Platform = "android", Host = "192.168.1.23", Port = 47000 },
            new DeviceItem { Id = "b", Name = "Farhan's MacBook Air", Platform = "mac", Host = "192.168.1.12", Port = 47000 },
            new DeviceItem { Id = "c", Name = "OFFICE-PC", Platform = "windows", Host = "192.168.1.30", Port = 47000 },
            new DeviceItem { Id = "d", Name = "raspberrypi (ferry.py)", Platform = "cli", Host = "192.168.1.50", Port = 47000 },
            new DeviceItem { Id = "e", Name = "Living Room Media Box With A Rather Long Name", Platform = "tv", Host = "192.168.1.61", Port = 47000 },
            new DeviceItem { Name = "192.168.1.77", Host = "192.168.1.77", Port = 47000, IsManual = true },
        ]);
    if (transfers)
    {
        var s1 = new TransferSession(TransferDirection.Send, "Pixel 9", 3, 412_000_000) { Summary = "Holiday videos (3 files)", PeerPlatform = "android" };
        s1.SetState(TransferState.Transferring);
        s1.AddBytes(251_000_000);
        var t1 = new TransferItem(s1);
        t1.SpeedText = "38.4 MB/s · 4 s left";
        var s2 = new TransferSession(TransferDirection.Receive, "Farhan's MacBook Air", 1, 52_011) { Summary = "Boarding pass.pdf", PeerPlatform = "mac", SavedItems = [@"C:\Users\Farhan\Downloads\Ferry\Boarding pass.pdf"] };
        s2.SetState(TransferState.Done);
        var s3 = new TransferSession(TransferDirection.Send, "OFFICE-PC", 1, 2_400_000_000) { Summary = "\u201CVM image.vhdx\u201D", PeerPlatform = "windows", ResumeHandler = () => { } };
        s3.SetState(TransferState.Transferring);
        s3.AddBytes(1_130_000_000);
        s3.SetState(TransferState.Paused, error: "network error");
        var s4 = new TransferSession(TransferDirection.Send, "raspberrypi (ferry.py)", 12, 88_000_000) { Summary = "12 files", PeerPlatform = "cli" };
        s4.SetState(TransferState.WaitingForAcceptance);
        m.Transfers.Add(t1);
        m.Transfers.Add(new TransferItem(s4));
        m.Transfers.Add(new TransferItem(s3));
        m.Transfers.Add(new TransferItem(s2));
    }
    return m;
}

void Theme(ThemeVariant v) { Application.Current!.RequestedThemeVariant = v; Pump(); }

Dispatcher.UIThread.Invoke(() =>
{
    Theme(ThemeVariant.Light);
    Capture(new MainWindow(Model()), "main-medium", 780, 640);
    Capture(new MainWindow(Model()), "main-small", 420, 560);
    Capture(new MainWindow(Model()), "main-large", 1280, 820);
    Capture(new MainWindow(Model(devices: false, transfers: false, network: false)), "main-network-banner", 780, 560);
    var hint = Model(devices: false, transfers: false);
    hint.ShowNoPeerHint = true;
    Capture(new MainWindow(hint), "main-no-peers-hint", 640, 560);
    Capture(new MainWindow(Model(devices: false, transfers: false, network: false)), "main-network-banner-small", 420, 560);

    var chooserModel = Model(transfers: false);
    var files = new[] { Path.GetTempFileName(), Path.GetTempFileName(), Path.GetTempFileName() };
    var chooser = new DeviceChooserWindow(chooserModel, SendContent.FromFiles(files));
    chooser.SelectDevice(chooserModel.Devices[0]);
    chooser.SelectDevice(chooserModel.Devices[1]);
    Capture(chooser, "device-chooser", 560, 480);
    foreach (var f in files) File.Delete(f);

    Capture(new IncomingPopup(IncomingPopup.DemoOffer(), CancellationToken.None), "popup-incoming", 376);
    var textOffer = new IncomingOffer { RemoteAddress = "192.168.1.12", Offer = new Offer { SenderId = "x", SenderName = "Farhan's MacBook Air", Platform = "mac", Text = "https://github.com/avaloniaui/avalonia/releases" } };
    Capture(new IncomingPopup(textOffer, CancellationToken.None), "popup-incoming-link", 376);
    Capture(new ReceivedPopup("Pixel 9", "android", ["IMG_20261201_183012.jpg", "VID_20261201_190455.mp4", "Boarding pass.pdf", "notes.txt"], 4, 251_711_787, null, () => { }), "popup-received", 376);
    Capture(new ReceivedPopup("Pixel 9", "android", ["Boarding pass.pdf"], 1, 52_011, () => { }, () => { }), "popup-received-single", 376);
    Capture(new ReceivedPopup("Farhan's MacBook Air", "mac", "https://example.com/shared/link?id=42", () => Task.CompletedTask), "popup-received-link", 376);
    Capture(new NoticePopup("Ferry is still running", "It keeps receiving in the background. Find it in the tray by the clock; right-click it to quit."), "popup-tray-notice", 376);

    Capture(new SettingsWindow(Model()), "settings", 560, 760);
    Capture(new SetupGuideWindow(Model()), "setup-guide", 560, 720);
    Capture(new ShareWindow(Model()), "share-with-friend", 580, 780);
    Capture(new AddDeviceDialog("192.168.1.42 (Wi-Fi)  ·  192.168.137.1 (Hotspot)"), "dialog-add-by-ip", 420);
    Capture(new SendTextDialog("Pixel 9"), "dialog-send-text", 460);

    Theme(ThemeVariant.Dark);
    Capture(new MainWindow(Model()), "main-medium-dark", 780, 640);
    Capture(new IncomingPopup(IncomingPopup.DemoOffer(), CancellationToken.None), "popup-incoming-dark", 376);
    Capture(new MainWindow(Model(devices: false, transfers: false, network: false)), "main-network-banner-dark", 780, 560);
});
Console.WriteLine($"{shots} screenshots");
return 0;
