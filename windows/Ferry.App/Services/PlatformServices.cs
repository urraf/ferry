using System.Diagnostics;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;

namespace Ferry.App.Services;

/// <summary>OS integration. Every Windows-only API is guarded with OperatingSystem.IsWindows(); macOS
/// equivalents exist only so the app can be exercised on a Mac during development.</summary>
public static partial class PlatformServices
{
    public static string ComputerName()
    {
        try
        {
            // Dns.GetHostName keeps the case the user typed ("Farhans-PC"); MachineName is upper-case NetBIOS.
            var h = System.Net.Dns.GetHostName();
            if (OperatingSystem.IsMacOS() && h.EndsWith(".local", StringComparison.OrdinalIgnoreCase)) h = h[..^6];
            if (!string.IsNullOrWhiteSpace(h)) return h;
        }
        catch { }
        return Environment.MachineName;
    }

    public static string DefaultDownloadDirectory()
    {
        if (OperatingSystem.IsWindows())
        {
            var downloads = KnownDownloadsFolder() ??
                            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads");
            return Path.Combine(downloads, "Ferry");
        }
        // Dev builds on macOS: stay out of the native Mac app's ~/Downloads/Ferry.
        return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads", "Ferry-Avalonia");
    }

    [SupportedOSPlatform("windows")]
    static string? KnownDownloadsFolder()
    {
        try
        {
            var id = new Guid("374DE290-123F-4565-9164-39C4925E467B");   // FOLDERID_Downloads
            if (SHGetKnownFolderPath(ref id, 0, IntPtr.Zero, out var p) == 0)
            {
                try { return Marshal.PtrToStringUni(p); }
                finally { Marshal.FreeCoTaskMem(p); }
            }
        }
        catch { }
        return null;
    }

    [LibraryImport("shell32.dll")]
    private static partial int SHGetKnownFolderPath(ref Guid rfid, uint dwFlags, IntPtr hToken, out IntPtr ppszPath);

    static void Shell(string target)
    {
        try
        {
            if (OperatingSystem.IsWindows())
                Process.Start(new ProcessStartInfo(target) { UseShellExecute = true });
            else if (OperatingSystem.IsMacOS())
                Process.Start("open", [target]);
            else
                Process.Start("xdg-open", [target]);
        }
        catch { }
    }

    public static void OpenPath(string path) => Shell(path);

    public static void OpenUrl(string url)
    {
        if (Uri.TryCreate(url, UriKind.Absolute, out var u) && (u.Scheme == Uri.UriSchemeHttp || u.Scheme == Uri.UriSchemeHttps))
            Shell(u.AbsoluteUri);
    }

    /// <summary>Show a file or folder selected in Explorer (explorer /select,"path").</summary>
    public static void Reveal(string path)
    {
        try
        {
            if (OperatingSystem.IsWindows())
                Process.Start(new ProcessStartInfo("explorer.exe", $"/select,\"{path}\"") { UseShellExecute = false });
            else if (OperatingSystem.IsMacOS())
                Process.Start("open", ["-R", path]);
            else
                Shell(Path.GetDirectoryName(path) ?? path);
        }
        catch { }
    }

    public static void OpenFolder(string dir)
    {
        try { Directory.CreateDirectory(dir); } catch { }
        Shell(dir);
    }

    public static void OpenWifiSettings()
    {
        if (OperatingSystem.IsWindows()) Shell("ms-settings:network-wifi");
        else if (OperatingSystem.IsMacOS()) Shell("x-apple.systempreferences:com.apple.wifi-settings-extension");
    }

    public static void OpenHotspotSettings()
    {
        if (OperatingSystem.IsWindows()) Shell("ms-settings:network-mobilehotspot");
        else if (OperatingSystem.IsMacOS()) Shell("x-apple.systempreferences:com.apple.Sharing-Settings.extension");
    }

    public static void OpenFirewallSettings()
    {
        if (OperatingSystem.IsWindows())
        {
            try { Process.Start(new ProcessStartInfo("control.exe", "firewall.cpl") { UseShellExecute = false }); }
            catch { Shell("windowsdefender://network/"); }
        }
        else if (OperatingSystem.IsMacOS()) Shell("x-apple.systempreferences:com.apple.Network-Settings.extension?Firewall");
    }

    // ------------------------------------------------------------ Start with Windows (HKCU\...\Run)

    const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    const string RunValue = "Ferry";

    public static bool StartWithWindowsSupported => OperatingSystem.IsWindows();

    public static bool GetStartWithWindows()
    {
        if (!OperatingSystem.IsWindows()) return false;
        try
        {
            using var k = Microsoft.Win32.Registry.CurrentUser.OpenSubKey(RunKey);
            return k?.GetValue(RunValue) is string s && s.Length > 0;
        }
        catch { return false; }
    }

    public static void SetStartWithWindows(bool on)
    {
        if (!OperatingSystem.IsWindows()) return;
        try
        {
            using var k = Microsoft.Win32.Registry.CurrentUser.CreateSubKey(RunKey);
            if (on) k.SetValue(RunValue, $"\"{Environment.ProcessPath}\" --background");
            else k.DeleteValue(RunValue, throwOnMissingValue: false);
        }
        catch { }
    }

    /// <summary>Headless modes on Windows: a WinExe has no console, so attach to the parent's.</summary>
    public static void AttachParentConsole()
    {
        if (!OperatingSystem.IsWindows()) return;
        try
        {
            if (AttachConsole(-1))
            {
                var o = new StreamWriter(Console.OpenStandardOutput()) { AutoFlush = true };
                var e = new StreamWriter(Console.OpenStandardError()) { AutoFlush = true };
                // Only replace streams that are not redirected to a file/pipe already.
                if (!Console.IsOutputRedirected) Console.SetOut(o);
                if (!Console.IsErrorRedirected) Console.SetError(e);
            }
        }
        catch { }
    }

    [LibraryImport("kernel32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool AttachConsole(int dwProcessId);

    public static string AppVersion =>
        Assembly.GetEntryAssembly()?.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion?.Split('+')[0]
        ?? "1.1.0";

    /// <summary>Optional installers shipped next to Ferry.exe (for "Share Ferry with a Friend").</summary>
    public static string? BundledFile(params string[] names)
    {
        var dir = AppContext.BaseDirectory;
        foreach (var n in names)
        {
            var p = Path.Combine(dir, n);
            if (File.Exists(p)) return p;
        }
        return null;
    }
}
