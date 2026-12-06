// Shared mechanical audit, run inside a mock page at 1600x960 (same script for every agent's mock).
// Measures what a script can measure: unnamed controls, rendered text contrast, text below 11px,
// focus-ring presence and frame overflow. It does not judge taste.
() => {
  const lum = c => { const f = v => { v /= 255; return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4); }; return 0.2126 * f(c[0]) + 0.7152 * f(c[1]) + 0.0722 * f(c[2]); };
  const parse = s => { const m = s.match(/rgba?\(([^)]+)\)/); if (!m) return null; const p = m[1].split(/[ ,/]+/).map(Number); return [p[0], p[1], p[2], p.length > 3 ? p[3] : 1]; };
  const over = (fg, bg) => [0, 1, 2].map(i => fg[i] * fg[3] + bg[i] * (1 - fg[3])).concat(1);
  const bgOf = el => { const stack = []; for (let e = el; e; e = e.parentElement) { const c = parse(getComputedStyle(e).backgroundColor); if (c && c[3] > 0) { stack.push(c); if (c[3] === 1) break; } } let out = [0, 0, 0, 1]; for (let i = stack.length - 1; i >= 0; i--) out = over(stack[i], out); return out; };
  const visible = el => { const r = el.getBoundingClientRect(); const s = getComputedStyle(el); return r.width > 0 && r.height > 0 && s.visibility !== "hidden" && s.display !== "none" && +s.opacity > 0.05; };
  const frame = document.querySelector("#app") || document.body;
  const fr = frame.getBoundingClientRect();

  // 1. interactive controls and their accessible names
  const ctl = [...frame.querySelectorAll("button, a[href], input, select, textarea, [role=button], [role=tab], [role=menuitem], [role=slider], [role=switch], [tabindex]")].filter(visible);
  const name = el => (el.getAttribute("aria-label") || (el.getAttribute("aria-labelledby") && document.getElementById(el.getAttribute("aria-labelledby"))?.textContent) || el.getAttribute("title") || el.textContent || el.value || "").trim();
  const unnamed = ctl.filter(el => !name(el)).map(el => el.outerHTML.slice(0, 120));

  // 2. contrast of rendered text (own text nodes only), against the composited background behind it.
  //    Text sitting on a picture or SVG is skipped: its background cannot be read from CSS.
  const fails = {}; let measured = 0, small = {}; let minRatio = 99;
  const walker = document.createTreeWalker(frame, NodeFilter.SHOW_TEXT);
  for (let n = walker.nextNode(); n; n = walker.nextNode()) {
    const t = n.textContent.trim(); if (!t) continue;
    const el = n.parentElement; if (!el || !visible(el) || el.closest("svg")) continue;
    if (el.closest("[data-picture], .picture")) continue;
    const s = getComputedStyle(el); const fg = parse(s.color); if (!fg) continue;
    const bg = bgOf(el); const c = over(fg, bg);
    const a = lum(c), b = lum(bg); const ratio = (Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05);
    const px = parseFloat(s.fontSize); const large = px >= 24 || (px >= 18.66 && +s.fontWeight >= 700);
    measured++; minRatio = Math.min(minRatio, ratio);
    const disabled = el.closest("[disabled], [aria-disabled=true], .locked, .disabled");
    if (ratio < (large ? 3 : 4.5) && !disabled) { const k = `${s.color} on rgb(${bg.slice(0, 3).map(Math.round).join(",")}) ${px}px = ${ratio.toFixed(2)}`; (fails[k] = fails[k] || []).push(t.slice(0, 28)); }
    if (px < 11) (small[px] = small[px] || []).push(t.slice(0, 20));
  }

  // 3. focus ring: is there any :focus-visible rule in the author styles?
  let focusRules = 0;
  for (const sh of document.styleSheets) { try { for (const r of sh.cssRules) if (r.selectorText && r.selectorText.includes(":focus-visible")) focusRules++; } catch (e) {} }

  // 4. frame size and overflow past the frame edge
  const spill = [...frame.querySelectorAll("*")].filter(visible).filter(el => { if (el.closest("svg") && el.tagName !== "svg") return false; const r = el.getBoundingClientRect(); return r.right > fr.right + 1 || r.bottom > fr.bottom + 1 || r.left < fr.left - 1 || r.top < fr.top - 1; }).slice(0, 8).map(el => `${el.tagName.toLowerCase()}${el.id ? "#" + el.id : ""}.${[...el.classList].join(".")}`);

  // 5. hue count on chrome: distinct saturated text/border/background hues outside pictures and SVG
  const hues = new Set();
  for (const el of frame.querySelectorAll("*")) { if (!visible(el) || el.closest("svg")) continue; const s = getComputedStyle(el); for (const v of [s.color, s.backgroundColor, s.borderTopColor]) { const c = parse(v); if (!c || c[3] < 0.5) continue; const mx = Math.max(c[0], c[1], c[2]), mn = Math.min(c[0], c[1], c[2]); if (mx - mn < 60) continue; let h = mx === c[0] ? ((c[1] - c[2]) / (mx - mn)) % 6 : mx === c[1] ? (c[2] - c[0]) / (mx - mn) + 2 : (c[0] - c[1]) / (mx - mn) + 4; hues.add(Math.round(((h * 60 + 360) % 360) / 30) * 30 % 360); } }

  return {
    url: location.search, frame: [Math.round(fr.width), Math.round(fr.height)],
    controls: ctl.length, unnamedControls: unnamed,
    semanticIds: frame.querySelectorAll("[data-sem]").length,
    textRunsMeasured: measured, minContrast: +minRatio.toFixed(2), contrastFailures: fails,
    textBelow11px: small, focusVisibleRules: focusRules, spillPastFrame: spill,
    chromeHueBuckets30deg: [...hues].sort((a, b) => a - b),
  };
}
