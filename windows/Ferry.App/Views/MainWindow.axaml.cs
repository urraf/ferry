using Avalonia;
using Avalonia.Controls;
using Avalonia.Controls.Primitives;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.Platform.Storage;
using Avalonia.VisualTree;
using Ferry.App.Services;
using Ferry.App.ViewModels;

namespace Ferry.App.Views;

public partial class MainWindow : Window
{
    AppModel Model => (AppModel)DataContext!;
    /// <summary>true while quitting: closing really closes instead of hiding to the tray.</summary>
    public bool AllowClose { get; set; }
    DeviceItem? _dropTarget;

    public MainWindow() : this(new AppModel(AppSettings.Ephemeral("Preview", Path.GetTempPath()), live: false)) { }

    public MainWindow(AppModel model)
    {
        DataContext = model;
        InitializeComponent();
        AddHandler(DragDrop.DragEnterEvent, OnDragOver);
        AddHandler(DragDrop.DragOverEvent, OnDragOver);
        AddHandler(DragDrop.DragLeaveEvent, OnDragLeave);
        AddHandler(DragDrop.DropEvent, OnDrop);
        SizeChanged += (_, e) => ApplyLayout(e.NewSize.Width);
        DeviceGrid.ContainerPrepared += (_, _) => ApplyLayout(Bounds.Width > 0 ? Bounds.Width : Width);
        Opened += (_, _) => ApplyLayout(Bounds.Width);
    }

    /// <summary>Responsive layout: grid columns follow the width; labels compact on narrow windows.</summary>
    public void ApplyLayout(double width)
    {
        if (double.IsNaN(width) || width <= 0) return;
        double usable = width - 32 + 10;
        int cols = Math.Clamp((int)(usable / 158), 1, 8);
        if (DeviceGrid.ItemsPanelRoot is UniformGrid g && g.Columns != cols) g.Columns = cols;
        bool compact = width < 640, tiny = width < 500;
        ReceivingLabel.IsVisible = !compact;
        SendLabel.Text = tiny ? "Send" : compact ? "Send…" : "Send Files…";
        RefreshLabel.IsVisible = !tiny;
        AddLabel.Text = tiny ? "IP" : "Add by IP";
        ReceivedLabel.IsVisible = !tiny;
    }

    protected override void OnClosing(WindowClosingEventArgs e)
    {
        if (!AllowClose && e.CloseReason is WindowCloseReason.WindowClosing or WindowCloseReason.Undefined)
        {
            // Keep running in the tray.
            e.Cancel = true;
            Hide();
            UiHost.Instance?.OnMainHidden();
        }
        base.OnClosing(e);
    }

    // ------------------------------------------------------------ pickers

    public static async Task<List<string>?> PickFilesAsync(TopLevel top, bool folder)
    {
        var sp = top.StorageProvider;
        List<string> paths = [];
        if (folder)
        {
            var dirs = await sp.OpenFolderPickerAsync(new FolderPickerOpenOptions { Title = "Choose folders to send", AllowMultiple = true });
            paths.AddRange(dirs.Select(d => d.TryGetLocalPath()).OfType<string>());
        }
        else
        {
            var files = await sp.OpenFilePickerAsync(new FilePickerOpenOptions { Title = "Choose files to send", AllowMultiple = true });
            paths.AddRange(files.Select(f => f.TryGetLocalPath()).OfType<string>());
        }
        return paths.Count > 0 ? paths : null;
    }

    async void OnSendFiles(object? sender, RoutedEventArgs e)
    {
        e.Handled = true;
        var files = await PickFilesAsync(this, folder: false);
        if (files is not null) UiHost.Instance?.ShowChooser(SendContent.FromFiles(files));
    }

    async void OnSendFolder(object? sender, RoutedEventArgs e)
    {
        var files = await PickFilesAsync(this, folder: true);
        if (files is not null) UiHost.Instance?.ShowChooser(SendContent.FromFiles(files));
    }

    async void OnSendText(object? sender, RoutedEventArgs e)
    {
        var text = await new SendTextDialog(null).ShowDialog<string?>(this);
        if (!string.IsNullOrEmpty(text)) UiHost.Instance?.ShowChooser(SendContent.FromText(text));
    }

    void OnSettings(object? sender, RoutedEventArgs e) => UiHost.Instance?.ShowSettings();
    void OnSetupGuide(object? sender, RoutedEventArgs e) => UiHost.Instance?.ShowSetupGuide();
    void OnShareFerry(object? sender, RoutedEventArgs e) => UiHost.Instance?.ShowShareFerry();
    void OnOpenDownloads(object? sender, RoutedEventArgs e) => Model.OpenDownloads();
    void OnQuit(object? sender, RoutedEventArgs e) => UiHost.Instance?.Quit();
    void OnOpenWifi(object? sender, RoutedEventArgs e) => PlatformServices.OpenWifiSettings();
    void OnOpenHotspot(object? sender, RoutedEventArgs e) => PlatformServices.OpenHotspotSettings();
    void OnRefresh(object? sender, RoutedEventArgs e) => Model.Refresh();
    void OnClearFinished(object? sender, RoutedEventArgs e) => Model.ClearFinished();

