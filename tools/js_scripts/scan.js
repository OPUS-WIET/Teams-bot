() => {
  const SEL = 'a, button, input, textarea, select, [role="button"], '
           + '[role="link"], [role="menuitem"], [role="tab"], '
           + '[role="checkbox"], [role="radio"], [role="textbox"], '
           + '[contenteditable="true"], [tabindex]:not([tabindex="-1"])';
  const els = Array.from(document.querySelectorAll(SEL));
  const out = [];
  for (const el of els) {
    const r = el.getBoundingClientRect();
    if (r.width === 0 || r.height === 0) continue;
    // Skip elements not in the viewport (saves noise).
    if (r.bottom < 0 || r.top > window.innerHeight) continue;
    if (r.right < 0 || r.left > window.innerWidth) continue;

    const label =
      (el.getAttribute('aria-label') ||
       el.getAttribute('title') ||
       el.getAttribute('placeholder') ||
       el.textContent ||
       el.value || '').trim().replace(/\s+/g, ' ').slice(0, 120);

    const role = el.getAttribute('role') || el.tagName.toLowerCase();
    out.push({
      label,
      role,
      tag: el.tagName.toLowerCase(),
      type: el.getAttribute('type') || null,
      x: Math.round(r.left),
      y: Math.round(r.top),
      width: Math.round(r.width),
      height: Math.round(r.height),
      center: [Math.round(r.left + r.width / 2),
               Math.round(r.top + r.height / 2)],
      selector: (() => {
        if (el.id) return '#' + CSS.escape(el.id);
        if (el.getAttribute('data-tid')) return '[data-tid="' + el.getAttribute('data-tid') + '"]';
        if (el.getAttribute('data-testid')) return '[data-testid="' + el.getAttribute('data-testid') + '"]';
        return null;
      })(),
    });
  }
  return out;
}
