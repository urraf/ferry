// Renders the Ferry icon (same art as mac/Sources/IconGen: gradient rounded square + paper plane),
// re-gridded for Windows (the body fills the canvas), into:
//   ferry.ico (16..256, PNG entries), ferry.png (256), ferry-1024.png, tray.png (64, tighter),
//   nsis-welcome.bmp (164x314) and nsis-header.bmp (150x57) for the installer.
// Usage: IconGen OUTPUT_DIR
using SkiaSharp;

if (args.Length < 1) { Console.Error.WriteLine("usage: IconGen OUTPUT_DIR"); return 2; }
var outDir = args[0];
Directory.CreateDirectory(outDir);

int[] sizes = [16, 20, 24, 32, 40, 48, 64, 96, 128, 256];
var pngs = sizes.Select(s => (s, Encode(Draw(s)))).ToList();
WriteIco(Path.Combine(outDir, "ferry.ico"), pngs);
File.WriteAllBytes(Path.Combine(outDir, "ferry.png"), Encode(Draw(256)));
File.WriteAllBytes(Path.Combine(outDir, "ferry-1024.png"), Encode(Draw(1024)));
File.WriteAllBytes(Path.Combine(outDir, "tray.png"), Encode(Draw(64)));
WriteBmp(Path.Combine(outDir, "nsis-welcome.bmp"), Welcome(164, 314));
WriteBmp(Path.Combine(outDir, "nsis-header.bmp"), Header(150, 57));
Console.WriteLine($"wrote ferry.ico ({sizes.Length} sizes), ferry.png, ferry-1024.png, tray.png, nsis-*.bmp to {outDir}");
return 0;

static byte[] Encode(SKBitmap bmp)
{
    using var img = SKImage.FromBitmap(bmp);
    using var data = img.Encode(SKEncodedImageFormat.Png, 100);
    return data.ToArray();
}

// Mac art lives in a 1024 canvas, y-up, body 100..924. Windows: body 40..984 (scale 944/824 around the centre).
static SKPoint P(float x, float y)
{
    const float k = 944f / 824f;
    float nx = 512 + (x - 512) * k, ny = 512 + (y - 512) * k;
    return new SKPoint(nx, 1024 - ny);   // flip to y-down
}

static SKBitmap Draw(int px)
{
    var bmp = new SKBitmap(new SKImageInfo(px, px, SKColorType.Rgba8888, SKAlphaType.Premul));
    using var c = new SKCanvas(bmp);
    c.Clear(SKColors.Transparent);
    c.Scale(px / 1024f);
    DrawArt(c, px);
    return bmp;
}

static void DrawArt(SKCanvas c, int px)
{
    var body = new SKRect(40, 40, 984, 984);
    float radius = px <= 24 ? 170 : 212;
    using var rr = new SKRoundRect(body, radius, radius);

    if (px >= 48)
    {
        using var sh = new SKPaint { IsAntialias = true, Color = new SKColor(0x33, 0x4c, 0xe6),
            ImageFilter = SKImageFilter.CreateDropShadow(0, 10, 14, 14, new SKColor(0, 0, 0, 70)) };
        c.DrawRoundRect(rr, sh);
    }
    c.Save();
    c.ClipRoundRect(rr, antialias: true);
    using (var g = new SKPaint { IsAntialias = true })
    {
        g.Shader = SKShader.CreateLinearGradient(P(160, 924), P(864, 100),
            [new SKColor(46, 204, 255), new SKColor(56, 120, 255), new SKColor(115, 69, 250)],
            [0f, 0.55f, 1f], SKShaderTileMode.Clamp);
        c.DrawRect(body, g);
    }
    using (var hi = new SKPaint { IsAntialias = true })
    {
        hi.Shader = SKShader.CreateLinearGradient(P(512, 924), P(512, 560),
            [new SKColor(255, 255, 255, 56), new SKColor(255, 255, 255, 0)], [0f, 1f], SKShaderTileMode.Clamp);
        c.DrawRect(body, hi);
    }
    // Dashed flight trail (dots), skipped at tiny sizes where it would be noise.
    if (px >= 32)
    {
        using var trail = new SKPaint
        {
            IsAntialias = true, Style = SKPaintStyle.Stroke, StrokeWidth = 30, StrokeCap = SKStrokeCap.Round,
            Color = new SKColor(255, 255, 255, 140), PathEffect = SKPathEffect.CreateDash([1, 64], 0),
        };
        using var path = new SKPath();
        path.MoveTo(P(205, 300));
        path.CubicTo(P(260, 470), P(360, 380), P(455, 450));
        c.DrawPath(path, trail);
    }
    var tip = P(790, 770); var leftWing = P(268, 560); var tail = P(562, 258);
    var crease = P(492, 482); var notch = P(462, 360);
    using (var shadow = new SKPaint { IsAntialias = true,
        ImageFilter = px >= 48 ? SKImageFilter.CreateDropShadow(0, 14, 16, 16, new SKColor(13, 20, 89, 90)) : null })
    {
        using var upper = Tri(tip, leftWing, crease);
        shadow.Color = SKColors.White;
        c.DrawPath(upper, shadow);
        using var lower = Tri(tip, crease, tail);
        shadow.Color = new SKColor(230, 237, 255);
        c.DrawPath(lower, shadow);
    }
    using (var fold = new SKPaint { IsAntialias = true, Color = new SKColor(179, 194, 250) })
    using (var f = Tri(tip, crease, notch))
        c.DrawPath(f, fold);
    c.Restore();
}

