using System.Diagnostics;
using System.Reflection;
using System.Runtime.InteropServices;

namespace Ferry.App.Services;

/// <summary>Plays the shared Ferry sounds: winmm PlaySound on Windows, afplay on macOS.</summary>
public static partial class Sounds
{
    public const string Incoming = "ferry_incoming.wav";
    public const string Done = "ferry_done.wav";

    public static bool Enabled { get; set; } = true;

    static readonly object Lock = new();
    static readonly Dictionary<string, string> Extracted = new();

    /// <summary>Copies the embedded wav to %LOCALAPPDATA%\Ferry\sounds once and returns its path.</summary>
    static string? FileFor(string name)
    {
        lock (Lock)
        {
            if (Extracted.TryGetValue(name, out var p) && File.Exists(p)) return p;
            try
            {
                using var res = Assembly.GetExecutingAssembly().GetManifestResourceStream(name);
                if (res is null) return null;
                var baseDir = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
                var dir = Path.Combine(baseDir, OperatingSystem.IsWindows() ? "Ferry" : "Ferry-Avalonia", "sounds");
                Directory.CreateDirectory(dir);
                p = Path.Combine(dir, name);
                if (!File.Exists(p) || new FileInfo(p).Length != res.Length)
                {
                    using var f = File.Create(p);
                    res.CopyTo(f);
                }
                Extracted[name] = p;
                return p;
            }
            catch { return null; }
        }
    }

    public static void Play(string name)
    {
        if (!Enabled) return;
        var path = FileFor(name);
        if (path is null) return;
        try
        {
            if (OperatingSystem.IsWindows())
                PlaySoundW(path, IntPtr.Zero, SND_FILENAME | SND_ASYNC | SND_NODEFAULT);
            else if (OperatingSystem.IsMacOS())
                Process.Start(new ProcessStartInfo("afplay", [path]) { UseShellExecute = false })?.Dispose();
            else
                Process.Start(new ProcessStartInfo("paplay", [path]) { UseShellExecute = false })?.Dispose();
        }
        catch { }
    }

    const uint SND_ASYNC = 0x0001, SND_NODEFAULT = 0x0002, SND_FILENAME = 0x00020000;

    [LibraryImport("winmm.dll", StringMarshalling = StringMarshalling.Utf16)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool PlaySoundW(string pszSound, IntPtr hmod, uint fdwSound);
}
