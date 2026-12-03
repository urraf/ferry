using System.Text;

namespace Ferry.Core;

/// <summary>
/// Receiver storage rules of PROTOCOL.md plus Windows file-name rules:
/// split on '/', drop "", ".", ".."; replace \ : NUL and control characters (and on top, for Windows,
/// &lt; &gt; " | ? *) with '_'; trim each component to ≤ 200 bytes UTF-8; strip trailing dots and
/// spaces; reserved device names (CON, PRN, AUX, NUL, COM1–9, LPT1–9, …) get '_' appended to their
/// base name ("con.txt" → "con_.txt"). If nothing is left, "file".
/// </summary>
public static class Sanitizer
{
    public const int MaxComponentBytes = 200;
    /// <summary>Full destination paths are kept under this many UTF-16 units (Windows MAX_PATH is 260).</summary>
    public const int MaxPathChars = 240;

    static readonly HashSet<string> Reserved = new(StringComparer.OrdinalIgnoreCase)
    {
        "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$",
        "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9", "COM¹", "COM²", "COM³",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9", "LPT¹", "LPT²", "LPT³",
    };

    static bool IsBadChar(int cp) =>
        cp < 32 || cp == 127 || cp is '\\' or ':' or '/' or '<' or '>' or '"' or '|' or '?' or '*'
        // Bidi controls (e.g. U+202E RIGHT-TO-LEFT OVERRIDE) would let "photo\u202Etxt.exe" display as "photoexe.txt".
        || cp is 0x200E or 0x200F or (>= 0x202A and <= 0x202E) or (>= 0x2066 and <= 0x2069);

    /// <summary>Safe path components of a wire name. Never empty.</summary>
    public static List<string> Components(string? name)
    {
        var parts = new List<string>();
        foreach (var raw in (name ?? "").Split('/'))
        {
            if (raw.Length == 0 || raw == "." || raw == "..") continue;
            var c = CleanComponent(raw);
            if (c.Length == 0 || c == "." || c == "..") continue;
            parts.Add(c);
        }
        if (parts.Count == 0) parts.Add("file");
        return parts;
    }

    /// <summary>Sanitizes one component (no '/' handling). May return "".</summary>
    public static string CleanComponent(string raw)
    {
        var sb = new StringBuilder(raw.Length);
        foreach (var r in EnumerateRunesLenient(raw))
            sb.Append(IsBadChar(r.Value) ? "_" : r.ToString());
        var s = TrimUtf8(sb.ToString(), MaxComponentBytes);
        s = s.TrimEnd('.', ' ');
        if (s.Length == 0) return s;
        // Reserved device name: compare the part before the first dot (and Windows ignores trailing spaces there).
        int dot = s.IndexOf('.');
        string baseName = (dot < 0 ? s : s[..dot]).TrimEnd(' ');
        if (Reserved.Contains(baseName))
        {
            string rest = dot < 0 ? "" : s[dot..];
            s = baseName + "_" + rest;
            if (Encoding.UTF8.GetByteCount(s) > MaxComponentBytes)
                s = TrimUtf8(baseName + "_" + rest, MaxComponentBytes).TrimEnd('.', ' ');
        }
        return s;
    }

    /// <summary>Runes of a string; unpaired surrogates become '_'.</summary>
    static IEnumerable<Rune> EnumerateRunesLenient(string s)
    {
        for (int i = 0; i < s.Length;)
        {
            if (Rune.TryGetRuneAt(s, i, out var r))
            {
                yield return r;
                i += r.Utf16SequenceLength;
            }
            else
            {
                yield return new Rune('_');
                i++;
            }
        }
    }

    /// <summary>Truncates to at most <paramref name="maxBytes"/> of UTF-8 without splitting a code point.</summary>
    public static string TrimUtf8(string s, int maxBytes)
    {
        if (Encoding.UTF8.GetByteCount(s) <= maxBytes) return s;
        var sb = new StringBuilder();
        int used = 0;
        foreach (var r in EnumerateRunesLenient(s))
        {
            int n = r.Utf8SequenceLength;
            if (used + n > maxBytes) break;
            used += n;
            sb.Append(r.ToString());
        }
        return sb.ToString();
    }

    /// <summary>Like Python os.path.splitext: "photo.jpg" → ("photo", ".jpg"); leading dots don't count.</summary>
    public static (string Stem, string Ext) SplitExtension(string name)
    {
        int dot = name.LastIndexOf('.');
        if (dot <= 0) return (name, "");
        bool nonDotBefore = false;
        for (int i = 0; i < dot; i++) if (name[i] != '.') { nonDotBefore = true; break; }
        return nonDotBefore ? (name[..dot], name[dot..]) : (name, "");
    }

    /// <summary>True for files, folders and (even dangling) symlinks.</summary>
    public static bool Exists(string path)
    {
        try
        {
            File.GetAttributes(path);   // lstat semantics for dangling links
            return true;
        }
        catch (FileNotFoundException) { return false; }
        catch (DirectoryNotFoundException) { return false; }
        catch (IOException) { return true; }
        catch (UnauthorizedAccessException) { return true; }
    }

