using Avalonia;
using Avalonia.Controls;
using Avalonia.Controls.Documents;
using Avalonia.Data;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Platform.Storage;
using Ferry.App.Services;
using Ferry.App.ViewModels;

namespace Ferry.App.Views;

static class Sections
{
    public static Border Card(params Control[] children)
    {
        var p = new StackPanel { Spacing = 8 };
        foreach (var c in children) p.Children.Add(c);
        var b = new Border { Padding = new Thickness(16, 14), Child = p };
        b.Classes.Add("card");
        return b;
    }

    public static Control Toggle(string label, string? caption, string path, bool enabled = true)
    {
        var sw = new ToggleSwitch { OnContent = "", OffContent = "", MinWidth = 0, IsEnabled = enabled, VerticalAlignment = VerticalAlignment.Center };
        sw[!ToggleSwitch.IsCheckedProperty] = new Binding(path, BindingMode.TwoWay);
        var text = new StackPanel { Spacing = 1, VerticalAlignment = VerticalAlignment.Center };
        text.Children.Add(Ui.Text(label, 14, FontWeight.Medium));
        if (caption is not null) text.Children.Add(Ui.Text(caption, 12, cls: "caption"));
        var g = new Grid { ColumnDefinitions = new ColumnDefinitions("*,Auto") };
        g.Children.Add(text);
        Grid.SetColumn(sw, 1);
        g.Children.Add(sw);
        return g;
    }

    public static Control Step(int n, string title, params Control[] body)
    {
        var num = new Border
        {
            Width = 28, Height = 28, CornerRadius = new CornerRadius(14), VerticalAlignment = VerticalAlignment.Top,
            Background = Application.Current!.FindResource("FerryAccentGradient") as IBrush,
            Child = new TextBlock { Text = n.ToString(), Foreground = Brushes.White, FontWeight = FontWeight.Bold, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center },
        };
        var p = new StackPanel { Spacing = 6 };
        p.Children.Add(Ui.Text(title, 15, FontWeight.SemiBold));
        foreach (var c in body) p.Children.Add(c);
        var g = new Grid { ColumnDefinitions = new ColumnDefinitions("Auto,*") };
        num.Margin = new Thickness(0, 0, 14, 0);
        g.Children.Add(num);
        Grid.SetColumn(p, 1);
        g.Children.Add(p);
        return g;
    }

    public static Button Link(string label, Action action)
    {
        var b = new Button { Content = label, HorizontalAlignment = HorizontalAlignment.Left };
        b.Click += (_, _) => action();
        return b;
    }

    public static Window Configure(Window w, string title, double width, double height)
    {
        w.Title = title;
        w.Width = width;
        w.Height = height;
        w.MinWidth = 380;
        w.MinHeight = 320;
        w.WindowStartupLocation = WindowStartupLocation.CenterScreen;
        try { w.Icon = new WindowIcon(Avalonia.Platform.AssetLoader.Open(new Uri("avares://Ferry/Assets/ferry.ico"))); } catch { }
        return w;
    }
}

/// <summary>Settings: name, download folder, trusted devices, sounds, popups, Start with Windows, Receiving.</summary>
public sealed class SettingsWindow : Window
{
    public SettingsWindow() : this(new AppModel(AppSettings.Ephemeral("Preview", Path.GetTempPath()), false)) { }

