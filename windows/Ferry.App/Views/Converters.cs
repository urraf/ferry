using System.Globalization;
using Avalonia;
using Avalonia.Data.Converters;
using Avalonia.Media;

namespace Ferry.App.Views;

public static class Converters
{
    public static Geometry? Icon(string key) =>
        Application.Current?.TryGetResource(key, Application.Current.ActualThemeVariant, out var v) == true ? v as Geometry : null;

    public static string PlatformKey(string? platform) => platform switch
    {
        "mac" => "PlatformMac",
        "android" => "PlatformAndroid",
        "windows" => "PlatformWindows",
        "cli" => "PlatformCli",
        _ => "PlatformUnknown",
    };

    static IBrush Gradient(string a, string b) => new LinearGradientBrush
    {
        StartPoint = new RelativePoint(0, 0, RelativeUnit.Relative),
        EndPoint = new RelativePoint(1, 1, RelativeUnit.Relative),
        GradientStops = { new GradientStop(Color.Parse(a), 0), new GradientStop(Color.Parse(b), 1) },
    };

    public static IBrush PlatformBrushFor(string? platform) => platform switch
    {
        "android" => Gradient("#33CC8C", "#0D8C73"),
        "mac" => Gradient("#299EFF", "#6B4DFF"),
        "windows" => Gradient("#1AA0F0", "#0058B8"),
        "cli" => Gradient("#4B5568", "#232A36"),
        _ => Gradient("#8C94A8", "#596178"),
    };

    public static readonly IValueConverter PlatformIcon =
        new FuncValueConverter<string?, Geometry?>(p => Icon(PlatformKey(p)));

    public static readonly IValueConverter PlatformBrush =
        new FuncValueConverter<string?, IBrush>(PlatformBrushFor);

    public static readonly IValueConverter DirectionIcon =
        new FuncValueConverter<bool, Geometry?>(incoming => Icon(incoming ? "IconDownload" : "IconUpload"));

    public static readonly IValueConverter DirectionBrush =
        new FuncValueConverter<bool, IBrush>(incoming => incoming ? Gradient("#33CC8C", "#0D8C73") : Gradient("#2ECCFF", "#3878FF"));

    public static readonly IValueConverter BoolToOpacity =
        new FuncValueConverter<bool, double>(b => b ? 1.0 : 0.0);
}

/// <summary>Status text colour: green when done, red-ish for problems.</summary>
public sealed class StatusBrushConverter : IMultiValueConverter
{
    public static readonly StatusBrushConverter Instance = new();

    public object? Convert(IList<object?> values, Type targetType, object? parameter, CultureInfo culture)
    {
        bool done = values.Count > 0 && values[0] is true;
        bool problem = values.Count > 1 && values[1] is true;
        var key = done ? "FerrySuccess" : problem ? "FerryDanger" : "FerrySubtleText";
        return Application.Current?.TryGetResource(key, Application.Current.ActualThemeVariant, out var v) == true ? v : null;
    }
}
