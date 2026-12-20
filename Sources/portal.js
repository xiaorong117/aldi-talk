(() => {
  'use strict';
  const actions = 'one-button, button, [role="button"], a[href]';
  const dialogs = 'dialog[open], [role="dialog"], [aria-modal="true"], one-dialog, one-modal';
  const normalize = s => (s || '').replace(/\s+/gu, ' ').trim();
  const label = e => normalize(e.getAttribute('aria-label') || e.textContent ||
    e.shadowRoot?.querySelector('button')?.textContent);
  const ownText = e => normalize([...e.childNodes].filter(n => n.nodeType === 3)
    .map(n => n.textContent).join(' '));
  const parent = e => e.assignedSlot || e.parentElement || e.getRootNode()?.host || null;
  const within = (e, root) => {
    for (let p = e; p; p = parent(p)) if (p === root) return true;
    return false;
  };
  function all(root = document) {
    const out = [];
    function visit(node) {
      if (node.nodeType === 1) {
        out.push(node);
        if (node.shadowRoot) visit(node.shadowRoot);
      }
      for (const child of node.children || []) visit(child);
    }
    visit(root);
    return out;
  }
  function visible(e) {
    if (!e.getClientRects().length) return false;
    for (let p = e; p; p = parent(p)) {
      if (p.hidden || p.inert || p.getAttribute('aria-hidden') === 'true') return false;
      const style = getComputedStyle(p);
      if (style.display === 'none' || style.visibility !== 'visible') return false;
    }
    return true;
  }
  function enabled(e) {
    for (let p = e; p; p = parent(p)) {
      if (p.hasAttribute('inverse') || p.hasAttribute('disabled') ||
          p.disabled || p.getAttribute('aria-disabled') === 'true' ||
          p.getAttribute('color') === 'disabled') return false;
    }
    return visible(e) && getComputedStyle(e).pointerEvents !== 'none';
  }
  function usage(s) {
    const m = /^(\d+(?:[,.]\d+)?)\s*(TB|GB|MB|KB|B)$/iu.exec(s);
    if (!m) return /^(Unbegrenzt|Unlimited)$/iu.test(s) ? {display: '∞', gb: null} : null;
    const unit = m[2].toUpperCase();
    const raw = Number(m[1].replace(',', '.'));
    return {display: m[1].replace(',', '.') + ' ' + unit,
      gb: raw * {TB: 1000, GB: 1, MB: .001, KB: .000001, B: .000000001}[unit]};
  }
  function dataCard(elements) {
    const zones = elements.filter(e => /^(Inland|Roaming EU|Inland & EU)$/iu.test(ownText(e) || label(e)));
    const values = elements.map(e => ({e, amount: usage(e.matches('h1,h2,h3,h4,h5,h6,[role="heading"]') ?
      label(e) : ownText(e))})).filter(({e, amount}) => {
        if (!amount || !visible(e)) return false;
        for (let p = e; p; p = parent(p)) if (p.matches(actions)) return false;
        return true;
      }); // exclude the top-up button, which also says "1 GB"
    for (const zone of zones) {
      if (!/^Inland$/iu.test(ownText(zone) || label(zone)) || !visible(zone)) continue;
      for (let box = parent(zone), n = 0; box && n < 14; box = parent(box), n++) {
        if (box === document.body || box === document.documentElement ||
            zones.some(z => !/^Inland$/iu.test(ownText(z) || label(z)) && within(z, box))) break;
        const hits = values.filter(x => within(x.e, box));
        if (hits.length && new Set(hits.map(x => x.amount.display)).size === 1) {
          // A button can be a sibling just outside the immediate balance block.
          let card = box;
          for (let p = parent(box), i = 0; p && i < 3; p = parent(p), i++) {
            if (p === document.body || zones.some(z => !/^Inland$/iu.test(ownText(z) || label(z)) && within(z, p))) break;
            card = p;
          }
          return {amount: hits[0].amount, card};
        }
        if (hits.length) break;
      }
    }
    return null;
  }
  function realButton(e) {
    return e.shadowRoot?.querySelector('button, a[href], [role="button"]') || e;
  }
  function uniqueButtons(elements, qualifies) {
    return [...new Set(elements.filter(e => e.matches(actions) && qualifies(e))
      .filter(e => enabled(e) && enabled(realButton(e))).map(realButton))]
      .filter(e => typeof e.click === 'function');
  }
  function topup(elements, card) {
    return uniqueButtons(elements, e => within(e, card) && /^\+?\s*1\s*GB$/iu.test(label(e))
      && !e.closest('dialog, [role="dialog"]') && (() => {
        const r = e.getBoundingClientRect();
        return r.width > 15 && r.width < 150 && r.height > 15 && r.height < 150;
      })());
  }
  function dialogText(elements, box) {
    return normalize([label(box), ...elements.filter(e => within(e, box) && visible(e))
      .map(ownText)].join(' '));
  }
  function confirmation(elements) {
    const boxes = elements.filter(e => e.matches(dialogs) && visible(e));
    const valid = [];
    for (const box of boxes) {
      const t = dialogText(elements, box);
      if (!/(?:^|[^\d.,])1\s*GB\b/iu.test(t)) continue;
      const costs = [...t.matchAll(/(?:€\s*(\d+(?:[.,]\d+)?)|(\d+(?:[.,]\d+)?)\s*(?:€|EUR\b))/giu)];
      const paid = costs.some(m => Number((m[1] || m[2]).replace(',', '.')) !== 0);
      if (paid || /kostenpflichtig|zahlungspflichtig/iu.test(t)) continue;
      if (!/\b(?:kostenlos(?:e[nrms]?)?|kostenfrei(?:e[nrms]?)?|gratis|ohne\s+Mehrkosten)\b/iu.test(t) && !costs.length) continue;
      valid.push(...uniqueButtons(elements, e => within(e, box) &&
        /^(?:(?:jetzt |kostenlos |jetzt kostenlos |1\s*GB )?(?:buchen|bestätigen|hinzubuchen|aktivieren|nachbuchen)|OK|Ja|Weiter)$/iu.test(label(e))));
    }
    return [...new Set(valid)];
  }

  function refreshSafe(elements) {
    if (elements.some(e => e.matches(dialogs) && visible(e))) return false;
    let active = document.activeElement;
    while (active?.shadowRoot?.activeElement) active = active.shadowRoot.activeElement;
    return !active?.matches('input, textarea, select, [contenteditable]:not([contenteditable="false"])');
  }

  let opened = false;
  let submitted = false;
  globalThis.aldiPage = (action, fixture = false) => {
    const host = location.hostname;
    if (!fixture && location.protocol !== 'https:') return {state: 'unknown'};
    if (!fixture && (host === 'login.alditalk-kundenbetreuung.de' ||
        /\/(?:login|anmelden|signin)(?:\/|$)/iu.test(location.pathname))) return {state: 'login'};
    if (!fixture && (host !== 'www.alditalk-kundenportal.de' ||
        !/^\/portal\/auth\/uebersicht(?:\/|$)/iu.test(location.pathname))) return {state: 'unknown'};
    if (globalThis.aldiCanBook !== true && action !== 'read') return {state: 'unverified'};
    const els = all();
    if (action === 'confirm') {
      if (!opened || submitted) return {state: 'unverified'};
      // The portal can book directly; absence of a dialog is not a failure.
      if (!els.some(e => e.matches(dialogs) && visible(e))) return {state: 'noDialog'};
      const buttons = confirmation(els);
      if (buttons.length !== 1) return {state: 'unverified'};
      submitted = true;
      buttons[0].click();
      return {state: 'submitted'};
    }
    const result = dataCard(els);
    if (!result) {
      const domestic = els.filter(e => /^Inland$/iu.test(ownText(e) || label(e)));
      const values = els.filter(e => e.matches('h1,h2,h3,h4,h5,h6,[role="heading"]') && usage(label(e)));
      return {state: 'loading', diagnostic: `visibility=${document.visibilityState} viewport=${innerWidth}x${innerHeight} domestic=${domestic.length}/${domestic.filter(visible).length} amounts=${values.length}/${values.filter(visible).length}`};
    }
    const buttons = topup(els, result.card);
    if (action === 'open' && !opened && !submitted && result.amount.gb !== null &&
        result.amount.gb < 1 && buttons.length === 1 && !els.some(e => e.matches(dialogs) && visible(e))) {
      opened = true;
      buttons[0].click();
      return {state: 'opened'};
    }
    if (action === 'open') return {state: 'notOpened'};
    return {state: 'ok', ...result.amount, eligible: buttons.length === 1, refreshSafe: refreshSafe(els)};
  };
})();