    public SettingsWindow(AppModel model)
    {
        DataContext = model;
        Sections.Configure(this, "Ferry Settings", 560, 680);

        var name = new TextBox { MaxLength = 63 };
        name[!TextBox.TextProperty] = new Binding(nameof(AppModel.DeviceName), BindingMode.TwoWay) { UpdateSourceTrigger = UpdateSourceTrigger.LostFocus };

        var folder = Ui.Text("", 13, wrap: true);
        folder[!TextBlock.TextProperty] = new Binding(nameof(AppModel.DownloadDirectory));
        var choose = Ui.Button("Choose…");
        choose.Click += async (_, _) =>
        {
            var dirs = await StorageProvider.OpenFolderPickerAsync(new FolderPickerOpenOptions { Title = "Save received files in…" });
            if (dirs.FirstOrDefault()?.TryGetLocalPath() is { } p) model.DownloadDirectory = p;
        };
        var open = Ui.Button("Open");
        open.Click += (_, _) => model.OpenDownloads();
        var reset = Ui.Button("Reset");
        reset.Click += (_, _) => model.ResetDownloadDirectory();
        var folderButtons = new WrapPanel { Children = { choose, open, reset } };
        foreach (var b in folderButtons.Children) b.Margin = new Thickness(0, 0, 8, 0);

        var trustedList = new ItemsControl { ItemsSource = model.TrustedDevices };
        trustedList.ItemTemplate = new Avalonia.Controls.Templates.FuncDataTemplate<TrustedDevice>((t, _) =>
        {
            var remove = Ui.Button("Remove");
            remove.MinWidth = 0;
            remove.Click += (_, _) => model.Untrust(t);
            var g = new Grid { ColumnDefinitions = new ColumnDefinitions("Auto,*,Auto"), Margin = new Thickness(0, 3) };
            var badge = new Border
            {
                Width = 28, Height = 28, CornerRadius = new CornerRadius(14), Background = Converters.PlatformBrushFor(t?.Platform),
                Child = new PathIcon { Data = Converters.Icon(Converters.PlatformKey(t?.Platform)), Width = 14, Height = 14, Foreground = Brushes.White },
                Margin = new Thickness(0, 0, 10, 0),
            };
            g.Children.Add(badge);
            var n = Ui.Text(t?.Name ?? "", 14, wrap: false);
            n.VerticalAlignment = VerticalAlignment.Center;
            n.TextTrimming = TextTrimming.CharacterEllipsis;
            Grid.SetColumn(n, 1);
            g.Children.Add(n);
            Grid.SetColumn(remove, 2);
            g.Children.Add(remove);
            return g;
        });
        var noTrusted = Ui.Text("No trusted devices yet. Tick “Always accept from this device” when you accept a transfer.", 12, cls: "caption");
        noTrusted.IsVisible = model.TrustedDevices.Count == 0;
        model.TrustedDevices.CollectionChanged += (_, _) => noTrusted.IsVisible = model.TrustedDevices.Count == 0;

        var info = Ui.Text($"Ferry {model.Version} · protocol v1.1 · id {model.DeviceId[..8]}…", 12, cls: "caption");
        info.HorizontalAlignment = HorizontalAlignment.Center;

        Content = new ScrollViewer
        {
            Content = new StackPanel
            {
                Margin = new Thickness(18), Spacing = 12,
                Children =
                {
                    Ui.Text("Settings", 20, FontWeight.SemiBold),
                    Sections.Card(Ui.Text("Device name", 14, FontWeight.Medium), name,
                        Ui.Text("This is how your phone and other computers see this PC.", 12, cls: "caption")),
                    Sections.Card(Sections.Toggle("Receiving", "Let nearby devices see this PC and send to it.", nameof(AppModel.Receiving))),
                    Sections.Card(Ui.Text("Save received files in", 14, FontWeight.Medium), folder, folderButtons),
                    Sections.Card(
                        Sections.Toggle("Play sounds", "When something arrives or a transfer finishes.", nameof(AppModel.PlaySounds)),
                        Sections.Toggle("Show popups", "A popup in the corner when files or text arrive.", nameof(AppModel.ShowPopups)),
                        Sections.Toggle("Start with Windows", model.StartWithWindowsSupported
                                ? "Run Ferry in the tray when you sign in, so you can always receive."
                                : "Only available on Windows.",
                            nameof(AppModel.StartWithWindows), model.StartWithWindowsSupported)),
                    Sections.Card(Ui.Text("Trusted devices", 14, FontWeight.Medium),
                        Ui.Text("Files from these devices are accepted without asking.", 12, cls: "caption"), trustedList, noTrusted),
                    info,
                },
            },
        };
    }
}

