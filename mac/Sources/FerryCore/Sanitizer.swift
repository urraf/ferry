import Darwin
import Foundation

/// Implements the receiver storage rules of PROTOCOL.md (sanitizing names and collision handling).
public enum Sanitizer {
    public static let maxComponentBytes = 200

    /// Splits a wire name into safe path components. Never returns an empty array.
    public static func components(_ name: String) -> [String] {
        var parts: [String] = []
        // Split on the '/' code point (not on grapheme clusters: "/\u{301}" is a single
        // Character in Swift and would otherwise survive inside a component).
        for raw in name.unicodeScalars.split(separator: "/", omittingEmptySubsequences: true) {
            var view = String.UnicodeScalarView(); view.append(contentsOf: raw)
            let c = String(view)
            if c == "." || c == ".." { continue }
            var cleaned = String.UnicodeScalarView()
            for u in c.unicodeScalars {
                // '/' cannot appear here any more; mapping it anyway is defense in depth.
                if u == "\\" || u == ":" || u == "/" || u.value < 32 || u.value == 127 {
                    cleaned.append("_")
                } else {
                    cleaned.append(u)
                }
            }
            let trimmed = trimUTF8(String(cleaned), maxBytes: maxComponentBytes)
            if trimmed.isEmpty || trimmed == "." || trimmed == ".." { continue }
            parts.append(trimmed)
        }
        return parts.isEmpty ? ["file"] : parts
    }

    /// Truncates to at most `maxBytes` of UTF-8 without splitting a scalar.
    public static func trimUTF8(_ s: String, maxBytes: Int) -> String {
        if s.utf8.count <= maxBytes { return s }
        var out = String.UnicodeScalarView()
        var used = 0
        for u in s.unicodeScalars {
            let n = String(u).utf8.count
            if used + n > maxBytes { break }
            used += n
            out.append(u)
        }
        return String(out)
    }

    /// `lexists` — true for files, folders and (even dangling) symlinks.
    public static func exists(_ url: URL) -> Bool { exists(path: url.path) }

    public static func exists(path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0
    }

    /// Joins with plain string concatenation. (Foundation's URL path APIs convert names to
    /// decomposed Unicode, which would change the bytes of names like "naïve" on disk.)
    public static func join(_ dir: String, _ name: String) -> String {
        // Scalar-level check: `hasSuffix` compares grapheme clusters, and a name starting
        // with a combining mark would merge with the '/'.
        dir.unicodeScalars.last == "/" ? dir + name : dir + "/" + name
    }

    /// Splits "photo.jpg" → ("photo", ".jpg") like Python's os.path.splitext (leading dots don't count).
    public static func splitExtension(_ name: String) -> (String, String) {
        let scalars = Array(name.unicodeScalars)
        // Split only if a non-dot character precedes the last dot.
        guard let dot = scalars.lastIndex(of: "."),
              scalars[0..<dot].contains(where: { $0 != "." }) else { return (name, "") }
        var stem = String.UnicodeScalarView(); stem.append(contentsOf: scalars[0..<dot])
        var ext = String.UnicodeScalarView(); ext.append(contentsOf: scalars[dot...])
        return (String(stem), String(ext))
    }

    /// Returns a name in `dir` that does not exist yet: `photo.jpg` → `photo (1).jpg` → `photo (2).jpg` …
    public static func uniqueName(in dir: URL, _ name: String, isDirectory: Bool = false) -> String {
        uniqueName(inPath: dir.path, name, isDirectory: isDirectory)
    }

    public static func uniqueName(inPath dir: String, _ name: String, isDirectory: Bool = false) -> String {
        if !exists(path: join(dir, name)) { return name }
        let (stem, ext) = isDirectory ? (name, "") : splitExtension(name)
        var i = 1
        while true {
            let candidate = "\(stem) (\(i))\(ext)"
            if !exists(path: join(dir, candidate)) { return candidate }
            i += 1
        }
    }
}