    async void OnAddDevice(object? sender, RoutedEventArgs e)
    {
        var r = await new AddDeviceDialog(Model.LocalAddresses).ShowDialog<(string Host, int Port)?>(this);
        if (r is { } hp) Model.AddManualDevice(hp.Host, hp.Port);
    }

    // ------------------------------------------------------------ device cards

    static DeviceItem? DeviceOf(object? sender) => (sender as StyledElement)?.DataContext as DeviceItem;

    async void OnCardClick(object? sender, RoutedEventArgs e)
    {
        if (DeviceOf(sender) is not { } d) return;
        var files = await PickFilesAsync(this, folder: false);
        if (files is not null) await Model.SendAsync([d], SendContent.FromFiles(files));
    }

    async void OnCardSendFiles(object? sender, RoutedEventArgs e)
    {
        if (DeviceOf(sender) is not { } d) return;
        var files = await PickFilesAsync(this, folder: false);
        if (files is not null) await Model.SendAsync([d], SendContent.FromFiles(files));
    }

    async void OnCardSendFolder(object? sender, RoutedEventArgs e)
    {
        if (DeviceOf(sender) is not { } d) return;
        var files = await PickFilesAsync(this, folder: true);
        if (files is not null) await Model.SendAsync([d], SendContent.FromFiles(files));
    }

    async void OnCardSendText(object? sender, RoutedEventArgs e)
    {
        if (DeviceOf(sender) is not { } d) return;
        var text = await new SendTextDialog(d.Name).ShowDialog<string?>(this);
        if (!string.IsNullOrEmpty(text)) await Model.SendAsync([d], SendContent.FromText(text));
    }

    async void OnCardSendClipboard(object? sender, RoutedEventArgs e)
    {
        if (DeviceOf(sender) is not { } d || Clipboard is null) return;
        var text = await Avalonia.Input.Platform.ClipboardExtensions.TryGetTextAsync(Clipboard);
        if (!string.IsNullOrEmpty(text)) await Model.SendAsync([d], SendContent.FromText(text));
    }

    void OnCardRemove(object? sender, RoutedEventArgs e)
    {
        if (DeviceOf(sender) is { } d) Model.RemoveManualDevice(d);
    }

    // ------------------------------------------------------------ transfer rows

    static TransferItem? ItemOf(object? sender) => (sender as StyledElement)?.DataContext as TransferItem;
    void OnResume(object? sender, RoutedEventArgs e) => ItemOf(sender)?.Resume();
    void OnCancelItem(object? sender, RoutedEventArgs e) => ItemOf(sender)?.Cancel();
    void OnShowItem(object? sender, RoutedEventArgs e) => ItemOf(sender)?.ShowInFolder();
    void OnOpenItem(object? sender, RoutedEventArgs e) => ItemOf(sender)?.Open();

    void OnDismissItem(object? sender, RoutedEventArgs e)
    {
        if (ItemOf(sender) is { } t) Model.Dismiss(t);
    }

    // ------------------------------------------------------------ drag & drop

#pragma warning disable CS0618 // DataFormats.Files / GetFiles: the Avalonia 11 drag-and-drop API
    static List<string> DroppedPaths(DragEventArgs e) =>
        e.Data.GetFiles()?.Select(f => f.TryGetLocalPath()).OfType<string>().ToList() ?? [];

    void OnDragOver(object? sender, DragEventArgs e)
    {
        if (!e.Data.Contains(DataFormats.Files))
        {
            e.DragEffects = DragDropEffects.None;
            return;
        }
        e.DragEffects = DragDropEffects.Copy;
        var card = (e.Source as Visual)?.FindAncestorOfType<Button>(includeSelf: true);
        while (card is not null && card.DataContext is not DeviceItem) card = card.FindAncestorOfType<Button>();
        var target = card?.DataContext as DeviceItem;
        SetDropTarget(target, card);
        DropOverlay.IsVisible = target is null;
        DropText.Text = "Drop to choose devices…";
        e.Handled = true;
    }
#pragma warning restore CS0618

    Button? _dropCard;

    void SetDropTarget(DeviceItem? d, Button? card)
    {
        if (_dropCard is not null && _dropCard != card) _dropCard.Classes.Remove("droptarget");
        _dropTarget = d;
        _dropCard = card;
        card?.Classes.Add("droptarget");
    }

    void OnDragLeave(object? sender, DragEventArgs e)
    {
        // DragLeave also fires when moving between children; only hide when the pointer left the window.
        var p = e.GetPosition(this);
        if (p.X <= 0 || p.Y <= 0 || p.X >= Bounds.Width || p.Y >= Bounds.Height)
        {
            DropOverlay.IsVisible = false;
            SetDropTarget(null, null);
        }
    }

    async void OnDrop(object? sender, DragEventArgs e)
    {
        var target = _dropTarget;
        DropOverlay.IsVisible = false;
        SetDropTarget(null, null);
        var files = DroppedPaths(e);
        if (files.Count == 0) return;
        e.Handled = true;
        if (target is not null) await Model.SendAsync([target], SendContent.FromFiles(files));
        else UiHost.Instance?.ShowChooser(SendContent.FromFiles(files));
    }
}