    /// <summary>photo.jpg → "photo (1).jpg" → "photo (2).jpg" …: the first name that does not exist in dir.</summary>
    public static string UniqueName(string dir, string name, bool isDirectory = false)
    {
        if (!Exists(Path.Combine(dir, name))) return name;
        var (stem, ext) = isDirectory ? (name, "") : SplitExtension(name);
        for (int i = 1; ; i++)
        {
            var candidate = $"{stem} ({i}){ext}";
            if (!Exists(Path.Combine(dir, candidate))) return candidate;
        }
    }

    /// <summary>
    /// Shortens components so root + components stays within <paramref name="maxChars"/> UTF-16 units.
    /// The file name keeps its extension (if short); directory components shrink first from the deepest,
    /// then the file stem. Components never shrink below a few characters.
    /// </summary>
    public static List<string> FitPath(string root, List<string> parts, int maxChars = MaxPathChars)
    {
        var p = new List<string>(parts);
        int Length() => root.TrimEnd('/', '\\').Length + p.Sum(c => c.Length + 1);
        int excess = Length() - maxChars;
        if (excess <= 0) return p;
        // 1) the file name's stem down to 24 chars
        excess = ShrinkFile(p, excess, 24);
        // 2) directory components, deepest first, down to 12 chars
        for (int i = p.Count - 2; i >= 0 && excess > 0; i--)
            excess = ShrinkAt(p, i, excess, 12);
        // 3) anything further, file stem down to 8
        if (excess > 0) excess = ShrinkFile(p, excess, 8);
        for (int i = p.Count - 2; i >= 0 && excess > 0; i--)
            excess = ShrinkAt(p, i, excess, 4);
        return p;
    }

    static int ShrinkFile(List<string> p, int excess, int minStem)
    {
        int last = p.Count - 1;
        var (stem, ext) = SplitExtension(p[last]);
        if (ext.Length > 16) { stem = p[last]; ext = ""; }
        int canCut = Math.Max(0, stem.Length - minStem);
        int cut = Math.Min(canCut, excess);
        if (cut <= 0) return excess;
        stem = CutChars(stem, stem.Length - cut).TrimEnd('.', ' ');
        if (stem.Length == 0) stem = "_";
        p[last] = stem + ext;
        return excess - cut;
    }

    static int ShrinkAt(List<string> p, int i, int excess, int min)
    {
        int canCut = Math.Max(0, p[i].Length - min);
        int cut = Math.Min(canCut, excess);
        if (cut <= 0) return excess;
        var s = CutChars(p[i], p[i].Length - cut).TrimEnd('.', ' ');
        if (s.Length == 0) s = "_";
        p[i] = s;
        return excess - cut;
    }

    /// <summary>First <paramref name="n"/> UTF-16 units, never splitting a surrogate pair.</summary>
    static string CutChars(string s, int n)
    {
        if (n >= s.Length) return s;
        if (n > 0 && char.IsHighSurrogate(s[n - 1])) n--;
        return s[..n];
    }
}

/// <summary>
/// Resolves destination paths for the files of one incoming offer. Top-level folders get collision
/// handling once per transfer; all files of that offer go under the same resolved folder.
/// </summary>
public sealed class DestinationResolver
{
    public string Root { get; }
    readonly Dictionary<string, string> _tops = new(StringComparer.Ordinal);
    readonly List<string> _topLevelItems = [];

    public DestinationResolver(string root)
    {
        Root = Path.GetFullPath(root).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        if (Root.Length == 0) Root = Path.GetFullPath(root);
    }

    /// <summary>Sanitized top folder → resolved name (persisted by resumable transfers).</summary>
    public Dictionary<string, string> TopFolders
    {
        get => new(_tops);
        set
        {
            _tops.Clear();
            foreach (var (k, v) in value)
                if (Sanitizer.Components(k) is [var kk] && kk == k && Sanitizer.Components(v) is [var vv] && vv == v
                    && v != V11.PartialDirName)
                    _tops[k] = v;
        }
    }

    /// <summary>Top-level files/folders this transfer created (for "Show in folder").</summary>
    public IReadOnlyList<string> TopLevelItems => _topLevelItems;

    /// <summary>The final path for a wire name (free right now), creating intermediate folders.</summary>
    public string Destination(string wireName)
    {
        var parts = Sanitizer.Components(wireName);
        if (string.Equals(parts[0], V11.PartialDirName, StringComparison.OrdinalIgnoreCase))
            parts[0] = "_" + parts[0][1..];
        // Reserve room for " (99)" collision suffixes.
        parts = Sanitizer.FitPath(Root, parts, Sanitizer.MaxPathChars - 6);
        if (parts.Count == 1)
            return Child(Root, Sanitizer.UniqueName(Root, parts[0]));

        if (!_tops.TryGetValue(parts[0], out var top))
        {
            top = Sanitizer.UniqueName(Root, parts[0], isDirectory: true);
            _tops[parts[0]] = top;
        }
        var topPath = Child(Root, top);
        EnsureRealDirectory(topPath);
        if (!_topLevelItems.Contains(topPath)) _topLevelItems.Add(topPath);
        var dir = topPath;
        for (int i = 1; i < parts.Count - 1; i++)
        {
            dir = Child(dir, parts[i]);
            EnsureRealDirectory(dir);
        }
        return Child(dir, Sanitizer.UniqueName(dir, parts[^1]));
    }

