using Avalonia;
using Avalonia.Controls;
using Avalonia.Controls.ApplicationLifetimes;
using Avalonia.Markup.Xaml;
using Avalonia.Threading;
using Ferry.App.Services;
using Ferry.App.ViewModels;
using Ferry.App.Views;

namespace Ferry.App;

public partial class App : Application
{
    public override void Initialize() => AvaloniaXamlLoader.Load(this);

    public override void OnFrameworkInitializationCompleted()
    {
        if (ApplicationLifetime is IClassicDesktopStyleApplicationLifetime desktop)
        {
            desktop.ShutdownMode = ShutdownMode.OnExplicitShutdown;
            var args = desktop.Args ?? [];
            var settings = AppSettings.Load();
            var model = new AppModel(settings);
            var main = new MainWindow(model);
            var host = new UiHost(model, main, desktop);
            UiHost.Instance = host;
            model.Ui = host;
            model.Start();
            host.CreateTray();
            if (Program.Single is { } single)
            {
                single.ArgumentsReceived += a => Dispatcher.UIThread.Post(() => host.HandleArgs(a));
                single.StartServer();
            }
            bool background = args.Contains("--background");
            if (!background) main.Show();
            if (!settings.SetupDone) host.ShowSetupGuide();
            if (args.Contains("--send")) host.HandleArgs(args);
            desktop.ShutdownRequested += (_, _) => model.Shutdown();
            if (Environment.GetEnvironmentVariable("FERRY_SMOKE_QUIT_AFTER") is { } secs && double.TryParse(secs, out var s))
            {
                // Test hook: start, run for a few seconds, then quit cleanly.
                DispatcherTimer.RunOnce(() =>
                {
                    Console.WriteLine($"[smoke] up: {model.StatusText}; devices={model.Devices.Count}; network={model.NetworkAvailable}; " +
                                      $"addresses={model.LocalAddresses}; windows={desktop.Windows.Count}");
                    host.Quit();
                }, TimeSpan.FromSeconds(s));
            }
        }
        base.OnFrameworkInitializationCompleted();
    }
}
