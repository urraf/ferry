using Avalonia;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;
using Ferry.Core;

namespace Ferry.App.Views;

static class Ui
{
    public static TextBlock Text(string s, double size = 14, FontWeight weight = FontWeight.Normal, bool wrap = true, string? cls = null)
    {
        var t = new TextBlock { Text = s, FontSize = size, FontWeight = weight, TextWrapping = wrap ? TextWrapping.Wrap : TextWrapping.NoWrap };
        if (cls is not null) t.Classes.Add(cls);
        return t;
    }

    public static Button Button(string label, bool accent = false, bool isDefault = false, bool isCancel = false)
    {
        var b = new Button { Content = label, MinWidth = 84, HorizontalContentAlignment = HorizontalAlignment.Center, IsDefault = isDefault, IsCancel = isCancel };
        if (accent) b.Classes.Add("accent");
        return b;
    }

    public static StackPanel Buttons(params Control[] buttons)
    {
        var p = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 6, 0, 0) };
        foreach (var b in buttons) p.Children.Add(b);
        return p;
    }

    public static void Dialog(Window w, string title, double width)
    {
        w.Title = title;
        w.Width = width;
        w.SizeToContent = SizeToContent.Height;
        w.CanResize = false;
        w.WindowStartupLocation = WindowStartupLocation.CenterOwner;
        w.ShowInTaskbar = false;
        try { w.Icon = new WindowIcon(Avalonia.Platform.AssetLoader.Open(new Uri("avares://Ferry/Assets/ferry.ico"))); } catch { }
    }
}

/// <summary>"Add Device by IP": returns (host, port) or null.</summary>
public sealed class AddDeviceDialog : Window
{
    public AddDeviceDialog() : this("") { }

    public AddDeviceDialog(string localAddresses)
    {
        Ui.Dialog(this, "Add Device by IP", 420);
        var box = new TextBox { Watermark = "192.168.1.20  or  192.168.1.20:47000" };
        var error = Ui.Text("", 12);
        error.Foreground = Brushes.IndianRed;
        error.IsVisible = false;
        var add = Ui.Button("Add", accent: true, isDefault: true);
        var cancel = Ui.Button("Cancel", isCancel: true);
        cancel.Click += (_, _) => Close(null);
        add.Click += (_, _) =>
        {
            if (NetInfo.TryParseHostPort(box.Text ?? "", FerryProtocol.TcpPort, out var host, out var port))
                Close(((string, int)?)(host, port));
            else
            {
                error.Text = "That doesn't look like an address. Use the IP shown in Ferry on the other device, e.g. 192.168.1.20.";
                error.IsVisible = true;
            }
        };
        Content = new StackPanel
        {
            Margin = new Thickness(20), Spacing = 10,
            Children =
            {
                Ui.Text("Add Device by IP", 17, FontWeight.SemiBold),
                Ui.Text("If a device doesn't appear automatically, enter the IP address shown in Ferry on that device.", 13, cls: "subtle"),
                box, error,
                Ui.Text("This PC: " + localAddresses, 12, cls: "caption"),
                Ui.Buttons(cancel, add),
            },
        };
        Opened += (_, _) => box.Focus();
    }
}

/// <summary>"Send Text or Link": returns the text or null.</summary>
public sealed class SendTextDialog : Window
{
    public SendTextDialog() : this(null) { }

    public SendTextDialog(string? deviceName)
    {
        Ui.Dialog(this, "Send Text or Link", 460);
        var box = new TextBox { AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, Height = 120, Watermark = "Type or paste text or a link…" };
        var send = Ui.Button("Send", accent: true);
        var cancel = Ui.Button("Cancel", isCancel: true);
        var paste = Ui.Button("Paste");
        paste.Click += async (_, _) =>
        {
            if (Clipboard is not null && await Avalonia.Input.Platform.ClipboardExtensions.TryGetTextAsync(Clipboard) is { } t) box.Text = t;
        };
        cancel.Click += (_, _) => Close(null);
        send.Click += (_, _) =>
        {
            if (!string.IsNullOrEmpty(box.Text)) Close(box.Text);
        };
        var buttons = Ui.Buttons(cancel, send);
        var row = new Grid { ColumnDefinitions = new ColumnDefinitions("Auto,*") };
        row.Children.Add(paste);
        Grid.SetColumn(buttons, 1);
        row.Children.Add(buttons);
        Content = new StackPanel
        {
            Margin = new Thickness(20), Spacing = 10,
            Children =
            {
                Ui.Text(deviceName is null ? "Send Text or Link" : $"Send Text or Link to {deviceName}", 17, FontWeight.SemiBold),
                box, row,
            },
        };
        Opened += (_, _) => box.Focus();
    }
}
