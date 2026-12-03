/* Runs before first paint: apply saved/system theme and flag JS support (avoids a flash). */
(function () {
  var d = document.documentElement, t = null;
  try { t = localStorage.getItem("ferry-theme"); } catch (e) {}
  if (t !== "light" && t !== "dark") {
    t = window.matchMedia && matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light";
  }
  d.setAttribute("data-theme", t);
  d.className = d.className.replace("no-js", "js");
})();