    static void EnsureRealDirectory(string dir)
    {
        if (!Directory.Exists(dir))
        {
            if (Sanitizer.Exists(dir)) throw new LocalFileException($"{Path.GetFileName(dir)} exists and is not a folder");
            Directory.CreateDirectory(dir);
        }
        var attr = File.GetAttributes(dir);
        if ((attr & FileAttributes.ReparsePoint) != 0)
            throw new LocalFileException($"{Path.GetFileName(dir)} is a link; refusing to write through it");
    }

    /// <summary>dir/name after making sure name is one safe component inside the root.</summary>
    string Child(string dir, string name)
    {
        if (name.Length == 0 || name == "." || name == ".." || name.IndexOfAny(['/', '\\', '\0']) >= 0)
            throw new LocalFileException("refusing to write outside the download folder");
        var full = Path.GetFullPath(Path.Combine(dir, name));
        if (!IsInside(full, Root)) throw new LocalFileException("refusing to write outside the download folder");
        return full;
    }

    public static bool IsInside(string path, string root)
    {
        var cmp = OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        root = root.TrimEnd(Path.DirectorySeparatorChar);
        return path.Length > root.Length + 1 && path.StartsWith(root, cmp) && path[root.Length] == Path.DirectorySeparatorChar;
    }

    public const string PartialSuffix = ".ferrypart";

    /// <summary>Hidden temp file next to <paramref name="final"/> that receives the bytes (v1 flow).</summary>
    public static string PartialPath(string final)
    {
        var dir = Path.GetDirectoryName(final)!;
        var name = Path.GetFileName(final);
        var tag = Convert.ToHexStringLower(System.Security.Cryptography.RandomNumberGenerator.GetBytes(4));
        int room = Math.Clamp(250 - dir.Length - 1 - (2 + tag.Length + PartialSuffix.Length), 1, 40);
        var stem = name.Length > room ? name[..room] : name;
        if (stem.Length > 0 && char.IsHighSurrogate(stem[^1])) stem = stem[..^1];
        return Path.Combine(dir, $".{stem}.{tag}{PartialSuffix}");
    }

    /// <summary>Creates a hidden partial file (exclusive).</summary>
    public static FileStream CreatePartial(string partialPath)
    {
        var fs = new FileStream(partialPath, FileMode.CreateNew, FileAccess.ReadWrite, FileShare.Read, 0,
            FileOptions.None);
        if (OperatingSystem.IsWindows())
        {
            try { File.SetAttributes(partialPath, FileAttributes.Hidden); } catch { }
        }
        return fs;
    }

    /// <summary>Moves a complete file into place, never overwriting; on collision the next free
    /// "name (n).ext" is used. Returns the final path.</summary>
    public string Commit(string partial, string final)
    {
        var dir = Path.GetDirectoryName(final)!;
        var name = Path.GetFileName(final);
        var target = final;
        for (int attempt = 0; attempt < 10_000; attempt++)
        {
            try
            {
                File.Move(partial, target, overwrite: false);
                if (OperatingSystem.IsWindows())
                {
                    try
                    {
                        var a = File.GetAttributes(target);
                        if ((a & FileAttributes.Hidden) != 0) File.SetAttributes(target, a & ~FileAttributes.Hidden);
                    }
                    catch { }
                }
                if (string.Equals(Path.GetDirectoryName(target), Root, StringComparison.Ordinal))
                    _topLevelItems.Add(target);
                return target;
            }
            catch (IOException) when (Sanitizer.Exists(target) && File.Exists(partial))
            {
                target = Child(dir, Sanitizer.UniqueName(dir, name));
            }
        }
        throw new LocalFileException($"Cannot save {name}");
    }

    /// <summary>Deletes stale "*.ferrypart" files (crash leftovers) not written to for a while.</summary>
    public static int RemoveStalePartials(string root, TimeSpan olderThan, int maxDepth = 6)
    {
        int removed = 0;
        try
        {
            var opts = new EnumerationOptions
            {
                RecurseSubdirectories = true, MaxRecursionDepth = maxDepth, AttributesToSkip = FileAttributes.ReparsePoint,
                IgnoreInaccessible = true,
            };
            var cutoff = DateTime.UtcNow - olderThan;
            foreach (var f in Directory.EnumerateFiles(root, "*" + PartialSuffix, opts))
            {
                if (!Path.GetFileName(f).StartsWith('.')) continue;
                if (f.Contains(Path.DirectorySeparatorChar + V11.PartialDirName + Path.DirectorySeparatorChar)) continue;
                try
                {
                    if (File.GetLastWriteTimeUtc(f) < cutoff) { File.Delete(f); removed++; }
                }
                catch { }
            }
        }
        catch { }
        return removed;
    }
}
