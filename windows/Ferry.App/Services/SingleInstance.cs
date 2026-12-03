using System.IO.Pipes;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Ferry.App.Services;

/// <summary>
/// One Ferry per user: the first instance owns a named mutex and listens on a named pipe (a Unix
/// socket on macOS). Later launches ("Ferry.exe --send a b c" from Explorer's Send to / context menu)
/// forward their arguments over the pipe and exit. Explorer starts one process per selected file
/// for a "%1" verb, so the primary batches requests that arrive within a short window.
/// </summary>
public sealed class SingleInstance : IDisposable
{
    static string User => Environment.UserName.Replace('\\', '_').Replace('/', '_');
    static string MutexName => OperatingSystem.IsWindows() ? $"Local\\Ferry.SingleInstance.v1" : $"Ferry.SingleInstance.v1.{User}";
    static string PipeName => $"Ferry.Ipc.v1.{User}";

    readonly Mutex _mutex;
    readonly CancellationTokenSource _cts = new();
    public bool IsPrimary { get; }

    /// <summary>Raised (on a background thread) with the forwarded command line.</summary>
    public event Action<string[]>? ArgumentsReceived;

    public SingleInstance()
    {
        _mutex = new Mutex(true, MutexName, out var created);
        IsPrimary = created;
        if (!created)
        {
            try
            {
                // An instance that crashed leaves an abandoned mutex: take it over.
                IsPrimary = _mutex.WaitOne(0);
            }
            catch (AbandonedMutexException) { IsPrimary = true; }
        }
    }

    public void StartServer()
    {
        if (!IsPrimary) return;
        new Thread(ServerLoop) { IsBackground = true, Name = "ferry-ipc" }.Start();
    }

    void ServerLoop()
    {
        while (!_cts.IsCancellationRequested)
        {
            try
            {
                using var server = new NamedPipeServerStream(PipeName, PipeDirection.In, NamedPipeServerStream.MaxAllowedServerInstances,
                    PipeTransmissionMode.Byte, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
                server.WaitForConnectionAsync(_cts.Token).GetAwaiter().GetResult();
                using var reader = new StreamReader(server, Encoding.UTF8);
                var line = reader.ReadLine();
                if (line is null) continue;
                var node = JsonNode.Parse(line) as JsonObject;
                var args = (node?["args"] as JsonArray)?.Select(x => x?.GetValue<string>() ?? "").ToArray() ?? [];
                ArgumentsReceived?.Invoke(args);
            }
            catch (OperationCanceledException) { return; }
            catch (Exception)
            {
                Thread.Sleep(100);
            }
        }
    }

    /// <summary>Sends our arguments to the primary instance. Retries for a few seconds in case it is starting up.</summary>
    public static bool Forward(string[] args)
    {
        var payload = JsonSerializer.Serialize(new { args }) + "\n";
        var deadline = DateTime.UtcNow + TimeSpan.FromSeconds(10);
        while (DateTime.UtcNow < deadline)
        {
            try
            {
                using var client = new NamedPipeClientStream(".", PipeName, PipeDirection.Out, PipeOptions.CurrentUserOnly);
                client.Connect(1000);
                var bytes = Encoding.UTF8.GetBytes(payload);
                client.Write(bytes);
                client.Flush();
                return true;
            }
            catch
            {
                Thread.Sleep(250);
            }
        }
        return false;
    }

    public void Dispose()
    {
        _cts.Cancel();
        if (IsPrimary)
        {
            try { _mutex.ReleaseMutex(); } catch { }
        }
        _mutex.Dispose();
    }
}