/// <summary>First-launch Setup Guide.</summary>
public sealed class SetupGuideWindow : Window
{
    public SetupGuideWindow() : this(new AppModel(AppSettings.Ephemeral("Preview", Path.GetTempPath()), false)) { }

    public SetupGuideWindow(AppModel model)
    {
        DataContext = model;
        Sections.Configure(this, "Welcome to Ferry", 560, 700);
        var name = new TextBox { MaxLength = 63 };
        name[!TextBox.TextProperty] = new Binding(nameof(AppModel.DeviceName), BindingMode.TwoWay) { UpdateSourceTrigger = UpdateSourceTrigger.LostFocus };
        var done = Ui.Button("Done", accent: true, isDefault: true);
        done.Click += (_, _) => Close();
        Closed += (_, _) => model.MarkSetupDone();

        var header = new Grid { ColumnDefinitions = new ColumnDefinitions("Auto,*") };
        header.Children.Add(new Image { Source = new Avalonia.Media.Imaging.Bitmap(Avalonia.Platform.AssetLoader.Open(new Uri("avares://Ferry/Assets/ferry.png"))), Width = 56, Height = 56, Margin = new Thickness(0, 0, 14, 0) });
        var ht = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Spacing = 2 };
        ht.Children.Add(Ui.Text("Welcome to Ferry", 22, FontWeight.SemiBold));
        ht.Children.Add(Ui.Text("Send files between this PC, your phone and your Mac — like AirDrop.", 13, cls: "subtle"));
        Grid.SetColumn(ht, 1);
        header.Children.Add(ht);

        Content = new ScrollViewer
        {
            Content = new StackPanel
            {
                Margin = new Thickness(22, 20), Spacing = 18,
                Children =
                {
                    header,
                    Sections.Step(1, "Name this PC", name, Ui.Text("This is how your phone sees this PC.", 12, cls: "caption")),
                    Sections.Step(2, "Allow Ferry through Windows Firewall",
                        Ui.Text("The Ferry installer already added a firewall rule, so phones and Macs can connect even on networks Windows calls “Public”. " +
                                "If Windows still asks whether Ferry may communicate on networks, tick both Private and Public networks and click Allow — " +
                                "otherwise other devices can't send to this PC (sending from this PC still works).", 13),
                        Sections.Link("Open Firewall settings…", PlatformServices.OpenFirewallSettings)),
                    Sections.Step(3, "Received files",
                        Ui.Text("Files you receive are saved in Downloads\\Ferry. You can change this in Settings.", 13),
                        Sections.Link("Show folder", model.OpenDownloads)),
                    Sections.Step(4, "Get Ferry on your other devices",
                        Ui.Text("Your phone or Mac needs Ferry too, on the same Wi-Fi or hotspot as this PC. No internet is needed: " +
                                "one device can turn on a hotspot and the other joins it.", 13),
                        Sections.Link("How to install it on a phone or Mac…", () => UiHost.Instance?.ShowShareFerry())),
                    Ui.Buttons(done),
                },
            },
        };
    }
}

/// <summary>Help → Share Ferry with a Friend.</summary>
public sealed class ShareWindow : Window
{
    public ShareWindow() : this(null) { }

