using Avalonia.Controls;
using Avalonia.Interactivity;
using Ferry.App.Services;
using Ferry.App.ViewModels;
using Ferry.Core;

namespace Ferry.App.Views;

/// <summary>File-first flow: the content is chosen, now pick one or more devices.</summary>
public partial class DeviceChooserWindow : Window
{
    AppModel Model => (AppModel)DataContext!;
    public SendContent Payload { get; private set; }

    public DeviceChooserWindow() : this(new AppModel(AppSettings.Ephemeral("Preview", Path.GetTempPath()), false),
        SendContent.FromText("preview")) { }

    public DeviceChooserWindow(AppModel model, SendContent content)
    {
        DataContext = model;
        Payload = content;
        InitializeComponent();
        DeviceList.SelectionChanged += (_, _) => UpdateSendButton();
        SetContent(content);
    }

    /// <summary>More files arrived (e.g. Explorer multi-select launching one process per file): merge them.</summary>
    public void SetContent(SendContent content)
    {
        Payload = content;
        Heading.Text = $"Send {content.Summary} to…";
        ContentIcon.Data = Converters.Icon(content.IsText ? "IconText" : "IconFile");
        if (content.IsText)
            SubHeading.Text = content.Text!.Length > 80 ? content.Text[..80] + "…" : content.Text.ReplaceLineEndings(" ");
        else
        {
            SubHeading.Text = "Choose one or more devices";
            var files = content.Files!;
            _ = Task.Run(() =>
            {
                long size = 0;
                int count = 0;
                try
                {
                    foreach (var f in files)
                    {
                        if (File.Exists(f)) { size += new FileInfo(f).Length; count++; }
                        else if (Directory.Exists(f))
                            foreach (var x in Directory.EnumerateFiles(f, "*", new EnumerationOptions { RecurseSubdirectories = true, IgnoreInaccessible = true }).Take(100_000))
                            {
                                size += new FileInfo(x).Length;
                                count++;
                            }
                    }
                }
                catch { }
                return (count, size);
            }).ContinueWith(t =>
            {
                if (Payload.Files != files) return;
                var (count, size) = t.Result;
                SubHeading.Text = $"{count} file{(count == 1 ? "" : "s")} · {Fmt.Bytes(size)} · choose one or more devices";
            }, TaskScheduler.FromCurrentSynchronizationContext());
        }
    }

    public void SelectDevice(DeviceItem d) => DeviceList.SelectedItems?.Add(d);

    void UpdateSendButton()
    {
        int n = DeviceList.SelectedItems?.Count ?? 0;
        SendButton.IsEnabled = n > 0;
        SendButton.Content = n > 1 ? $"Send to {n} devices" : "Send";
    }

    void OnRefresh(object? sender, RoutedEventArgs e) => Model.Refresh();

    async void OnAddDevice(object? sender, RoutedEventArgs e)
    {
        var r = await new AddDeviceDialog(Model.LocalAddresses).ShowDialog<(string Host, int Port)?>(this);
        if (r is { } hp)
        {
            Model.AddManualDevice(hp.Host, hp.Port);
            var d = Model.Devices.FirstOrDefault(x => x.Host == hp.Host && x.Port == hp.Port);
            if (d is not null) SelectDevice(d);
        }
    }

    void OnCancel(object? sender, RoutedEventArgs e) => Close();

    async void OnSend(object? sender, RoutedEventArgs e)
    {
        var targets = DeviceList.SelectedItems?.OfType<DeviceItem>().ToList() ?? [];
        if (targets.Count == 0) return;
        Close();
        UiHost.Instance?.ShowMain();
        await Model.SendAsync(targets, Payload);
    }
}
