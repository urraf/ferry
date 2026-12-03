using Avalonia;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Threading;
using Ferry.App.Services;
using Ferry.App.ViewModels;
using Ferry.Core;

namespace Ferry.App.Views;

/// <summary>
/// A Windows-toast-like popup: bottom-right of the work area (above the taskbar), topmost, not
/// activated (does not steal focus), slides in; several stack upwards.
/// </summary>
public class ToastWindow : Window
{
    static readonly List<ToastWindow> OpenToasts = [];
    const double Gap = 12;
    DispatcherTimer? _anim;
    PixelPoint _target;

    protected readonly StackPanel Body = new() { Spacing = 10 };

    public ToastWindow(string title)
    {
        Title = title;
        SystemDecorations = SystemDecorations.None;
        Topmost = true;
        ShowInTaskbar = false;
        ShowActivated = false;
        CanResize = false;
        SizeToContent = SizeToContent.Height;
        Width = 376;
        try { Icon = new WindowIcon(Avalonia.Platform.AssetLoader.Open(new Uri("avares://Ferry/Assets/ferry.ico"))); } catch { }
        this[!BackgroundProperty] = this.GetResourceObservable("FerryPopupBg").ToBinding();

        var close = new Button { Classes = { "icon" }, Padding = new Thickness(4), Content = new PathIcon { Data = Converters.Icon("IconClose"), Width = 12, Height = 12 } };
        close.Click += (_, _) => OnDismiss();
        var header = new Grid { ColumnDefinitions = new ColumnDefinitions("Auto,*,Auto") };
        header.Children.Add(new Image { Source = new Avalonia.Media.Imaging.Bitmap(Avalonia.Platform.AssetLoader.Open(new Uri("avares://Ferry/Assets/ferry.png"))), Width = 16, Height = 16, VerticalAlignment = VerticalAlignment.Center });
        var appName = Ui.Text("Ferry", 12, FontWeight.Normal, cls: "caption");
        appName.Margin = new Thickness(6, 0, 0, 0);
        appName.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(appName, 1);
        header.Children.Add(appName);
        Grid.SetColumn(close, 2);
        header.Children.Add(close);

        var outer = new Border
        {
            BorderThickness = new Thickness(1),
            Padding = new Thickness(14, 10, 14, 14),
            Child = new StackPanel { Spacing = 8, Children = { header, Body } },
        };
        outer[!Border.BorderBrushProperty] = this.GetResourceObservable("FerryPopupBorder").ToBinding();
        Content = outer;
        Opened += (_, _) => Dispatcher.UIThread.Post(PlaceAndSlide, DispatcherPriority.Loaded);
        Closed += (_, _) =>
        {
            OpenToasts.Remove(this);
            Restack();
        };
    }

    protected virtual void OnDismiss() => Close();

    public void ShowToast()
    {
        Opacity = 0;
        // Park it off-screen until it has measured itself.
        Position = new PixelPoint(-32000, -32000);
        Show();
    }

    (PixelRect WorkArea, double Scale) Area()
    {
        var screen = Screens.Primary ?? Screens.All.FirstOrDefault();
        return screen is null ? (new PixelRect(0, 0, 1920, 1040), 1.0) : (screen.WorkingArea, screen.Scaling);
    }

    PixelPoint TargetFor(int index)
    {
        var (wa, scale) = Area();
        double y = wa.Bottom - Gap * scale;
        for (int i = 0; i <= index && i < OpenToasts.Count; i++)
            y -= OpenToasts[i].Bounds.Height * scale + (i > 0 ? Gap * scale : 0);
        double x = wa.Right - (Width + Gap) * scale;
        return new PixelPoint((int)x, (int)y);
    }

    void PlaceAndSlide()
    {
        if (!OpenToasts.Contains(this)) OpenToasts.Add(this);
        _target = TargetFor(OpenToasts.IndexOf(this));
        var (_, scale) = Area();
        int startY = _target.Y + (int)(40 * scale);
        Position = new PixelPoint(_target.X, startY);
        var t0 = DateTime.UtcNow;
        _anim = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(15) };
        _anim.Tick += (_, _) =>
        {
            double p = Math.Min(1, (DateTime.UtcNow - t0).TotalMilliseconds / 220);
            double ease = 1 - Math.Pow(1 - p, 3);
            Position = new PixelPoint(_target.X, (int)(startY + (_target.Y - startY) * ease));
            Opacity = ease;
            if (p >= 1) _anim?.Stop();
        };
        _anim.Start();
    }

    static void Restack()
    {
        for (int i = 0; i < OpenToasts.Count; i++)
        {
            var t = OpenToasts[i];
            t._anim?.Stop();
            t._target = t.TargetFor(i);
            t.Position = t._target;
            t.Opacity = 1;
        }
    }

    protected static Border PlatformBadge(string platform, double size = 40) => new()
    {
        Width = size, Height = size, CornerRadius = new CornerRadius(size / 2),
        Background = Converters.PlatformBrushFor(platform), VerticalAlignment = VerticalAlignment.Top,
        Child = new PathIcon { Data = Converters.Icon(Converters.PlatformKey(platform)), Width = size * 0.48, Height = size * 0.48, Foreground = Brushes.White },
    };

    protected static Control Row(Control left, Control right)
    {
        var g = new Grid { ColumnDefinitions = new ColumnDefinitions("Auto,*") };
        left.Margin = new Thickness(0, 0, 12, 0);
        g.Children.Add(left);
        Grid.SetColumn(right, 1);
        g.Children.Add(right);
        return g;
    }

    protected static StackPanel FileList(IEnumerable<string> names, int total, int max = 3)
    {
        var p = new StackPanel { Spacing = 2, Margin = new Thickness(52, 0, 0, 0) };
        foreach (var n in names.Take(max))
        {
            var t = Ui.Text(n, 13, wrap: false);
            t.TextTrimming = TextTrimming.CharacterEllipsis;
            p.Children.Add(new StackPanel
            {
                Orientation = Orientation.Horizontal, Spacing = 6,
                Children = { new PathIcon { Data = Converters.Icon("IconFile"), Width = 12, Height = 12, Opacity = 0.6 }, t },
            });
        }
        if (total > max) p.Children.Add(Ui.Text($"and {total - max} more…", 12, cls: "caption"));
        return p;
    }
}