    public ShareWindow(AppModel? model)
    {
        Sections.Configure(this, "Share Ferry with a Friend", 580, 690);
        Control Platform(string platform, string title, string intro, IEnumerable<string> steps, Control? action)
        {
            var badge = new Border
            {
                Width = 36, Height = 36, CornerRadius = new CornerRadius(18), Background = Converters.PlatformBrushFor(platform),
                Child = new PathIcon { Data = Converters.Icon(Converters.PlatformKey(platform)), Width = 18, Height = 18, Foreground = Brushes.White },
                Margin = new Thickness(0, 0, 12, 0), VerticalAlignment = VerticalAlignment.Top,
            };
            var p = new StackPanel { Spacing = 6 };
            p.Children.Add(Ui.Text(title, 15, FontWeight.SemiBold));
            p.Children.Add(Ui.Text(intro, 13, cls: "subtle"));
            int i = 1;
            foreach (var s in steps)
            {
                var tb = new TextBlock { TextWrapping = TextWrapping.Wrap, FontSize = 13 };
                tb.Inlines!.Add(new Run($"{i++}.  ") { FontWeight = FontWeight.SemiBold });
                // **bold** segments
                var parts = s.Split("**");
                for (int k = 0; k < parts.Length; k++)
                    tb.Inlines.Add(new Run(parts[k]) { FontWeight = k % 2 == 1 ? FontWeight.SemiBold : FontWeight.Normal });
                p.Children.Add(tb);
            }
            if (action is not null) p.Children.Add(action);
            var g = new Grid { ColumnDefinitions = new ColumnDefinitions("Auto,*") };
            g.Children.Add(badge);
            Grid.SetColumn(p, 1);
            g.Children.Add(p);
            return Sections.Card(g);
        }

        Control? SendButton(string label, string? path)
        {
            if (path is null || model is null) return null;
            return Sections.Link(label, () => UiHost.Instance?.ShowChooser(SendContent.FromFiles([path])));
        }

        var winInstaller = PlatformServices.BundledFile("Ferry-1.1-windows-setup.exe") ?? (OperatingSystem.IsWindows() ? Environment.ProcessPath : null);
        var dmg = PlatformServices.BundledFile("Ferry-1.1.dmg", "Ferry.dmg");
        var apk = PlatformServices.BundledFile("Ferry.apk", "app-release.apk");
        var close = Ui.Button("Close", isDefault: true);
        close.Click += (_, _) => Close();

        Content = new ScrollViewer
        {
            Content = new StackPanel
            {
                Margin = new Thickness(20), Spacing = 12,
                Children =
                {
                    Ui.Text("Share Ferry with a Friend", 20, FontWeight.SemiBold),
                    Ui.Text("Ferry isn't from an app store, so each system asks once before the first launch. Here's what to click.", 13, cls: "subtle"),
                    Platform("windows", "Windows", "Run the Ferry installer (Ferry-1.1-windows-setup.exe).",
                    [
                        "If you see **“Windows protected your PC”** (SmartScreen), click **More info**, then **Run anyway**.",
                        "Click **Yes** when Windows asks to allow changes — the installer adds a firewall rule so phones can send to the PC.",
                        "Open Ferry from the Start menu. It keeps running in the tray (by the clock).",
                    ], SendButton("Send Ferry for Windows to a nearby PC…", winInstaller)),
                    Platform("mac", "Mac", "Open Ferry-1.1.dmg and drag Ferry into Applications.",
                    [
                        "In Applications, **right-click Ferry → Open**, then click **Open** again.",
                        "macOS 15 or later: if it is still blocked, open **System Settings → Privacy & Security**, scroll down and click **Open Anyway**.",
                        "Click **Allow** when macOS asks about finding devices on your local network.",
                    ], SendButton("Send the Mac app to a nearby device…", dmg)),
                    Platform("android", "Android", "Copy Ferry.apk to the phone (or send it with Ferry) and tap it.",
                    [
                        "Android asks to allow **“Install unknown apps”** for the app you opened it from (Files, Chrome…): turn it on and go back.",
                        "Tap **Install**. If Play Protect warns about an unknown app, tap **More details → Install anyway**.",
                        "Open Ferry and allow notifications and nearby devices when asked.",
                    ], SendButton("Send the Android app to a nearby device…", apk)),
                    Ui.Text("All devices must be on the same Wi-Fi, or one device on the other's hotspot. Internet isn't needed.", 12, cls: "caption"),
                    Ui.Buttons(close),
                },
            },
        };
    }
}
