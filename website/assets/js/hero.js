/* Hero animation: files fly between random pairs of devices, with Accept toast → progress ring → ✓.
   Pauses off-screen and in background tabs; shows a still frame for prefers-reduced-motion. */
(function () {
  "use strict";
  var svg = document.getElementById("hero-scene");
  if (!svg || !svg.querySelector) return;
  var NS = "http://www.w3.org/2000/svg";
  var reduceMQ = window.matchMedia ? matchMedia("(prefers-reduced-motion: reduce)") : { matches: false };

  var DEVICES = [
    { id: "mac", el: "dev-mac", name: "Studio Mac", desktop: true, c: [100, 52] },
    { id: "pc", el: "dev-pc", name: "Office PC", desktop: true, c: [85, 52] },
    { id: "a", el: "dev-a", name: "Mia's phone", desktop: false, c: [37, 70] },
    { id: "b", el: "dev-b", name: "Sam's phone", desktop: false, c: [37, 70] }
  ];
  var LAYOUTS = {
    wide: { vb: [640, 480], net: [320, 236], pos: { mac: [28, 40], pc: [440, 34], a: [118, 286], b: [448, 286] } },
    narrow: { vb: [420, 512], net: [210, 250], pos: { mac: [8, 34], pc: [242, 30], a: [58, 300], b: [288, 300] } }
  };
  var INK = "#12202F", PAPER = "#FBF8F1";
  var FILES = [
    { k: "photo", label: "photo.jpg", color: "#F2B705", glyph: INK },
    { k: "video", label: "trip.mp4", color: "#FF5B1F", glyph: INK },
    { k: "pdf", label: "notes.pdf", color: "#D9442B", glyph: PAPER },
    { k: "music", label: "song.mp3", color: "#0E7C7B", glyph: PAPER },
    { k: "apk", label: "Notes.apk", color: "#3D7A4E", glyph: PAPER, from: "phone" },
    { k: "folder", label: "Holiday", color: "#4F7CA8", glyph: PAPER, from: "desktop" },
    { k: "link", label: "Link", color: "#12202F", glyph: PAPER },
    { k: "photo", label: "IMG_2041.jpg", color: "#F2B705", glyph: INK },
    { k: "video", label: "clip.mov", color: "#FF5B1F", glyph: INK }
  ];
  // Icons drawn in a 24×24 box centred on 0,0 (white on the coloured tile).
  var ICONS = {
    photo: '<path d="M-6 4.5l4-4 3 3 2.2-2.2L6 4.5" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"/><circle cx="3" cy="-3.5" r="1.7" fill="currentColor"/>',
    video: '<path d="M-3-5v10l8-5Z" fill="currentColor"/>',
    pdf: '<path d="M-4.5-6.5h6l3 3v10h-9Z" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linejoin="round"/><path d="M-2 0h4.5M-2 3h4.5" stroke="currentColor" stroke-width="1.4" stroke-linecap="round"/>',
    music: '<path d="M-1.5 4V-5.5l6-1.5V2.5" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linejoin="round"/><circle cx="-3.6" cy="4.2" r="2.3" fill="currentColor"/><circle cx="2.4" cy="2.7" r="2.3" fill="currentColor"/>',
    apk: '<path d="M0-6.5l6 3.2v6.6L0 6.5l-6-3.2v-6.6Z M-6-3.3 0 0l6-3.3M0 0v6.5" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linejoin="round"/>',
    folder: '<path d="M-6.5-4.5h4.5l1.8 2h6.7v7.5h-13Z" fill="currentColor"/>',
    link: '<path d="M-1.2 2.6l-1.3 1.3a2.6 2.6 0 0 1-3.7-3.7l2.5-2.5a2.6 2.6 0 0 1 3.7 0M1.2-2.6l1.3-1.3a2.6 2.6 0 0 1 3.7 3.7L3.7 2.3a2.6 2.6 0 0 1-3.7 0" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round"/>'
  };

  var defs = svg.querySelector("defs") || el("defs", {}, null); if (!defs.parentNode) svg.insertBefore(defs, svg.firstChild);
  var uid = 0;
  var gTrails = document.getElementById("trails"), gChips = document.getElementById("chips"), gOver = document.getElementById("overlays");
  var layoutName = "wide", L = LAYOUTS.wide, centers = {};
  var transfers = [], clock = 0, last = 0, raf = 0, nextSpawn = 0;
  var onScreen = true, running = false, pairUse = {}, lastPair = "";

  function el(tag, attrs, parent, html) {
    var e = document.createElementNS(NS, tag);
    for (var k in attrs) e.setAttribute(k, attrs[k]);
    if (html) e.innerHTML = html;
    if (parent) parent.appendChild(e);
    return e;
  }
  function devById(id) { for (var i = 0; i < DEVICES.length; i++) if (DEVICES[i].id === id) return DEVICES[i]; }

  /* ---------- layout ---------- */
  function applyLayout(name) {
    layoutName = name; L = LAYOUTS[name];
    svg.setAttribute("viewBox", "0 0 " + L.vb[0] + " " + L.vb[1]);
    document.getElementById("net").setAttribute("transform", "translate(" + L.net[0] + " " + L.net[1] + ")");
    var lines = svg.querySelectorAll("#mesh line");
    DEVICES.forEach(function (d, i) {
      var p = L.pos[d.id];
      document.getElementById(d.el).setAttribute("transform", "translate(" + p[0] + " " + p[1] + ")");
      centers[d.id] = [p[0] + d.c[0], p[1] + d.c[1]];
      var ln = lines[i];
      if (ln) { ln.setAttribute("x1", L.net[0]); ln.setAttribute("y1", L.net[1]); ln.setAttribute("x2", centers[d.id][0]); ln.setAttribute("y2", centers[d.id][1]); }
    });
  }
  function pickLayout() {
    var w = svg.getBoundingClientRect().width || svg.parentNode.clientWidth || 640;
    return w < 520 ? "narrow" : "wide";
  }

  /* ---------- transfers ---------- */
  function choosePair() {
    var busySend = {}, busyRecv = {};
    transfers.forEach(function (t) { busySend[t.from.id] = true; busyRecv[t.to.id] = true; });
    var cands = [], best = Infinity;
    DEVICES.forEach(function (a) {
      DEVICES.forEach(function (b) {
        if (a === b || busySend[a.id] || busyRecv[b.id] || busyRecv[a.id] && busySend[b.id]) return;
        var key = a.id + ">" + b.id;
        if (key === lastPair) return;
        var u = pairUse[key] || 0;
        if (u < best) { best = u; cands = [[a, b]]; } else if (u === best) cands.push([a, b]);
      });
    });
    if (!cands.length) return null;
    var pick = cands[Math.floor(Math.random() * cands.length)];
    var k = pick[0].id + ">" + pick[1].id;
    pairUse[k] = (pairUse[k] || 0) + 1; lastPair = k;
    return pick;
  }
  function chooseFile(from) {
    var busy = transfers.map(function (t) { return t.file.label; });
    var ok = FILES.filter(function (f) {
      if (busy.indexOf(f.label) >= 0) return false;
      if (f.from === "phone") return !from.desktop;
      if (f.from === "desktop") return from.desktop;
      return true;
    });
    return ok[Math.floor(Math.random() * ok.length)];
  }

  function spawn(at, pairOverride, fileOverride) {
    var pair = pairOverride || choosePair();
    if (!pair) return null;
    var from = pair[0], to = pair[1], file = fileOverride || chooseFile(from);
    var p0 = centers[from.id], p1 = centers[to.id];
    var mx = (p0[0] + p1[0]) / 2, my = (p0[1] + p1[1]) / 2;
    var dx = p1[0] - p0[0], dy = p1[1] - p0[1], len = Math.sqrt(dx * dx + dy * dy) || 1;
    var nx = -dy / len, ny = dx / len, bend = (Math.random() < 0.5 ? -1 : 1) * (40 + Math.random() * 50);
    // Pull the curve a little toward the network glow so paths sweep through the middle.
    var cx = mx + nx * bend + (L.net[0] - mx) * 0.35, cy = my + ny * bend + (L.net[1] - my) * 0.35;
    var t = { start: at, from: from, to: to, file: file, p0: p0, p1: p1, c: [cx, cy] };

    var d = "M" + p0[0] + " " + p0[1] + "Q" + cx + " " + cy + " " + p1[0] + " " + p1[1];
    var id = "rm" + (++uid);
    t.mask = el("mask", { id: id, maskUnits: "userSpaceOnUse", x: -50, y: -50, width: L.vb[0] + 100, height: L.vb[1] + 100 }, defs);
    t.maskPath = el("path", { d: d, fill: "none", stroke: "#fff", "stroke-width": 12, "stroke-linecap": "round" }, t.mask);
    t.len = t.maskPath.getTotalLength();
    t.maskPath.setAttribute("stroke-dasharray", t.len + " " + (t.len + 20));
    t.maskPath.setAttribute("stroke-dashoffset", t.len);
    t.trail = el("g", { mask: "url(#" + id + ")" }, gTrails);
    el("path", { "class": "route-base", d: d }, t.trail);
    t.route = el("path", { "class": "route", d: d }, t.trail);
    t.stops = el("g", { opacity: 0 }, gTrails);
    el("circle", { "class": "stop", cx: p0[0], cy: p0[1], r: 6 }, t.stops);
    el("circle", { "class": "stop", cx: p1[0], cy: p1[1], r: 6 }, t.stops);
    t.wake = [];
    for (var w = 0; w < 5; w++) t.wake.push(el("circle", { "class": "wake", r: 3.4 - w * 0.55, opacity: 0 }, gChips));
    t.pulse = el("circle", { "class": "pulse", cx: p0[0], cy: p0[1], r: 20, opacity: 0 }, gOver);

    // file chip
    t.chip = el("g", { opacity: 0 }, gChips);
    el("rect", { "class": "chip-sh", x: -53, y: -14, width: 112, height: 34, rx: 8 }, t.chip);
    el("rect", { "class": "chip-bg", x: -56, y: -17, width: 112, height: 34, rx: 8 }, t.chip);
    el("rect", { "class": "tile", x: -49, y: -11, width: 22, height: 22, rx: 5, fill: file.color }, t.chip);
    el("g", { transform: "translate(-38 0) scale(.92)", color: file.glyph }, t.chip, ICONS[file.k]);
    var tx = el("text", { "class": "chip-text", x: -20, y: 4.5 }, t.chip); tx.textContent = file.label;

    // accept toast
    var c1 = centers[to.id];
    t.toastPos = c1;
    t.toast = el("g", { opacity: 0 }, gOver);
    t.toastIn = el("g", {}, t.toast);
    el("rect", { "class": "toast-sh", x: -71, y: -33, width: 150, height: 74, rx: 10 }, t.toastIn);
    el("rect", { "class": "toast-bg", x: -75, y: -37, width: 150, height: 74, rx: 10 }, t.toastIn);
    el("rect", { "class": "tile", x: -63, y: -27, width: 24, height: 24, rx: 5, fill: file.color }, t.toastIn);
    el("g", { transform: "translate(-51 -15) scale(.95)", color: file.glyph }, t.toastIn, ICONS[file.k]);
    var s1 = el("text", { "class": "toast-sub", x: -31, y: -18 }, t.toastIn); s1.textContent = ("From " + from.name).toUpperCase();
    var s2 = el("text", { "class": "toast-title", x: -31, y: -3 }, t.toastIn); s2.textContent = file.label;
    el("rect", { "class": "t-decline", x: -63, y: 10, width: 60, height: 20, rx: 10 }, t.toastIn);
    var d1 = el("text", { "class": "t-btn-text", x: -33, y: 23.5, "text-anchor": "middle" }, t.toastIn); d1.textContent = "Decline";
    t.accept = el("g", { transform: "translate(33 20)" }, t.toastIn);
    el("rect", { "class": "t-accept", x: -30, y: -10, width: 60, height: 20, rx: 10 }, t.accept);
    var a1 = el("text", { "class": "t-btn-text on", x: 0, y: 3.5, "text-anchor": "middle" }, t.accept); a1.textContent = "Accept";

    // progress ring + check
    var R = 22, C = 2 * Math.PI * R;
    t.ring = el("g", { opacity: 0, transform: "translate(" + c1[0] + " " + c1[1] + ")" }, gOver);
    el("circle", { "class": "ring-bg", r: R }, t.ring);
    t.ringFg = el("circle", { "class": "ring-fg", r: R, transform: "rotate(-90)", "stroke-dasharray": C, "stroke-dashoffset": C }, t.ring);
    el("circle", { "class": "ring-edge", r: R + 3 }, t.ring);
    el("circle", { "class": "ring-edge", r: R - 3 }, t.ring);
    el("g", { transform: "scale(.95)", color: file.glyph }, t.ring, '<rect class="tile" x="-11" y="-11" width="22" height="22" rx="5" fill="' + file.color + '"/>' + ICONS[file.k]);
    t.C = C;
    t.check = el("g", { opacity: 0, transform: "translate(" + c1[0] + " " + c1[1] + ")" }, gOver);
    t.checkIn = el("g", {}, t.check);
    el("circle", { "class": "ok", r: R }, t.checkIn);
    el("path", { d: "M-9 0l6 6 11-12", fill: "none", stroke: PAPER, "stroke-width": 3.4, "stroke-linecap": "round", "stroke-linejoin": "round" }, t.checkIn);
    t.done = el("circle", { "class": "done-ripple", cx: c1[0], cy: c1[1], r: R, opacity: 0 }, gOver);

    transfers.push(t);
    return t;
  }

  function clamp01(x) { return x < 0 ? 0 : x > 1 ? 1 : x; }
  function seg(t, a, b) { return clamp01((t - a) / (b - a)); }
  function easeOut(x) { return 1 - Math.pow(1 - x, 3); }
  function easeInOut(x) { return x < 0.5 ? 4 * x * x * x : 1 - Math.pow(-2 * x + 2, 3) / 2; }
  function back(x) { var c = 1.7; return 1 + (c + 1) * Math.pow(x - 1, 3) + c * Math.pow(x - 1, 2); }

  // Timeline (ms): toast 0-1250 · ring 1150-3300 · chip 1250-3100 · check 3100-4300
  var END = 4400;
  function render(t, ms) {
    // sender pulse
    var pu = seg(ms, 0, 800);
    t.pulse.setAttribute("r", 20 + 30 * easeOut(pu));
    t.pulse.setAttribute("opacity", pu > 0 && pu < 1 ? (0.6 * (1 - pu)).toFixed(3) : 0);

    // toast in → accept press → out
    var tin = seg(ms, 80, 420), tout = seg(ms, 1080, 1260);
    var ts = 0.85 + 0.15 * back(tin) - 0.08 * tout;
    t.toast.setAttribute("opacity", (easeOut(tin) * (1 - tout)).toFixed(3));
    t.toast.setAttribute("transform", "translate(" + t.toastPos[0] + " " + t.toastPos[1] + ") scale(" + ts.toFixed(3) + ")");
    var press = seg(ms, 780, 980), pk = press > 0 && press < 1 ? Math.sin(press * Math.PI) : 0;
    t.accept.setAttribute("transform", "translate(33 20) scale(" + (1 - 0.14 * pk).toFixed(3) + ")");

    // trail
    // route draws itself from sender to receiver, then is wiped away behind the ferry
    var drawIn = easeInOut(seg(ms, 950, 1450)), wipe = easeInOut(seg(ms, 3050, 3650));
    t.maskPath.setAttribute("stroke-dashoffset", (t.len * (1 - drawIn) - (t.len + 20) * wipe).toFixed(1));
    t.route.setAttribute("stroke-dashoffset", (-ms / 45).toFixed(1));
    var so = seg(ms, 950, 1150) * (1 - seg(ms, 3400, 3700));
    t.stops.setAttribute("opacity", so.toFixed(3));

    // chip flight
    var f = seg(ms, 1250, 3100), e = easeInOut(f), u = 1 - e;
    var x = u * u * t.p0[0] + 2 * u * e * t.c[0] + e * e * t.p1[0];
    var y = u * u * t.p0[1] + 2 * u * e * t.c[1] + e * e * t.p1[1];
    var sc = f < 0.15 ? 0.5 + 0.5 * easeOut(f / 0.15) : f > 0.85 ? 1 - 0.55 * ((f - 0.85) / 0.15) : 1;
    var tilt = (t.p1[0] - t.p0[0] > 0 ? 1 : -1) * 5 * Math.sin(f * Math.PI);
    t.chip.setAttribute("opacity", f > 0 && f < 1 ? (f > 0.9 ? (1 - f) / 0.1 : 1).toFixed(3) : 0);
    for (var w = 0; w < t.wake.length; w++) {
      var fw = f - 0.035 * (w + 1), vis = f > 0 && f < 1 && fw > 0;
      if (vis) {
        var ew = easeInOut(fw), uw = 1 - ew;
        t.wake[w].setAttribute("cx", (uw * uw * t.p0[0] + 2 * uw * ew * t.c[0] + ew * ew * t.p1[0]).toFixed(1));
        t.wake[w].setAttribute("cy", (uw * uw * t.p0[1] + 2 * uw * ew * t.c[1] + ew * ew * t.p1[1]).toFixed(1));
      }
      t.wake[w].setAttribute("opacity", vis ? (0.75 - w * 0.14).toFixed(2) : 0);
    }
    t.chip.setAttribute("transform", "translate(" + x.toFixed(1) + " " + y.toFixed(1) + ") rotate(" + tilt.toFixed(2) + ") scale(" + sc.toFixed(3) + ")");

    // progress ring
    var rin = seg(ms, 1150, 1350), rout = seg(ms, 3150, 3300);
    var prog = easeInOut(seg(ms, 1300, 3150));
    t.ring.setAttribute("opacity", (rin * (1 - rout)).toFixed(3));
    t.ringFg.setAttribute("stroke-dashoffset", (t.C * (1 - prog)).toFixed(2));

    // check + ripple
    var cin = seg(ms, 3120, 3420), cout = seg(ms, 4050, 4350);
    t.check.setAttribute("opacity", (cin * (1 - cout)).toFixed(3));
    t.checkIn.setAttribute("transform", "scale(" + (cin > 0 ? (0.4 + 0.6 * back(cin)) : 0.4).toFixed(3) + ")");
    var rp = seg(ms, 3150, 3950);
    t.done.setAttribute("r", (22 + 34 * easeOut(rp)).toFixed(1));
    t.done.setAttribute("opacity", rp > 0 && rp < 1 ? (0.7 * (1 - rp)).toFixed(3) : 0);
  }
  function kill(t) { [t.trail, t.mask, t.stops, t.pulse, t.chip, t.toast, t.ring, t.check, t.done].concat(t.wake).forEach(function (n) { if (n.parentNode) n.parentNode.removeChild(n); }); }
  function clearAll() { transfers.forEach(kill); transfers = []; }

  function tick(now) {
    raf = 0;
    if (!running) return;
    var dt = last ? Math.min(now - last, 60) : 16;
    last = now; clock += dt;
    if (clock >= nextSpawn) {
      spawn(clock);
      nextSpawn = clock + 1100 + Math.random() * 900;
    }
    for (var i = transfers.length - 1; i >= 0; i--) {
      var t = transfers[i], ms = clock - t.start;
      if (ms > END) { kill(t); transfers.splice(i, 1); continue; }
      render(t, ms);
    }
    raf = requestAnimationFrame(tick);
  }

  function update() {
    var should = onScreen && !document.hidden && !reduceMQ.matches;
    svg.classList.toggle("paused", !should);
    if (should && !running) { running = true; last = 0; raf = requestAnimationFrame(tick); }
    else if (!should && running) { running = false; if (raf) cancelAnimationFrame(raf); raf = 0; }
  }

  // A still, composed frame for reduced motion.
  function stillFrame() {
    clearAll();
    var D = {}; DEVICES.forEach(function (d) { D[d.id] = d; });
    var a = spawn(0, [D.mac, D.b], FILES[0]); if (a) render(a, 2150);
    var b = spawn(0, [D.a, D.pc], FILES[6]); if (b) render(b, 600);
    var c = spawn(0, [D.pc, D.a], FILES[5]); if (c) render(c, 3600);
    if (a && b) { a.pulse.setAttribute("opacity", 0); b.pulse.setAttribute("opacity", 0); }
  }

  function start() {
    applyLayout(pickLayout());
    svg.classList.add("live");
    if (reduceMQ.matches) { stillFrame(); return; }
    // Two staggered transfers right away so the scene is busy from the first second.
    clock = 0; nextSpawn = 1400;
    spawn(0); spawn(-500);
    update();
  }

  start();

  if ("IntersectionObserver" in window) {
    new IntersectionObserver(function (es) { onScreen = es[0].isIntersecting; update(); }, { threshold: 0.02 }).observe(svg);
  }
  document.addEventListener("visibilitychange", update);
  var onMotion = function () {
    clearAll();
    if (reduceMQ.matches) { update(); stillFrame(); } else { clock = 0; nextSpawn = 0; update(); }
  };
  if (reduceMQ.addEventListener) reduceMQ.addEventListener("change", onMotion); else if (reduceMQ.addListener) reduceMQ.addListener(onMotion);

  var rt = 0;
  window.addEventListener("resize", function () {
    clearTimeout(rt);
    rt = setTimeout(function () {
      var n = pickLayout();
      if (n !== layoutName) { clearAll(); applyLayout(n); if (reduceMQ.matches) stillFrame(); else nextSpawn = clock; }
    }, 150);
  });
})();
