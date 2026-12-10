// ==UserScript==
// @name         Kronos Timecard - Populate Default Hours
// @namespace    local.kronos.autofill
// @version      0.5
// @description  Adds a "Populate default hours" button; simulates clicks/typing to set EO-Reg1 / 7.5 on Mon-Fri
// @match        *://*/wfcstatic/applications/navigator/html5/dist/emptimecard/*
// @run-at       document-idle
// @grant        none
// ==/UserScript==

(function () {
  'use strict';

  const PAY_CODE = 'EO-Reg1';
  const AMOUNT   = '7.5';
  const WEEKDAYS = /^\s*(Mon|Tue|Wed|Thu|Fri)\b/i;
  const BTN_ID   = 'tm-populate-default-hours';
  const LISTBOX_SEL = '[id^="innerListBoxtemplateeditor"][id$="name"]';
  const SETTLE_MS = 40;   // pause between steps; raise to 100-150 if rows start failing

  const log = (...a) => console.log('[KronosFill]', ...a);
  const sleep = ms => new Promise(r => setTimeout(r, ms));

  async function waitFor(fn, timeout = 2000, interval = 10) {
    const end = Date.now() + timeout;
    while (Date.now() < end) {
      const v = fn();
      if (v) return v;
      await sleep(interval);
    }
    return null;
  }

  // ---------- Event simulation ----------
  function mouse(el, type, detail = 1) {
    const r = el.getBoundingClientRect();
    el.dispatchEvent(new MouseEvent(type, {
      bubbles: true, cancelable: true, view: window, detail, button: 0,
      buttons: type === 'mousedown' ? 1 : 0,
      clientX: r.left + r.width / 2, clientY: r.top + r.height / 2
    }));
  }
  function click(el) {
    mouse(el, 'mousedown'); mouse(el, 'mouseup'); mouse(el, 'click');
  }
  function dblclick(el) {
    mouse(el, 'mousedown', 1); mouse(el, 'mouseup', 1); mouse(el, 'click', 1);
    mouse(el, 'mousedown', 2); mouse(el, 'mouseup', 2); mouse(el, 'click', 2);
    mouse(el, 'dblclick', 2);
  }
  function key(el, type, k, code) {
    el.dispatchEvent(new KeyboardEvent(type, {
      key: k, code: code || k, keyCode: k === 'Enter' ? 13 : 0, which: k === 'Enter' ? 13 : 0,
      bubbles: true, cancelable: true
    }));
  }
  function setNative(input, value) {
    Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(input, value);
  }
  async function typeInto(input, text) {
    input.focus();
    const last = text.slice(-1);
    key(input, 'keydown', last);
    setNative(input, text);
    input.dispatchEvent(new Event('input', { bubbles: true }));
    key(input, 'keyup', last);
    input.dispatchEvent(new Event('change', { bubbles: true }));
  }

  // ---------- Helpers ----------
  const visible = el => el && el.getBoundingClientRect().width > 0 && getComputedStyle(el).display !== 'none' &&
                        getComputedStyle(el).visibility !== 'hidden';
  const getListbox = () => [...document.querySelectorAll(LISTBOX_SEL)].find(visible) || null;
  const gridCell = id => { const c = document.getElementById(id); return c && (c.closest('[role="gridcell"]') || c); };
  const cellText = id => (document.getElementById(id)?.textContent || '').trim();

  // Click, then fall back to double-click, until `isOpen()` returns something truthy.
  async function openEditor(target, isOpen) {
    click(target);
    let r = await waitFor(isOpen, 250);
    if (r) return r;
    dblclick(target);
    return await waitFor(isOpen, 1500);
  }

  // ---------- Pay code ----------
  async function setPayCode(n) {
    const id = `column-name-Row-${n}`;
    if (cellText(id) === PAY_CODE) return true;

    const cell = gridCell(id);
    if (!cell) return false;

    const lb = await openEditor(cell, getListbox);
    if (!lb) { log(`Row ${n}: pay code editor did not open`); return false; }

    const search = lb.querySelector('input.jqx-listbox-filter-input');
    if (search) await typeInto(search, PAY_CODE);

    const item = await waitFor(() =>
      [...lb.querySelectorAll(`.paycode-list-item[title="${PAY_CODE}"]`)].find(visible), 1500);
    if (!item) { log(`Row ${n}: "${PAY_CODE}" not found in list`); key(document.activeElement || document.body, 'keydown', 'Escape'); return false; }

    click(item.closest('.jqx-listitem-element') || item);

    // If the popup is still open, commit with Enter
    if (await waitFor(() => !getListbox(), 250) === null) {
      const t = search || document.activeElement;
      key(t, 'keydown', 'Enter'); key(t, 'keyup', 'Enter');
      await waitFor(() => !getListbox(), 500);
    }

    const ok = await waitFor(() => cellText(id) === PAY_CODE, 1500);
    log(`Row ${n}: pay code ${ok ? 'set' : 'NOT confirmed'}`);
    return !!ok;
  }

  // ---------- Amount ----------
  const findAmountInput = id => {
    const cell = gridCell(id);
    const inCell = cell && cell.querySelector('input');
    if (inCell && visible(inCell)) return inCell;
    const a = document.activeElement;
    return a && a.tagName === 'INPUT' && !a.classList.contains('jqx-listbox-filter-input') && visible(a) ? a : null;
  };

  async function setAmount(n) {
    const id = `column-amount-Row-${n}`;
    if (cellText(id) === AMOUNT) return true;

    const cell = gridCell(id);
    if (!cell) return false;

    const input = await openEditor(cell, () => findAmountInput(id));
    if (!input) { log(`Row ${n}: amount cell did not open an editor (may be read-only or auto-filled)`); return false; }

    input.focus();
    setNative(input, AMOUNT);
    input.dispatchEvent(new Event('input', { bubbles: true }));
    input.dispatchEvent(new Event('change', { bubbles: true }));
    key(input, 'keydown', 'Enter'); key(input, 'keyup', 'Enter');

    const ok = await waitFor(() => cellText(id) === AMOUNT, 1500);
    log(`Row ${n}: amount ${ok ? 'set' : 'NOT confirmed'}`);
    return !!ok;
  }

  // ---------- Main ----------
  let running = false;
  async function populate(btn) {
    if (running) return;
    running = true;
    btn && (btn.disabled = true);
    try {
      const rows = [...document.querySelectorAll('[id^="column-Date-Row-"]')]
        .map(d => ({ n: d.id.match(/Row-(\d+)$/)[1], text: d.textContent.trim() }))
        .filter(r => WEEKDAYS.test(r.text));
      log(`Populating ${rows.length} weekday rows`);

      for (const { n, text } of rows) {
        log(`Row ${n} (${text})`);
        await setPayCode(n);
        await sleep(SETTLE_MS);
        await setAmount(n);
        await sleep(SETTLE_MS);
      }
      log('Done');
    } catch (e) {
      console.error('[KronosFill] Error', e);
    } finally {
      running = false;
      btn && (btn.disabled = false);
    }
  }

  // ---------- Button ----------
  function injectButton() {
    if (document.getElementById(BTN_ID)) return;
    const approve = document.getElementById('timecard.toolbar.timecard.approve');
    if (!approve) return;

    const wrap = document.createElement('div');
    wrap.id = BTN_ID;
    wrap.className = 'widget-button btn-group margin-mini vertical-toolbar shrinkable non-compressible';
    wrap.title = 'Populate default hours';
    wrap.style.display = 'inline-block';
    wrap.innerHTML =
      '<div class="top-bar"><span></span></div>' +
      '<button type="button" class="btn widget-button-icon"><i class="icon-k-add-punch"></i></button>' +
      '<div class="icon-label"><span>Populate default hours</span></div>';

    const btn = wrap.querySelector('button');
    btn.addEventListener('click', e => { e.preventDefault(); e.stopPropagation(); populate(btn); });
    approve.insertAdjacentElement('afterend', wrap);
  }

  injectButton();
  new MutationObserver(injectButton).observe(document.body, { childList: true, subtree: true });
})();