/// <summary>Incoming offer: sender, file count and size, names, Accept / Decline + "Always accept from this device".</summary>
public sealed class IncomingPopup : ToastWindow
{
    readonly TaskCompletionSource<(bool, bool)> _result = new();
    readonly CheckBox _always;
    public Task<(bool Accept, bool Trust)> Result => _result.Task;

    public IncomingPopup() : this(DemoOffer(), CancellationToken.None) { }

    public IncomingPopup(IncomingOffer io, CancellationToken withdrawn) : base("Incoming — Ferry")
    {
        var o = io.Offer;
        string what = o.IsText
            ? (SendContent.IsUrl(o.Text) ? "wants to send you a link" : "wants to send you text")
            : $"wants to send you {(o.Files.Count == 1 ? "a file" : $"{o.Files.Count} files")} · {Fmt.Bytes(o.TotalSize)}";
        var who = string.IsNullOrWhiteSpace(o.SenderName) ? io.RemoteAddress : o.SenderName;
        var title = new StackPanel
        {
            Spacing = 1,
            Children =
            {
                Ui.Text(who, 15, FontWeight.SemiBold),
                Ui.Text(what, 13, cls: "subtle"),
            },
        };
        Body.Children.Add(Row(PlatformBadge(o.Platform), title));
        if (o.IsText)
        {
            var preview = Ui.Text(o.Text ?? "", 13);
            preview.MaxLines = 4;
            preview.TextTrimming = TextTrimming.CharacterEllipsis;
            var box = new Border { CornerRadius = new CornerRadius(6), Padding = new Thickness(10, 8), Margin = new Thickness(52, 0, 0, 0), Child = preview };
            box[!Border.BackgroundProperty] = box.GetResourceObservable("FerryWindowBg").ToBinding();
            Body.Children.Add(box);
        }
        else
        {
            // Show top-level names: "Photos/IMG_1.jpg" from a folder share shows as "Photos (12 files)".
            var tops = o.Files.Select(f => Sanitizer.Components(f.Name)).GroupBy(p => p[0])
                .Select(g => g.Count() == 1 && g.First().Count == 1 ? g.Key : $"{g.Key}  ({g.Count()} files)").ToList();
            Body.Children.Add(FileList(tops, tops.Count));
        }
        _always = new CheckBox { Content = "Always accept from this device", Margin = new Thickness(52, 0, 0, 0), FontSize = 13 };
        Body.Children.Add(_always);
        var decline = Ui.Button("Decline");
        var accept = Ui.Button("Accept", accent: true);
        decline.Click += (_, _) => Finish(false);
        accept.Click += (_, _) => Finish(true);
        Body.Children.Add(Ui.Buttons(decline, accept));
        var reg = withdrawn.Register(() => Dispatcher.UIThread.Post(() =>
        {
            _result.TrySetResult((false, false));
            Close();
        }));
        Closed += (_, _) =>
        {
            reg.Dispose();
            _result.TrySetResult((false, false));
        };
    }

    void Finish(bool accept)
    {
        _result.TrySetResult((accept, accept && _always.IsChecked == true));
        Close();
    }

    protected override void OnDismiss() => Finish(false);

    public static IncomingOffer DemoOffer() => new()
    {
        RemoteAddress = "192.168.1.23",
        Offer = new Offer
        {
            SenderId = "demo", SenderName = "Pixel 9", Platform = "android",
            Files =
            [
                new("IMG_20261201_183012.jpg", 3_145_728, "image/jpeg"),
                new("VID_20261201_190455.mp4", 248_512_000, "video/mp4"),
                new("Boarding pass.pdf", 52_011, "application/pdf"),
                new("notes.txt", 2_048, "text/plain"),
            ],
            TotalSize = 3_145_728 + 248_512_000 + 52_011 + 2_048,
        },
    };
}

