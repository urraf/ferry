using CommunityToolkit.Mvvm.ComponentModel;
using Ferry.App.Services;
using Ferry.Core;

namespace Ferry.App.ViewModels;

/// <summary>Files/folders or a text to send.</summary>
public sealed record SendContent(IReadOnlyList<string>? Files, string? Text)
{
    public static SendContent FromFiles(IEnumerable<string> paths) => new(paths.ToList(), null);
    public static SendContent FromText(string text) => new(null, text);
    public bool IsText => Files is null;

    public string Summary
    {
        get
        {
            if (Files is null) return IsUrl(Text) ? "a link" : "text";
            if (Files.Count == 1)
            {
                var name = Path.GetFileName(Files[0].TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));
                return Directory.Exists(Files[0]) ? $"folder “{name}”" : $"“{name}”";
            }
            int dirs = Files.Count(Directory.Exists);
            return dirs == 0 ? $"{Files.Count} files" : dirs == Files.Count ? $"{dirs} folders" : $"{Files.Count} items";
        }
    }

    public static bool IsUrl(string? s)
    {
        s = s?.Trim();
        if (string.IsNullOrEmpty(s) || s.Any(char.IsWhiteSpace)) return false;
        return Uri.TryCreate(s, UriKind.Absolute, out var u) && (u.Scheme == Uri.UriSchemeHttp || u.Scheme == Uri.UriSchemeHttps);
    }
}

public sealed partial class DeviceItem : ObservableObject
{
    /// <summary>Discovery id; null for a device added by IP.</summary>
    public string? Id { get; init; }
    public string Key => Id ?? $"manual:{Host}:{Port}";
    [ObservableProperty] private string _name = "";
    [ObservableProperty] private string _platform = "";
    [ObservableProperty] private string _host = "";
    [ObservableProperty] private int _port;
    [ObservableProperty] private bool _isManual;
    [ObservableProperty] private bool _isSelected;
    [ObservableProperty] private bool _isDropTarget;
    [ObservableProperty] private string _activity = "";

    public string PlatformLabel => Platform switch
    {
        "mac" => "Mac",
        "android" => "Android",
        "windows" => "Windows PC",
        "cli" => "Command line",
        _ => IsManual ? "Added by IP" : "Computer",
    };

    public string Subtitle => Activity.Length > 0 ? Activity : IsManual ? $"{Host}" : PlatformLabel;

    partial void OnPlatformChanged(string value)
    {
        OnPropertyChanged(nameof(PlatformLabel));
        OnPropertyChanged(nameof(Subtitle));
    }

    partial void OnActivityChanged(string value) => OnPropertyChanged(nameof(Subtitle));
    partial void OnHostChanged(string value) => OnPropertyChanged(nameof(Subtitle));
    partial void OnIsManualChanged(bool value) => OnPropertyChanged(nameof(Subtitle));
}

/// <summary>One row of the transfers list (wraps a live TransferSession).</summary>
public sealed partial class TransferItem : ObservableObject
{
    public TransferSession Session { get; }
    public bool IsIncoming => Session.Direction == TransferDirection.Receive;
    public string? ReceivedText { get; init; }

    [ObservableProperty] private string _title = "";
    [ObservableProperty] private string _summary = "";
    [ObservableProperty] private double _progress;
    [ObservableProperty] private bool _showProgress;
    [ObservableProperty] private bool _isIndeterminate;
    [ObservableProperty] private string _statusText = "";
    [ObservableProperty] private string _speedText = "";
    [ObservableProperty] private bool _isDone;
    [ObservableProperty] private bool _isProblem;
    [ObservableProperty] private bool _canCancel;
    [ObservableProperty] private bool _canResume;
    [ObservableProperty] private bool _canShow;
    [ObservableProperty] private bool _canOpen;
    [ObservableProperty] private bool _canDismiss;

    public TransferItem(TransferSession session, string? receivedText = null)
    {
        Session = session;
        ReceivedText = receivedText;
        Refresh();
    }

    public void Refresh()
    {
        var s = Session;
        Title = (IsIncoming ? "From " : "To ") + s.PeerName;
        var size = s.IsText ? "" : $" · {Fmt.Bytes(s.TotalBytes)}";
        Summary = (s.Summary.Length > 0 ? s.Summary : s.IsText ? "Text" : $"{s.FileCount} file(s)") + size;
        var state = s.State;
        bool transferring = state is TransferState.Transferring or TransferState.Finishing;
        ShowProgress = !s.IsText && (transferring || state is TransferState.Reconnecting or TransferState.Paused
                                     || state is TransferState.WaitingForAcceptance or TransferState.Connecting);
        IsIndeterminate = state is TransferState.Connecting or TransferState.WaitingForAcceptance;
        Progress = s.Fraction * 100;
        IsDone = state == TransferState.Done;
        IsProblem = state is TransferState.Failed or TransferState.Declined or TransferState.Paused;
        CanCancel = s.IsActive || (state == TransferState.Paused && !IsIncoming);
        CanResume = !IsIncoming && (state is TransferState.Paused or TransferState.Failed) && s.ResumeHandler is not null && !s.IsText;
        CanShow = IsIncoming && IsDone && s.SavedItems.Count > 0;
        CanOpen = IsIncoming && IsDone && s.SavedItems.Count == 1;
        CanDismiss = !s.IsActive && state != TransferState.Paused;
        if (transferring)
        {
            var bps = s.BytesPerSecond;
            var eta = Fmt.Eta(s.EtaSeconds);
            SpeedText = bps > 0 ? Fmt.Rate(bps) + (eta.Length > 0 ? " · " + eta : "") : "";
        }
        else SpeedText = "";
        StatusText = state switch
        {
            TransferState.Connecting => "Connecting…",
            TransferState.WaitingForAcceptance => $"Waiting for {s.PeerName} to accept…",
            TransferState.Transferring => (s.IsResume ? "Resuming… " : "") +
                                          $"{Fmt.Bytes(s.BytesDone)} of {Fmt.Bytes(s.TotalBytes)}",
            TransferState.Finishing => "Finishing…",
            TransferState.Reconnecting => s.StatusDetail == "Resuming…" ? "Resuming…" : "Reconnecting…",
            TransferState.Done => IsIncoming ? "✓ Received" : "✓ Sent",
            TransferState.Failed => "Failed: " + (s.Error ?? "unknown error"),
            TransferState.Declined => s.Error ?? "Declined",
            TransferState.Cancelled => "Cancelled",
            TransferState.Paused => "Paused" + (IsIncoming ? "" : " — press Resume to continue"),
            _ => "",
        };
    }

    public void Cancel() => Session.CancelHandler?.Invoke();
    public void Resume() => Session.ResumeHandler?.Invoke();

    public void ShowInFolder()
    {
        var items = Session.TopLevelItems.Count > 0 ? Session.TopLevelItems : Session.SavedItems;
        if (items.Count > 0) PlatformServices.Reveal(items[0]);
    }

    public void Open()
    {
        if (Session.SavedItems.Count > 0) PlatformServices.OpenPath(Session.SavedItems[0]);
    }
}
