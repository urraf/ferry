#!/usr/bin/env node
// Copies values from config.js into the static files (for search engines, link previews and no-JS visitors).
// Usage, from the website folder:  node scripts/sync-config.mjs
import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";
import { fileURLToPath } from "node:url";

const dir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const sandbox = { window: {} };
vm.runInNewContext(fs.readFileSync(path.join(dir, "config.js"), "utf8"), sandbox);
const C = sandbox.window.FERRY_CONFIG;
if (!C) throw new Error("config.js did not define window.FERRY_CONFIG");
const site = C.siteUrl.replace(/\/$/, "");

// Find the site URL currently baked into the pages (from the canonical link).
const index = fs.readFileSync(path.join(dir, "index.html"), "utf8");
const m = index.match(/<link rel="canonical" href="(https?:\/\/[^"/]+)\/?"/);
const oldSite = m ? m[1] : null;

const files = ["index.html", "privacy.html", "404.html", "robots.txt", "sitemap.xml"];
for (const f of files) {
  const p = path.join(dir, f);
  if (!fs.existsSync(p)) continue;
  let s = fs.readFileSync(p, "utf8");
  const before = s;
  if (oldSite && oldSite !== site) s = s.split(oldSite).join(site);
  // download links:  data-dl="key" href="..."
  s = s.replace(/data-dl="(\w+)" href="[^"]*"/g, (all, key) =>
    C.downloads[key] ? `data-dl="${key}" href="${C.downloadBase}${C.downloads[key].file}"` : all);
  // sizes:  <b data-size="key">5 MB</b>  (also matches when data-size is not the first attribute)
  s = s.replace(/(<(\w+)[^>]*\sdata-size="(\w+)"[^>]*>)[^<]*(<\/\2>)/g, (all, open, tag, key, close) =>
    C.downloads[key] ? `${open}${C.downloads[key].size}${close}` : all);
  // version text and JSON-LD
  s = s.replace(/(<(\w+)[^>]*\sdata-version[^>]*>)[^<]*(<\/\2>)/g, `$1${C.version}$3`);
  s = s.replace(/("softwareVersion":\s*")[^"]*(")/g, `$1${C.version}$2`);
  if (s !== before) { fs.writeFileSync(p, s); console.log("updated", f); }
}
console.log(`site ${site} · version ${C.version}` + (oldSite && oldSite !== site ? ` (was ${oldSite})` : ""));
