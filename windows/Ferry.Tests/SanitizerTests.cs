using System.Text;
using Ferry.Core;

namespace Ferry.Tests;

public class SanitizerTests
{
    static string One(string wire) => Assert.Single(Sanitizer.Components(wire));

    [Fact]
    public void SpecCasesFromFerryPySelftest()
    {
        Assert.Equal(["evil.txt"], Sanitizer.Components("../../evil.txt"));
        Assert.Equal("bad_na_me_.txt", One("bad:na\\me\x01.txt"));
        Assert.Equal(["file"], Sanitizer.Components("/../.././"));
        Assert.Equal(["file"], Sanitizer.Components(""));
        Assert.Equal(["file"], Sanitizer.Components(null));
        var longName = One(new string('é', 300) + ".txt");
        Assert.Equal(new string('é', 100), longName);
        Assert.Equal(200, Encoding.UTF8.GetByteCount(longName));
    }

    [Fact]
    public void FolderStructureIsKept()
    {
        Assert.Equal(["Photos", "2024", "IMG_001.jpg"], Sanitizer.Components("Photos//2024/./IMG_001.jpg"));
        Assert.Equal(["a", "b"], Sanitizer.Components("a/../b"));   // ".." is dropped, never climbs
    }

    [Theory]
    [InlineData("a<b>c:d\"e|f?g*h\\i.txt", "a_b_c_d_e_f_g_h_i.txt")]
    [InlineData("tab\there.txt", "tab_here.txt")]
    [InlineData("nul\0byte", "nul_byte")]
    [InlineData("del\u007f.txt", "del_.txt")]
    [InlineData("what?.txt", "what_.txt")]
    [InlineData("star*.txt", "star_.txt")]
    [InlineData("pipe|.txt", "pipe_.txt")]
    [InlineData("naïve café ✓.txt", "naïve café ✓.txt")]
    [InlineData("📷 photo.jpg", "📷 photo.jpg")]
    public void WindowsInvalidCharactersBecomeUnderscore(string wire, string expected) => Assert.Equal(expected, One(wire));

    [Theory]
    [InlineData("photo‮txt.exe", "photo_txt.exe")]
    [InlineData("a‎b‏.txt", "a_b_.txt")]
    [InlineData("x⁦y⁩.pdf", "x_y_.pdf")]
    public void BidiControlsCannotDisguiseExtensions(string wire, string expected) => Assert.Equal(expected, One(wire));

    [Theory]
    [InlineData("trailing.", "trailing")]
    [InlineData("trailing...", "trailing")]
    [InlineData("spaces   ", "spaces")]
    [InlineData("mixed. . .", "mixed")]
    [InlineData(" leading space kept", " leading space kept")]
    [InlineData(".hidden", ".hidden")]
    public void TrailingDotsAndSpacesAreStripped(string wire, string expected) => Assert.Equal(expected, One(wire));

    [Fact]
    public void OnlyDotsOrSpacesDisappear()
    {
        Assert.Equal(["file"], Sanitizer.Components("..."));
        Assert.Equal(["file"], Sanitizer.Components("   "));
        Assert.Equal(["x"], Sanitizer.Components(". . ./x"));
    }

    [Theory]
    [InlineData("CON", "CON_")]
    [InlineData("con", "con_")]
    [InlineData("con.txt", "con_.txt")]
    [InlineData("CON.txt", "CON_.txt")]
    [InlineData("CON ", "CON_")]
    [InlineData("NUL", "NUL_")]
    [InlineData("nul", "nul_")]
    [InlineData("PRN.log", "PRN_.log")]
    [InlineData("aux.tar.gz", "aux_.tar.gz")]
    [InlineData("COM1", "COM1_")]
    [InlineData("com9.dat", "com9_.dat")]
    [InlineData("LPT9", "LPT9_")]
    [InlineData("lpt1.txt", "lpt1_.txt")]
    [InlineData("COM¹", "COM¹_")]
    [InlineData("CONIN$", "CONIN$_")]
    public void ReservedDeviceNamesGetUnderscore(string wire, string expected) => Assert.Equal(expected, One(wire));

    [Theory]
    [InlineData("CONSOLE")]
    [InlineData("COM10")]
    [InlineData("LPT0")]
    [InlineData("COM0")]
    [InlineData("icon.txt")]
    [InlineData("auxiliary.txt")]
    [InlineData("my con.txt")]
    public void SimilarNamesAreNotReserved(string wire) => Assert.Equal(wire, One(wire));

    [Fact]
    public void ReservedNameInsideFolder()
    {
        Assert.Equal(["CON_", "nul_.txt"], Sanitizer.Components("CON/nul.txt"));
    }

    [Fact]
    public void LoneSurrogatesBecomeUnderscore()
    {
        Assert.Equal("_x", One("\ud800x"));
        Assert.Equal("a_", One("a\udc00"));
        Assert.Equal("ok😀", One("ok😀"));   // a valid pair survives
    }

    [Fact]
    public void TrimNeverSplitsCodePoints()
    {
        var s = One(new string('a', 199) + "😀😀");
        Assert.Equal(new string('a', 199), s);
        Assert.True(Encoding.UTF8.GetByteCount(One(string.Concat(Enumerable.Repeat("日", 100)))) <= 200);
    }