/// Resolves destination paths for the files of a single incoming offer.
/// Top-level folders get collision handling once per transfer; all files of that
/// offer go under the same resolved folder. Paths are plain strings so received
/// names keep their exact bytes (Unicode normalization included).
public final class DestinationResolver {
    public let root: URL
    /// Absolute path of the download folder, without a trailing slash.
    public let rootPath: String
    private var topFolders: [String: String] = [:]
    /// Sanitized top folder → resolved name. Persisted by resumable transfers so all files of
    /// one transfer land in the same folder even across reconnects.
    public var topFolderMap: [String: String] {
        get { topFolders }
        set {
            // Only accept single, safe components (the map may come from a state file).
            topFolders = newValue.filter { k, v in
                Sanitizer.components(k) == [k] && Sanitizer.components(v) == [v] && v != FerryV11.partialDirName
            }
        }
    }
    private var topLevelPaths: [String] = []
    /// Top-level items created by this transfer (for "Show in Finder").
    public var topLevelItems: [URL] { topLevelPaths.map { URL(fileURLWithPath: $0) } }

    public init(root: URL) {
        self.root = root.standardizedFileURL
        var p = self.root.path
        while p.utf8.count > 1 && p.unicodeScalars.last == "/" { p.unicodeScalars.removeLast() }
        rootPath = p
    }

    /// Returns the final file path for `wireName` (free at the time of the call), creating
    /// intermediate folders. Write to `partialPath(for:)` and move it into place with `commit`.
    public func destination(for wireName: String) throws -> String {
        var parts = Sanitizer.components(wireName)
        // The resume store lives in `<root>/.ferry-partial`; a sender must never write into it.
        if parts[0] == FerryV11.partialDirName { parts[0] = "_" + parts[0].dropFirst() }
        if parts.count == 1 {
            return try child(rootPath, Sanitizer.uniqueName(inPath: rootPath, parts[0]))
        }
        let top: String
        if let t = topFolders[parts[0]] {
            top = t
            if topLevelPaths.isEmpty || !topLevelPaths.contains(where: { $0.utf8.elementsEqual(Sanitizer.join(rootPath, t).utf8) }) {
                // Restored from a resume state: make sure it is still a real folder.
                let p = try child(rootPath, t)
                if mkdir(p, 0o755) != 0 && errno != EEXIST {
                    throw FerryError.local("Cannot create folder \(t): \(String(cString: strerror(errno)))")
                }
                guard PartialStore.isRealDirectory(p) else { throw FerryError.local("\(t) exists and is not a folder") }
                topLevelPaths.append(p)
            }
        } else {
            top = try claimTopFolder(parts[0])
            topFolders[parts[0]] = top
            topLevelPaths.append(try child(rootPath, top))
        }
        var dir = try child(rootPath, top)
        for p in parts[1..<(parts.count - 1)] {
            dir = try child(dir, p)
            if mkdir(dir, 0o755) != 0 && errno != EEXIST {
                throw FerryError.local("Cannot create folder \(p): \(String(cString: strerror(errno)))")
            }
            // Never follow something that is not a real folder (e.g. a planted symlink).
            var st = stat()
            guard lstat(dir, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
                throw FerryError.local("\(p) exists and is not a folder")
            }
        }
        return try child(dir, Sanitizer.uniqueName(inPath: dir, parts[parts.count - 1]))
    }

    /// Atomically creates a fresh top-level folder (`proj`, `proj (1)`, …) so two
    /// concurrent transfers of the same folder never merge.
    private func claimTopFolder(_ name: String) throws -> String {
        for _ in 0..<10_000 {
            let candidate = Sanitizer.uniqueName(inPath: rootPath, name, isDirectory: true)
            if mkdir(try child(rootPath, candidate), 0o755) == 0 { return candidate }
            if errno != EEXIST {
                throw FerryError.local("Cannot create \(candidate): \(String(cString: strerror(errno)))")
            }
        }
        throw FerryError.local("Cannot create a folder named \(name)")
    }