static SKPath Tri(SKPoint a, SKPoint b, SKPoint c)
{
    var p = new SKPath();
    p.MoveTo(a); p.LineTo(b); p.LineTo(c); p.Close();
    return p;
}

static SKBitmap Welcome(int w, int h)
{
    var bmp = new SKBitmap(new SKImageInfo(w, h, SKColorType.Rgba8888, SKAlphaType.Premul));
    using var c = new SKCanvas(bmp);
    using (var g = new SKPaint())
    {
        g.Shader = SKShader.CreateLinearGradient(new SKPoint(0, 0), new SKPoint(w, h),
            [new SKColor(46, 204, 255), new SKColor(56, 120, 255), new SKColor(115, 69, 250)], [0f, 0.55f, 1f],
            SKShaderTileMode.Clamp);
        c.DrawRect(0, 0, w, h, g);
    }
    var icon = Draw(112);
    c.DrawBitmap(icon, (w - 112) / 2f, 70);
    using var paint = new SKPaint { IsAntialias = true, Color = SKColors.White, TextAlign = SKTextAlign.Center,
        Typeface = SKTypeface.FromFamilyName("Helvetica", SKFontStyle.Bold), TextSize = 26 };
    c.DrawText("Ferry", w / 2f, 225, paint);
    paint.Typeface = SKTypeface.FromFamilyName("Helvetica");
    paint.TextSize = 12;
    paint.Color = new SKColor(255, 255, 255, 220);
    c.DrawText("Send files nearby", w / 2f, 246, paint);
    return bmp;
}

static SKBitmap Header(int w, int h)
{
    var bmp = new SKBitmap(new SKImageInfo(w, h, SKColorType.Rgba8888, SKAlphaType.Premul));
    using var c = new SKCanvas(bmp);
    c.Clear(SKColors.White);
    var icon = Draw(44);
    c.DrawBitmap(icon, w - 44 - 8, (h - 44) / 2f);
    return bmp;
}

// 24-bit bottom-up BMP (what NSIS MUI expects).
static void WriteBmp(string path, SKBitmap bmp)
{
    int w = bmp.Width, h = bmp.Height, row = (w * 3 + 3) & ~3, size = 54 + row * h;
    using var f = new BinaryWriter(File.Create(path));
    f.Write((byte)'B'); f.Write((byte)'M'); f.Write(size); f.Write(0); f.Write(54);
    f.Write(40); f.Write(w); f.Write(h); f.Write((short)1); f.Write((short)24); f.Write(0); f.Write(row * h);
    f.Write(2835); f.Write(2835); f.Write(0); f.Write(0);
    var pad = new byte[row - w * 3];
    for (int y = h - 1; y >= 0; y--)
    {
        for (int x = 0; x < w; x++)
        {
            var px = bmp.GetPixel(x, y);
            // composite on white
            float a = px.Alpha / 255f;
            f.Write((byte)(px.Blue * a + 255 * (1 - a)));
            f.Write((byte)(px.Green * a + 255 * (1 - a)));
            f.Write((byte)(px.Red * a + 255 * (1 - a)));
        }
        f.Write(pad);
    }
}

static void WriteIco(string path, List<(int Size, byte[] Png)> images)
{
    using var f = new BinaryWriter(File.Create(path));
    f.Write((short)0); f.Write((short)1); f.Write((short)images.Count);
    int offset = 6 + 16 * images.Count;
    foreach (var (s, png) in images)
    {
        f.Write((byte)(s >= 256 ? 0 : s)); f.Write((byte)(s >= 256 ? 0 : s));
        f.Write((byte)0); f.Write((byte)0);
        f.Write((short)1); f.Write((short)32);
        f.Write(png.Length); f.Write(offset);
        offset += png.Length;
    }
    foreach (var (_, png) in images) f.Write(png);
}