/// <summary>Received files (Open / Show in folder) or received text (copied; Open for a link).</summary>
public sealed class ReceivedPopup : ToastWindow
{
    DispatcherTimer? _autoClose;

    public ReceivedPopup() : this("Pixel 9", "android", ["IMG_20261201_183012.jpg", "VID_20261201_190455.mp4"], 2, 251_657_728, null, null) { }

    public static ReceivedPopup ForTransfer(TransferItem item)
    {
        var s = item.Session;
        var names = (s.TopLevelItems.Count > 0 ? s.TopLevelItems : s.SavedItems).Select(System.IO.Path.GetFileName).OfType<string>().ToList();
        var dir = s.SavedItems.Count > 0 ? System.IO.Path.GetDirectoryName(s.TopLevelItems.Count > 0 ? s.TopLevelItems[0] : s.SavedItems[0]) : null;
        return new ReceivedPopup(s.PeerName, s.PeerPlatform, names, s.SavedItems.Count, s.TotalBytes,
            item.CanOpen ? item.Open : null, item.ShowInFolder, ShortDir(dir));
    }

    static string ShortDir(string? dir)
    {
        if (string.IsNullOrEmpty(dir)) return "Downloads\\Ferry";
        var parts = dir.TrimEnd(System.IO.Path.DirectorySeparatorChar).Split(System.IO.Path.DirectorySeparatorChar);
        return string.Join(System.IO.Path.DirectorySeparatorChar, parts.TakeLast(2));
    }

    public ReceivedPopup(string from, string platform, IReadOnlyList<string> names, int count, long bytes, Action? open, Action? reveal,
        string where = "Downloads\\Ferry")
        : base("Received — Ferry")
    {
        var check = new Border
        {
            Width = 40, Height = 40, CornerRadius = new CornerRadius(20), VerticalAlignment = VerticalAlignment.Top,
            Background = new SolidColorBrush(Color.Parse("#1FA463")),
            Child = new PathIcon { Data = Converters.Icon("IconCheck"), Width = 20, Height = 20, Foreground = Brushes.White },
        };
        Body.Children.Add(Row(check, new StackPanel
        {
            Spacing = 1,
            Children =
            {
                Ui.Text($"Received {(count == 1 ? "a file" : $"{count} files")} from {from}", 15, FontWeight.SemiBold),
                Ui.Text($"{Fmt.Bytes(bytes)} · saved in {where}", 13, cls: "subtle"),
            },
        }));
        Body.Children.Add(FileList(names, names.Count));
        var buttons = new List<Control>();
        if (open is not null)
        {
            var b = Ui.Button("Open");
            b.Click += (_, _) => { open(); Close(); };
            buttons.Add(b);
        }
        var show = Ui.Button("Show in folder", accent: true);
        show.Click += (_, _) => { reveal?.Invoke(); Close(); };
        buttons.Add(show);
        Body.Children.Add(Ui.Buttons([.. buttons]));
        StartAutoClose();
    }

    /// <summary>Text / link variant.</summary>
    public ReceivedPopup(string from, string platform, string text, Func<Task> copy) : base("Text received — Ferry")
    {
        bool isUrl = SendContent.IsUrl(text);
        Body.Children.Add(Row(PlatformBadge(platform), new StackPanel
        {
            Spacing = 1,
            Children =
            {
                Ui.Text($"{(isUrl ? "Link" : "Text")} from {from}", 15, FontWeight.SemiBold),
                Ui.Text("Copied to clipboard", 13, cls: "subtle"),
            },
        }));
        var preview = Ui.Text(text, 13);
        preview.MaxLines = 5;
        preview.TextTrimming = TextTrimming.CharacterEllipsis;
        if (isUrl) preview.Foreground = new SolidColorBrush(Color.Parse("#3070F0"));
        var box = new Border { CornerRadius = new CornerRadius(6), Padding = new Thickness(10, 8), Margin = new Thickness(52, 0, 0, 0), Child = preview };
        box[!Border.BackgroundProperty] = box.GetResourceObservable("FerryWindowBg").ToBinding();
        Body.Children.Add(box);
        var copyB = Ui.Button("Copy");
        copyB.Click += async (_, _) => { await copy(); copyB.Content = "Copied"; };
        var buttons = new List<Control> { copyB };
        if (isUrl)
        {
            var openB = Ui.Button("Open", accent: true);
            openB.Click += (_, _) => { PlatformServices.OpenUrl(text.Trim()); Close(); };
            buttons.Add(openB);
        }
        Body.Children.Add(Ui.Buttons([.. buttons]));
        StartAutoClose();
    }

    void StartAutoClose()
    {
        var left = TimeSpan.FromSeconds(12);
        _autoClose = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(500) };
        _autoClose.Tick += (_, _) =>
        {
            if (IsPointerOver) return;
            left -= _autoClose.Interval;
            if (left <= TimeSpan.Zero) { _autoClose.Stop(); Close(); }
        };
        Opened += (_, _) => _autoClose.Start();
        Closed += (_, _) => _autoClose.Stop();
    }
}
