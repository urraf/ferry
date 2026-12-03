using System.Text.Json;
using System.Text.Json.Serialization;

namespace Ferry.App.Services;

public sealed class TrustedDevice
{
    public string Id { get; set; } = "";
    public string Name { get; set; } = "";
    public string Platform { get; set; } = "";
}

public sealed class ManualDevice
{
    public string Host { get; set; } = "";
    public int Port { get; set; } = Ferry.Core.FerryProtocol.TcpPort;
    public string Name { get; set; } = "";
}

/// <summary>Persisted user settings (%APPDATA%\Ferry\settings.json).</summary>
public sealed class AppSettings
{
    public string DeviceId { get; set; } = "";
    public string DeviceName { get; set; } = "";
    public string DownloadDirectory { get; set; } = "";
    public bool Receiving { get; set; } = true;
    public bool PlaySounds { get; set; } = true;
    public bool ShowPopups { get; set; } = true;
    public bool SetupDone { get; set; }
    public bool TrayHintShown { get; set; }
    public List<TrustedDevice> Trusted { get; set; } = [];
    public List<ManualDevice> ManualDevices { get; set; } = [];

    [JsonIgnore] public string? Path { get; private set; }

    static readonly JsonSerializerOptions Options = new() { WriteIndented = true };

    public static string ConfigDirectory()
    {
        var env = Environment.GetEnvironmentVariable("FERRY_CONFIG_DIR");
        if (!string.IsNullOrWhiteSpace(env)) return env;
        var baseDir = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        // On macOS/Linux (test builds) keep clear of the native Mac app's own files.
        return System.IO.Path.Combine(baseDir, OperatingSystem.IsWindows() ? "Ferry" : "Ferry-Avalonia");
    }

    public static AppSettings Load()
    {
        var dir = ConfigDirectory();
        var path = System.IO.Path.Combine(dir, "settings.json");
        AppSettings s;
        try
        {
            s = File.Exists(path) ? JsonSerializer.Deserialize<AppSettings>(File.ReadAllText(path), Options) ?? new() : new();
        }
        catch
        {
            s = new();
        }
        s.Path = path;
        bool dirty = false;
        if (!Guid.TryParse(s.DeviceId, out _)) { s.DeviceId = Guid.NewGuid().ToString(); dirty = true; }
        if (string.IsNullOrWhiteSpace(s.DeviceName)) { s.DeviceName = PlatformServices.ComputerName(); dirty = true; }
        if (string.IsNullOrWhiteSpace(s.DownloadDirectory)) { s.DownloadDirectory = PlatformServices.DefaultDownloadDirectory(); dirty = true; }
        if (dirty) s.Save();
        return s;
    }

    /// <summary>In-memory settings (screenshots / tests).</summary>
    public static AppSettings Ephemeral(string name, string downloads) => new()
    {
        DeviceId = Guid.NewGuid().ToString(), DeviceName = name, DownloadDirectory = downloads, SetupDone = true,
    };

    public void Save()
    {
        if (Path is null) return;
        try
        {
            Directory.CreateDirectory(System.IO.Path.GetDirectoryName(Path)!);
            var tmp = Path + ".tmp";
            File.WriteAllText(tmp, JsonSerializer.Serialize(this, Options));
            File.Move(tmp, Path, overwrite: true);
        }
        catch { }
    }
}
