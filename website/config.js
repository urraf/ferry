/*
 * Ferry website configuration: the ONE place to change version, sizes, links and the site URL.
 *
 * The page reads this file at runtime, so download buttons, sizes and the version update as soon
 * as this file is deployed. Search engines and link previews read the static HTML instead, so after
 * editing, also run (from the website folder):
 *
 *     node scripts/sync-config.mjs
 *
 * It rewrites the static copies (canonical/Open Graph URLs, sitemap, robots.txt, JSON-LD, download
 * links and sizes) in every page from the values below. No other build step is needed.
 */
window.FERRY_CONFIG = {
  version: "1.1",

  // Public URL of this site, no trailing slash. Update after the first Vercel deploy
  // (or when a custom domain is added), then run the sync script.
  siteUrl: "https://ferry-urraf.vercel.app",

  repoUrl: "https://github.com/urraf/ferry",
  releasesUrl: "https://github.com/urraf/ferry/releases",

  // Files are served by GitHub Releases. "latest/download" always points at the newest release.
  downloadBase: "https://github.com/urraf/ferry/releases/latest/download/",

  downloads: {
    mac:              { file: "Ferry-mac.dmg",                    size: "5 MB" },
    winX64:           { file: "Ferry-windows-setup.exe",          size: "42 MB" },
    winArm64:         { file: "Ferry-windows-arm64-setup.exe",    size: "40 MB" },
    winX64Portable:   { file: "Ferry-windows-portable.zip",       size: "43 MB" },
    winArm64Portable: { file: "Ferry-windows-arm64-portable.zip", size: "41 MB" },
    android:          { file: "Ferry-android.apk",                size: "3 MB" }
  }
};