    /// Suffix of in-progress files. A leftover one (crash, power loss) is never mistaken for a complete file.
    public static let partialSuffix = ".ferrypart"

    /// Hidden temp file next to `final` that receives the bytes.
    public func partialPath(for final: String) -> String {
        let (dir, name) = Self.split(final)
        let tag = String(UInt32.random(in: 0...UInt32.max), radix: 16)
        let base = Sanitizer.trimUTF8(name, maxBytes: Sanitizer.maxComponentBytes)
        return Sanitizer.join(dir, ".\(base).\(tag)\(Self.partialSuffix)")
    }

    /// Moves a fully written temp file to its final name without ever overwriting
    /// anything; if the name was taken meanwhile, the next free `name (n).ext` is used.
    @discardableResult
    public func commit(_ partial: String, to final: String) throws -> String {
        let (dir, name) = Self.split(final)
        var target = final
        for _ in 0..<10_000 {
            var ok = renamex_np(partial, target, UInt32(RENAME_EXCL)) == 0
            if !ok && (errno == ENOTSUP || errno == EINVAL) {
                // Volumes without exclusive rename (some exFAT/SMB): check, then plain rename.
                if Sanitizer.exists(path: target) { errno = EEXIST } else { ok = rename(partial, target) == 0 }
            }
            if ok {
                if dir.utf8.elementsEqual(rootPath.utf8) { topLevelPaths.append(target) }
                return target
            }
            guard errno == EEXIST else {
                throw FerryError.local("Cannot save \(name): \(String(cString: strerror(errno)))")
            }
            target = try child(dir, Sanitizer.uniqueName(inPath: dir, name))
        }
        throw FerryError.local("Cannot save \(name)")
    }

    static func split(_ path: String) -> (String, String) {
        // Split at the last '/' code point (a Character search would miss "/\u{301}").
        let u = path.unicodeScalars
        guard let slash = u.lastIndex(of: "/") else { return ("", path) }
        return (String(u[..<slash]), String(u[u.index(after: slash)...]))
    }

    /// `dir/name` after making sure `name` is a single, safe component — so the result
    /// can never point outside the download folder.
    func child(_ dir: String, _ name: String) throws -> String {
        guard !name.isEmpty, name != ".", name != "..", !name.unicodeScalars.contains("/"),
              !name.unicodeScalars.contains("\0"),
              Self.isInside(dir, rootPath) else {
            throw FerryError.local("refusing to write outside the download folder")
        }
        return Sanitizer.join(dir, name)
    }

    /// Deletes stale `*.ferrypart` files (left by a crash) under `root`, up to `maxDepth`
    /// levels deep, that have not been written to for `olderThan` seconds.
    public static func removeStalePartials(in root: URL, olderThan: TimeInterval = 300, maxDepth: Int = 6) -> Int {
        let fm = FileManager.default
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                                    options: [.skipsPackageDescendants]) else { return 0 }
        var removed = 0
        let cutoff = Date().addingTimeInterval(-olderThan)
        for case let url as URL in e {
            if e.level > maxDepth { e.skipDescendants(); continue }
            if e.level == 1 && url.lastPathComponent == FerryV11.partialDirName { e.skipDescendants(); continue }
            guard url.lastPathComponent.hasPrefix("."), url.lastPathComponent.hasSuffix(partialSuffix) else { continue }
            let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard v?.isRegularFile == true, let m = v?.contentModificationDate, m < cutoff else { continue }
            if (try? fm.removeItem(at: url)) != nil { removed += 1 }
        }
        return removed
    }

    /// Byte-exact containment test (Swift's `==`/`hasPrefix` use Unicode canonical equivalence
    /// and grapheme clusters, which is wrong for file-system paths).
    static func isInside(_ dir: String, _ root: String) -> Bool {
        let d = Array(dir.utf8), r = Array(root.utf8)
        if d == r { return true }
        return d.count > r.count && d.starts(with: r) && d[r.count] == UInt8(ascii: "/")
    }
}
