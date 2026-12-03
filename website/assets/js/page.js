/* Sub-pages (privacy, 404): theme toggle, mobile menu, version from config. */
(function () {
  "use strict";
  var doc = document, root = doc.documentElement, C = window.FERRY_CONFIG || {};
  function init() {
    if (C.version) Array.prototype.forEach.call(doc.querySelectorAll("[data-version]"), function (el) { el.textContent = C.version; });
    var btn = doc.getElementById("theme-toggle");
    function label() { btn.setAttribute("aria-label", root.getAttribute("data-theme") === "dark" ? "Switch to light theme" : "Switch to dark theme"); }
    if (btn) {
      label();
      btn.addEventListener("click", function () {
        var t = root.getAttribute("data-theme") === "dark" ? "light" : "dark";
        root.setAttribute("data-theme", t); label();
        try { localStorage.setItem("ferry-theme", t); } catch (e) {}
      });
    }
    var nav = doc.querySelector(".nav"), tg = doc.getElementById("menu-toggle");
    if (nav && tg) tg.addEventListener("click", function () {
      var open = !nav.classList.contains("open");
      nav.classList.toggle("open", open);
      tg.setAttribute("aria-expanded", String(open));
      tg.setAttribute("aria-label", open ? "Close menu" : "Open menu");
    });
    if (nav) window.addEventListener("scroll", function () { nav.classList.toggle("scrolled", window.scrollY > 8); }, { passive: true });
  }
  if (doc.readyState === "loading") doc.addEventListener("DOMContentLoaded", init); else init();
})();
