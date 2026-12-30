/* Two small things only: a copy button and a scroll reveal.
   Everything on this page reads fine with JavaScript turned off. */
(function () {
  "use strict";

  // Copy to clipboard.
  var buttons = document.querySelectorAll(".copy-btn");
  Array.prototype.forEach.call(buttons, function (btn) {
    btn.addEventListener("click", function () {
      var target = document.getElementById(btn.getAttribute("data-copy-target"));
      if (!target) return;
      var text = target.textContent.trim();

      var done = function (ok) {
        btn.textContent = ok ? "Copied" : "Copy failed";
        btn.setAttribute("data-copied", ok ? "true" : "false");
        window.setTimeout(function () {
          btn.textContent = "Copy";
          btn.removeAttribute("data-copied");
        }, 2000);
      };

      if (navigator.clipboard && navigator.clipboard.writeText) {
        navigator.clipboard.writeText(text).then(function () { done(true); },
                                                 function () { done(false); });
        return;
      }

      // Older Safari on iOS.
      var ta = document.createElement("textarea");
      ta.value = text;
      ta.setAttribute("readonly", "");
      ta.style.position = "fixed";
      ta.style.opacity = "0";
      document.body.appendChild(ta);
      ta.select();
      var ok = false;
      try { ok = document.execCommand("copy"); } catch (e) { ok = false; }
      document.body.removeChild(ta);
      done(ok);
    });
  });

  // Scroll reveal. Only arms itself when the browser can do it and the
  // visitor has not asked for reduced motion.
  var reduced = window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  if (reduced || !("IntersectionObserver" in window)) return;

  document.documentElement.classList.add("js-reveal");

  var observer = new IntersectionObserver(function (entries) {
    entries.forEach(function (entry) {
      if (entry.isIntersecting) {
        entry.target.classList.add("is-visible");
        observer.unobserve(entry.target);
      }
    });
  }, { rootMargin: "0px 0px -8% 0px", threshold: 0.05 });

  Array.prototype.forEach.call(document.querySelectorAll(".reveal"), function (el) {
    observer.observe(el);
  });
}());
