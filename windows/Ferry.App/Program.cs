using Avalonia;
using Avalonia.Media;
using Ferry.App.Services;
using Ferry.Core;

namespace Ferry.App;

public static class Program
{
    public static SingleInstance? Single { get; private set; }

    /// <summary>
    ///   Ferry.exe                      start (or bring the running Ferry to the front)
    ///   Ferry.exe --background         start in the tray (Start with Windows)
    ///   Ferry.exe --send FILES...      Explorer "Send to" / context menu: forwards to the running instance
    ///   Ferry.exe --headless-...       test modes, see Ferry.Core.Headless
    /// </summary>
    [STAThread]
    public static int Main(string[] args)
    {
        if (Headless.IsHeadless(args))
        {
            PlatformServices.AttachParentConsole();
            return Headless.Run(args);
        }
        if (args.Contains("--version"))
        {
            PlatformServices.AttachParentConsole();
            Console.WriteLine($"Ferry {PlatformServices.AppVersion}");
            return 0;
        }
        Single = new SingleInstance();
        if (!Single.IsPrimary)
        {
            var forward = args.Length > 0 ? args : ["--show"];
            bool ok = SingleInstance.Forward(forward);
            Single.Dispose();
            return ok ? 0 : 1;
        }
        try
        {
            BuildAvaloniaApp().StartWithClassicDesktopLifetime(args, Avalonia.Controls.ShutdownMode.OnExplicitShutdown);
        }
        finally
        {
            Single.Dispose();
        }
        return 0;
    }

    public static AppBuilder BuildAvaloniaApp()
    {
        var b = AppBuilder.Configure<App>()
            .UsePlatformDetect()
            .WithInterFont()
            .LogToTrace();
        if (!OperatingSystem.IsWindows())
            b = b.With(new FontManagerOptions { DefaultFamilyName = "fonts:Inter#Inter" });
        return b;
    }
}
