/* Ferry website: config, theme, nav, OS detection, downloads, gallery, pairings graph, reveal. */
(function () {
  "use strict";
  var doc = document, root = doc.documentElement;
  var C = window.FERRY_CONFIG || {};
  var DL = C.downloads || {};
  var reduceMQ = window.matchMedia ? matchMedia("(prefers-reduced-motion: reduce)") : { matches: false };

  function $(s, el) { return (el || doc).querySelector(s); }
  function $$(s, el) { return Array.prototype.slice.call((el || doc).querySelectorAll(s)); }
  function url(key) { return DL[key] ? (C.downloadBase || "") + DL[key].file : null; }

  /* ---------- Apply config (version, sizes, links, canonical) ---------- */
  function applyConfig() {
    if (C.version) $$("[data-version]").forEach(function (el) { el.textContent = C.version; });
    $$("[data-size]").forEach(function (el) { var d = DL[el.getAttribute("data-size")]; if (d && d.size) el.textContent = d.size; });
    $$("a[data-dl]").forEach(function (a) { var u = url(a.getAttribute("data-dl")); if (u) a.href = u; });
    if (C.repoUrl) {
      $$('a[href^="https://github.com/urraf/ferry"]').forEach(function (a) {
        a.href = a.href.replace("https://github.com/urraf/ferry", C.repoUrl);
      });
    }
    if (C.siteUrl) {
      var base = C.siteUrl.replace(/\/$/, "");
      var can = $('link[rel="canonical"]');
      if (can) can.href = base + new URL(can.href).pathname;
    }
  }

  /* ---------- Theme ---------- */
  function setTheme(t, store) {
    root.setAttribute("data-theme", t);
    var btn = $("#theme-toggle");
    if (btn) btn.setAttribute("aria-label", t === "dark" ? "Switch to light theme" : "Switch to dark theme");
    if (store) { try { localStorage.setItem("ferry-theme", t); } catch (e) {} }
  }
  function initTheme() {
    setTheme(root.getAttribute("data-theme") || "light", false);
    var btn = $("#theme-toggle");
    if (btn) btn.addEventListener("click", function () {
      setTheme(root.getAttribute("data-theme") === "dark" ? "light" : "dark", true);
    });
    if (window.matchMedia) {
      var mq = matchMedia("(prefers-color-scheme: dark)");
      var onChange = function (e) {
        var saved = null; try { saved = localStorage.getItem("ferry-theme"); } catch (x) {}
        if (!saved) setTheme(e.matches ? "dark" : "light", false);
      };
      if (mq.addEventListener) mq.addEventListener("change", onChange); else if (mq.addListener) mq.addListener(onChange);
    }
  }

  /* ---------- Nav ---------- */
  function initNav() {
    var nav = $(".nav"), toggle = $("#menu-toggle"), links = $("#nav-links");
    function close() { nav.classList.remove("open"); toggle.setAttribute("aria-expanded", "false"); toggle.setAttribute("aria-label", "Open menu"); }
    toggle.addEventListener("click", function () {
      var open = !nav.classList.contains("open");
      nav.classList.toggle("open", open);
      toggle.setAttribute("aria-expanded", String(open));
      toggle.setAttribute("aria-label", open ? "Close menu" : "Open menu");
    });
    links.addEventListener("click", function (e) { if (e.target.closest("a")) close(); });
    doc.addEventListener("keydown", function (e) { if (e.key === "Escape" && nav.classList.contains("open")) { close(); toggle.focus(); } });
    doc.addEventListener("click", function (e) { if (nav.classList.contains("open") && !nav.contains(e.target)) close(); });
    var onScroll = function () { nav.classList.toggle("scrolled", window.scrollY > 8); };
    window.addEventListener("scroll", onScroll, { passive: true });
    onScroll();
  }

  /* ---------- OS detection ---------- */
  function detectOS() {
    var ua = navigator.userAgent || "";
    var uad = navigator.userAgentData;
    var plat = (uad && uad.platform) || navigator.platform || "";
    var touch = navigator.maxTouchPoints || 0;
    if (/iPhone|iPod/i.test(ua)) return "iphone";
    if (/iPad/i.test(ua) || (/Mac/i.test(plat) && touch > 1 && !/Android/i.test(ua))) return "ipad";
    if (/Android/i.test(ua) || /Android/i.test(plat)) return "android";
    if (/Windows/i.test(ua) || /Win/i.test(plat)) return "windows";
    if (/CrOS/i.test(ua)) return "chromeos";
    if (/Macintosh|Mac OS X/i.test(ua) || /Mac/i.test(plat)) return "mac";
    if (/Linux|X11/i.test(ua) || /Linux/i.test(plat)) return "linux";
    return "unknown";
  }
  function detectWinArch() {
    var ua = navigator.userAgent || "";
    if (/ARM64|aarch64/i.test(ua)) return Promise.resolve("arm64");
    var uad = navigator.userAgentData;
    if (uad && uad.getHighEntropyValues) {
      return uad.getHighEntropyValues(["architecture"]).then(function (v) {
        return v && /arm/i.test(v.architecture || "") ? "arm64" : "x64";
      }, function () { return "x64"; });
    }
    return Promise.resolve("x64");
  }

  /* ---------- Windows picker ---------- */
  var win = { arch: "x64", kind: "setup" };
  function winKey() { return (win.arch === "arm64" ? "winArm64" : "winX64") + (win.kind === "portable" ? "Portable" : ""); }
  function renderWin() {
    var key = winKey(), d = DL[key] || {};
    var a = $("#win-dl");
    if (!a) return;
    a.setAttribute("data-dl", key);
    if (url(key)) a.href = url(key);
    $("#win-size").textContent = d.size || "";
    $("#win-size").setAttribute("data-size", key);
    $("#win-build").textContent = win.arch === "arm64" ? "ARM64 (Snapdragon and other ARM PCs)" : "x64 (Intel & AMD)";
    $("#win-kind").textContent = win.kind === "portable" ? "Portable .zip (no install)" : "Installer (.exe)";
    $("#win-dl-label").textContent = win.kind === "portable" ? "Download portable .zip" : "Download for Windows";
    $$("#dl-win [data-arch]").forEach(function (b) { b.setAttribute("aria-checked", String(b.getAttribute("data-arch") === win.arch)); b.tabIndex = b.getAttribute("data-arch") === win.arch ? 0 : -1; });
    $$("#dl-win [data-kind]").forEach(function (b) { b.setAttribute("aria-checked", String(b.getAttribute("data-kind") === win.kind)); b.tabIndex = b.getAttribute("data-kind") === win.kind ? 0 : -1; });
  }
  function initWinPicker() {
    $$("#dl-win .seg").forEach(function (seg) {
      var btns = $$("button", seg);
      btns.forEach(function (b, i) {
        b.addEventListener("click", function () {
          if (b.hasAttribute("data-arch")) win.arch = b.getAttribute("data-arch"); else win.kind = b.getAttribute("data-kind");
          renderWin();
        });
        b.addEventListener("keydown", function (e) {
          var dir = (e.key === "ArrowRight" || e.key === "ArrowDown") ? 1 : (e.key === "ArrowLeft" || e.key === "ArrowUp") ? -1 : 0;
          if (!dir) return;
          e.preventDefault();
          var n = btns[(i + dir + btns.length) % btns.length];
          n.click(); n.focus();
        });
      });
    });
    renderWin();
  }

  /* ---------- Hero button ---------- */
  function initHeroButton() {
    var os = detectOS();
    root.setAttribute("data-os", os);
    var btn = $("#hero-dl"), label = $("#hero-dl-label"), sub = $("#hero-dl-sub"), note = $("#os-note");
    var fin = $("#final-dl"), finLabel = $("#final-dl-label");
    var card = null;
    function set(key, text, subText, cardId) {
      if (url(key)) { btn.href = url(key); fin.href = url(key); }
      label.textContent = text; sub.textContent = subText; finLabel.textContent = text;
      card = cardId ? doc.getElementById(cardId) : null;
    }
    if (os === "mac") set("mac", "Download for Mac", "macOS 14+ · Universal · " + (DL.mac || {}).size, "dl-mac");
    else if (os === "android") set("android", "Download for Android", "Android 10+ · APK · " + (DL.android || {}).size, "dl-and");
    else if (os === "windows") {
      set("winX64", "Download for Windows", "Windows 10/11 · x64 installer · " + (DL.winX64 || {}).size, "dl-win");
      detectWinArch().then(function (arch) {
        if (arch !== "arm64") return;
        set("winArm64", "Download for Windows", "Windows 10/11 · ARM64 installer · " + (DL.winArm64 || {}).size, "dl-win");
        win.arch = "arm64"; renderWin();
        var hint = $("#win-arch-hint"); if (hint) hint.textContent = "Your PC looks like ARM64, so that's selected.";
      });
    } else {
      var what = os === "iphone" ? "iPhone" : os === "ipad" ? "iPad" : os === "linux" ? "Linux" : os === "chromeos" ? "Chromebooks" : null;
      label.textContent = "See all downloads"; sub.textContent = "Mac · Windows · Android"; finLabel.textContent = "See all downloads";
      btn.href = "#download"; fin.href = "#download";
      note.textContent = what
        ? "Ferry isn't available for " + what + " yet. Get it for your Mac, Windows PC or Android phone."
        : "Ferry is available for Mac, Windows and Android.";
      note.hidden = false;
    }
    if (card) {
      card.classList.add("mine");
      var b = doc.createElement("span"); b.className = "mine-badge"; b.textContent = "Your device";
      card.appendChild(b);
    }
    return os;
  }

  /* ---------- Gallery tabs ---------- */
  function initTabs(os) {
    var tabs = $$('.tabs [role="tab"]');
    if (!tabs.length) return;
    function select(tab, focus) {
      tabs.forEach(function (t) {
        var on = t === tab;
        t.setAttribute("aria-selected", String(on));
        t.tabIndex = on ? 0 : -1;
        doc.getElementById(t.getAttribute("aria-controls")).hidden = !on;
      });
      if (focus) tab.focus();
    }
    tabs.forEach(function (t, i) {
      t.addEventListener("click", function () { select(t, false); });
      t.addEventListener("keydown", function (e) {
        var n = null;
        if (e.key === "ArrowRight") n = tabs[(i + 1) % tabs.length];
        else if (e.key === "ArrowLeft") n = tabs[(i - 1 + tabs.length) % tabs.length];
        else if (e.key === "Home") n = tabs[0];
        else if (e.key === "End") n = tabs[tabs.length - 1];
        if (n) { e.preventDefault(); select(n, true); }
      });
    });
    var start = os === "windows" ? "tab-win" : os === "android" ? "tab-and" : "tab-mac";
    select(doc.getElementById(start), false);
  }

  /* ---------- Reveal + "playing while visible" ---------- */
  function initObservers() {
    var reveals = $$(".reveal");
    if (!("IntersectionObserver" in window)) {
      reveals.forEach(function (el) { el.classList.add("in"); });
      $$(".mock, .hs").forEach(function (el) { el.classList.add("play"); });
      $$(".feature").forEach(function (el) { el.classList.add("vis"); });
      return;
    }
    // stagger siblings inside grids
    $$(".feature-grid, .steps, .dl-grid").forEach(function (g) {
      $$(".reveal", g).forEach(function (el, i) { el.style.setProperty("--rd", (i % 3) * 0.08 + "s"); });
    });
    var ro = new IntersectionObserver(function (entries) {
      entries.forEach(function (e) {
        if (e.isIntersecting) { e.target.classList.add("in"); ro.unobserve(e.target); }
      });
    }, { rootMargin: "0px 0px -8% 0px", threshold: 0.08 });
    reveals.forEach(function (el) { ro.observe(el); });

    var po = new IntersectionObserver(function (entries) {
      entries.forEach(function (e) {
        var cls = e.target.classList.contains("feature") ? "vis" : "play";
        e.target.classList.toggle(cls, e.isIntersecting);
      });
    }, { threshold: 0.15 });
    $$(".mock, .hs, .feature").forEach(function (el) { po.observe(el); });
  }

  /* ---------- Pairings graph ---------- */
  function initPairs() {
    var svg = $("#pair-graph");
    if (!svg) return;
    var buttons = $$(".pair");
    var edges = {}; $$(".edge", svg).forEach(function (g) { edges[g.getAttribute("data-pair")] = g; });
    var nodes = {}; $$(".node", svg).forEach(function (g) { nodes[g.getAttribute("data-node")] = g; });
    var order = buttons.map(function (b) { return b.getAttribute("data-pair"); });
    var active = null, idx = 0, userUntil = 0, visible = false, raf = 0, t0 = 0, lastCycle = 0;

    function activate(pair) {
      active = pair;
      Object.keys(edges).forEach(function (k) { edges[k].classList.toggle("on", k === pair); });
      var ends = pair.split("-");
      Object.keys(nodes).forEach(function (k) { nodes[k].classList.toggle("on", ends.indexOf(k) >= 0); });
      buttons.forEach(function (b) { b.setAttribute("aria-pressed", String(b.getAttribute("data-pair") === pair)); });
      t0 = performance.now();
      placePackets(0);
    }
    function placePackets(t) {
      var g = edges[active]; if (!g) return;
      var path = $("path", g), len = path.getTotalLength();
      var pk = $$(".pkt", g);
      var p = (t / 1600) % 1;
      var e = p < 0.5 ? 2 * p * p : 1 - Math.pow(-2 * p + 2, 2) / 2;
      var a = path.getPointAtLength(e * len), b = path.getPointAtLength((1 - e) * len);
      pk[0].setAttribute("cx", a.x); pk[0].setAttribute("cy", a.y);
      pk[1].setAttribute("cx", b.x); pk[1].setAttribute("cy", b.y);
    }
    function frame(now) {
      raf = 0;
      if (!visible) return;
      if (!reduceMQ.matches) placePackets(now - t0);
      if (now > userUntil && now - lastCycle > 3200) {
        lastCycle = now; idx = (order.indexOf(active) + 1) % order.length; activate(order[idx]);
      }
      raf = requestAnimationFrame(frame);
    }
    function start() { if (!raf && visible) { lastCycle = performance.now(); raf = requestAnimationFrame(frame); } }

    buttons.forEach(function (b) {
      var go = function () { userUntil = performance.now() + 7000; lastCycle = performance.now(); activate(b.getAttribute("data-pair")); };
      b.addEventListener("click", go);
      b.addEventListener("mouseenter", go);
      b.addEventListener("focus", go);
    });
    activate(order[0]);
    if (reduceMQ.matches) placePackets(400);
    if ("IntersectionObserver" in window) {
      new IntersectionObserver(function (es) {
        visible = es[0].isIntersecting && !doc.hidden;
        if (visible) start();
      }, { threshold: 0.1 }).observe(svg);
      doc.addEventListener("visibilitychange", function () { if (doc.hidden) visible = false; else { visible = true; start(); } });
    }
  }

  function init() {
    applyConfig();
    initTheme();
    initNav();
    var os = initHeroButton();
    initWinPicker();
    initTabs(os);
    initObservers();
    initPairs();
  }
  if (doc.readyState === "loading") doc.addEventListener("DOMContentLoaded", init); else init();
})();