    [Fact]
    public void SplitExtensionMatchesPython()
    {
        Assert.Equal(("photo", ".jpg"), Sanitizer.SplitExtension("photo.jpg"));
        Assert.Equal(("archive.tar", ".gz"), Sanitizer.SplitExtension("archive.tar.gz"));
        Assert.Equal((".bashrc", ""), Sanitizer.SplitExtension(".bashrc"));
        Assert.Equal(("..x", ""), Sanitizer.SplitExtension("..x"));
        Assert.Equal(("noext", ""), Sanitizer.SplitExtension("noext"));
    }

    [Fact]
    public void FitPathKeepsFullPathUnderLimitAndKeepsExtension()
    {
        var root = "C:\\Users\\SomeoneWithALongName\\Downloads\\Ferry";
        var parts = new List<string> { new('d', 120), new('e', 120), new string('f', 150) + ".jpeg" };
        var fit = Sanitizer.FitPath(root, parts);
        int len = root.Length + fit.Sum(p => p.Length + 1);
        Assert.True(len <= Sanitizer.MaxPathChars, $"length {len}");
        Assert.EndsWith(".jpeg", fit[^1]);
        Assert.Equal(3, fit.Count);
        Assert.All(fit, p => Assert.NotEmpty(p));
    }

    [Fact]
    public void FitPathLeavesShortPathsAlone()
    {
        var parts = new List<string> { "proj", "a.txt" };
        Assert.Equal(parts, Sanitizer.FitPath("C:\\Users\\me\\Downloads\\Ferry", parts));
    }

    [Fact]
    public void FitPathDoesNotSplitSurrogatesOrEndWithDot()
    {
        var root = new string('r', 100);
        var parts = new List<string> { string.Concat(Enumerable.Repeat("😀.", 60)), "x.txt" };
        var fit = Sanitizer.FitPath(root, parts);
        foreach (var p in fit)
        {
            Assert.False(char.IsHighSurrogate(p[^1]));
            Assert.False(p.EndsWith('.') || p.EndsWith(' '));
        }
        Assert.True(root.Length + fit.Sum(p => p.Length + 1) <= Sanitizer.MaxPathChars);
    }
}

public class DestinationResolverTests : IDisposable
{
    readonly string _root = Path.Combine(Path.GetTempPath(), "ferry-test-" + Guid.NewGuid().ToString("N"));

    public DestinationResolverTests() => Directory.CreateDirectory(_root);
    public void Dispose() { try { Directory.Delete(_root, true); } catch { } }

    string Rel(string p) => Path.GetRelativePath(_root, p).Replace(Path.DirectorySeparatorChar, '/');

    [Fact]
    public void FileCollisionsGetNumberedSuffix()
    {
        File.WriteAllText(Path.Combine(_root, "dup.txt"), "pre-existing");
        var r = new DestinationResolver(_root);
        var d1 = r.Destination("dup.txt");
        Assert.Equal("dup (1).txt", Rel(d1));
        File.WriteAllText(d1, "x");
        Assert.Equal("dup (2).txt", Rel(r.Destination("dup.txt")));
        Assert.Equal("pre-existing", File.ReadAllText(Path.Combine(_root, "dup.txt")));
    }

    [Fact]
    public void FolderCollisionResolvedOncePerTransfer()
    {
        Directory.CreateDirectory(Path.Combine(_root, "proj"));
        var r = new DestinationResolver(_root);
        Assert.Equal("proj (1)/a.txt", Rel(r.Destination("proj/a.txt")));
        Assert.Equal("proj (1)/sub/b.bin", Rel(r.Destination("proj/sub/b.bin")));
        Assert.Equal(Path.Combine(_root, "proj (1)"), Assert.Single(r.TopLevelItems));
        // A new transfer of the same folder gets its own folder.
        var r2 = new DestinationResolver(_root);
        Assert.Equal("proj (2)/a.txt", Rel(r2.Destination("proj/a.txt")));
    }

    [Theory]
    [InlineData("../../x")]
    [InlineData("/etc/passwd")]
    [InlineData("C:\\Windows\\x")]
    [InlineData("..\\..\\x")]
    [InlineData("a/../../../../x")]
    [InlineData("./../.")]
    public void NeverEscapesRoot(string wire)
    {
        var r = new DestinationResolver(_root);
        var d = r.Destination(wire);
        Assert.True(DestinationResolver.IsInside(Path.GetFullPath(d), Path.GetFullPath(_root)), d);
    }

    [Fact]
    public void PartialDirNameCannotBeTargeted()
    {
        var r = new DestinationResolver(_root);
        Assert.StartsWith("_ferry-partial/", Rel(r.Destination(".ferry-partial/abc/0.part")));
    }

    [Fact]
    public void CommitNeverOverwrites()
    {
        var r = new DestinationResolver(_root);
        var final = r.Destination("f.txt");
        var p1 = DestinationResolver.PartialPath(final);
        using (var fs = DestinationResolver.CreatePartial(p1)) fs.Write("one"u8);
        File.WriteAllText(final, "someone else got here first");
        var saved = r.Commit(p1, final);
        Assert.Equal("f (1).txt", Rel(saved));
        Assert.Equal("one", File.ReadAllText(saved));
        Assert.Equal("someone else got here first", File.ReadAllText(final));
        Assert.False(File.Exists(p1));
        Assert.StartsWith(".", Path.GetFileName(p1));
        Assert.EndsWith(DestinationResolver.PartialSuffix, p1);
    }
}
