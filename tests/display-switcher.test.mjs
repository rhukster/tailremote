import test from 'node:test';
import assert from 'node:assert/strict';
import {
  MAX_INLINE_DISPLAYS,
  formatDisplayTooltip,
  installDisplaySwitcher,
  shouldShowInlineSwitcher,
} from '../web/display-switcher.js';

function createElement(tag) {
  const attrs = new Map();
  const classes = new Set();
  const el = {
    tagName: tag.toUpperCase(),
    children: [],
    dataset: {},
    hidden: false,
    title: '',
    textContent: '',
    type: '',
    onclick: null,
    classList: {
      add: (...names) => names.forEach((n) => classes.add(n)),
      remove: (...names) => names.forEach((n) => classes.delete(n)),
      contains: (name) => classes.has(name),
      toggle: (name, force) => {
        const next = force === undefined ? !classes.has(name) : Boolean(force);
        if (next) classes.add(name);
        else classes.delete(name);
        return next;
      },
    },
    get className() {
      return [...classes].join(' ');
    },
    set className(val) {
      classes.clear();
      for (const part of String(val || '').split(/\s+/)) {
        if (part) classes.add(part);
      }
    },
    setAttribute: (k, v) => {
      if (k === 'class') el.className = v;
      else attrs.set(k, String(v));
    },
    getAttribute: (k) => (k === 'class' ? el.className : attrs.get(k) ?? null),
    removeAttribute: (k) => attrs.delete(k),
    append: (...nodes) => {
      el.children.push(...nodes);
    },
    replaceChildren: (...nodes) => {
      el.children = [...nodes];
    },
    click: () => el.onclick?.(),
  };
  return el;
}

function withFakeDom(fn) {
  const prevDoc = globalThis.document;
  globalThis.document = {
    createElement: (tag) => createElement(tag),
    createElementNS: (_ns, tag) => createElement(tag),
  };
  try {
    return fn();
  } finally {
    globalThis.document = prevDoc;
  }
}

function makeDisplay(index, extra = {}) {
  return {
    id: `disp-${index}`,
    name: extra.name || `Display ${index}`,
    width: extra.width ?? 1920,
    height: extra.height ?? 1080,
    pixelWidth: extra.pixelWidth ?? 1920,
    pixelHeight: extra.pixelHeight ?? 1080,
    isVirtual: Boolean(extra.isVirtual),
  };
}

test('shouldShowInlineSwitcher enforces 2..4 range and phoneViewer exclusion', () => {
  assert.equal(MAX_INLINE_DISPLAYS, 4);
  assert.equal(shouldShowInlineSwitcher([]), false);
  assert.equal(shouldShowInlineSwitcher([makeDisplay(1)]), false);
  assert.equal(shouldShowInlineSwitcher([makeDisplay(1), makeDisplay(2)]), true);
  assert.equal(shouldShowInlineSwitcher([makeDisplay(1), makeDisplay(2), makeDisplay(3), makeDisplay(4)]), true);
  assert.equal(
    shouldShowInlineSwitcher([makeDisplay(1), makeDisplay(2), makeDisplay(3), makeDisplay(4), makeDisplay(5)]),
    false,
  );
  assert.equal(shouldShowInlineSwitcher([makeDisplay(1), makeDisplay(2)], true), false);
});

test('formatDisplayTooltip formats display name and resolution cleanly', () => {
  assert.equal(
    formatDisplayTooltip({ name: 'LG UltraFine 5K Studio Display', width: 2560, height: 1440 }),
    'LG UltraFine 5K Studio Display · 2560 × 1440',
  );
  assert.equal(formatDisplayTooltip({ name: 'DISPLAY1' }), 'DISPLAY1');
});

test('single display keeps inline switcher hidden and toolbar unchanged', () => {
  withFakeDom(() => {
    const toolbar = createElement('nav');
    const container = createElement('div');
    container.hidden = true;
    const items = createElement('div');
    const moreButton = createElement('button');
    const d1 = makeDisplay(1, { name: 'DISPLAY1' });

    const switcher = installDisplaySwitcher({
      toolbar,
      container,
      items,
      moreButton,
      getHost: () => ({ displays: [d1] }),
      getDisplay: () => d1,
      getMoreLabel: () => 'Display & resolution',
    });

    assert.equal(switcher.refresh(), false);
    assert.equal(toolbar.classList.contains('has-quick-displays'), false);
    assert.equal(container.hidden, true);
    assert.equal(items.children.length, 0);
  });
});

test('2-3 displays render flat inline pills with physical/virtual icons, 1-click switch, and chevron popover', () => {
  withFakeDom(() => {
    const toolbar = createElement('nav');
    const container = createElement('div');
    const items = createElement('div');
    const moreButton = createElement('button');
    const displays = [
      makeDisplay(1, { name: 'DISPLAY1', width: 2560, height: 1440, isVirtual: false }),
      makeDisplay(2, { name: 'DELL U2723QE', width: 3840, height: 2160, isVirtual: false }),
      makeDisplay(3, { name: 'Virtual Display', width: 1920, height: 1200, isVirtual: true }),
    ];
    let active = displays[0];
    const selected = [];
    const openedTriggers = [];
    const restoredEls = [];
    let closedCount = 0;

    const switcher = installDisplaySwitcher({
      toolbar,
      container,
      items,
      moreButton,
      getHost: () => ({ displays }),
      getDisplay: () => active,
      onSelectDisplay: (d) => {
        selected.push(d.id);
        active = d;
      },
      onOpenPanel: (trigger) => openedTriggers.push(trigger),
      onClosePanel: () => {
        closedCount += 1;
      },
      restoreStageFocus: (el) => restoredEls.push(el),
      getMoreLabel: () => 'Display & resolution',
    });

    assert.equal(switcher.refresh(), true);
    assert.equal(toolbar.classList.contains('has-quick-displays'), true);
    assert.equal(container.hidden, false);
    assert.equal(items.children.length, 3);

    const [b1, b2, b3] = items.children;
    assert.equal(b1.children[1].textContent, '1');
    assert.equal(b2.children[1].textContent, '2');
    assert.equal(b3.children[1].textContent, '3');

    assert.equal(b1.classList.contains('active'), true);
    assert.equal(b1.getAttribute('aria-current'), 'true');
    assert.equal(b2.classList.contains('active'), false);
    assert.equal(b2.getAttribute('aria-current'), null);

    // Physical vs virtual icon distinction (solid rect vs dashed rect)
    assert.equal(b1.dataset.virtual, 'false');
    assert.equal(b1.children[0].children[0].getAttribute('stroke-dasharray'), null);
    assert.equal(b3.dataset.virtual, 'true');
    assert.equal(b3.children[0].children[0].getAttribute('stroke-dasharray'), '2.4 2.1');

    // Full name + resolution live in title/aria-label, never overflowing button label
    assert.equal(b3.title, 'Virtual Display · 1920 × 1200');
    assert.equal(b3.getAttribute('aria-label'), 'Virtual Display · 1920 × 1200');

    // Clicking inactive display switches immediately in 1 click and restores stage focus from the pill
    b3.click();
    assert.deepEqual(selected, ['disp-3']);
    assert.equal(closedCount, 1);
    assert.deepEqual(restoredEls, [b3]);

    // Refresh updates active state in place
    switcher.refresh();
    assert.equal(items.children[0], b1);
    assert.equal(b1.classList.contains('active'), false);
    assert.equal(b3.classList.contains('active'), true);
    assert.equal(b3.getAttribute('aria-current'), 'true');

    // Clicking already-active pill opens the Display popover anchored to chevron (no stage focus steal)
    b3.click();
    assert.deepEqual(selected, ['disp-3']);
    assert.deepEqual(openedTriggers, [moreButton]);
    assert.deepEqual(restoredEls, [b3]);

    // Clicking chevron opens Display popover
    moreButton.click();
    assert.deepEqual(openedTriggers, [moreButton, moreButton]);
    assert.equal(moreButton.title, 'Display & resolution');
    assert.equal(moreButton.getAttribute('aria-label'), 'Display & resolution');
  });
});

test('more than 4 displays falls back cleanly to single compact display button', () => {
  withFakeDom(() => {
    const toolbar = createElement('nav');
    const container = createElement('div');
    const items = createElement('div');
    const moreButton = createElement('button');
    let displays = [makeDisplay(1), makeDisplay(2)];
    const active = displays[0];

    const switcher = installDisplaySwitcher({
      toolbar,
      container,
      items,
      moreButton,
      getHost: () => ({ displays }),
      getDisplay: () => active,
    });

    assert.equal(switcher.refresh(), true);
    assert.equal(items.children.length, 2);

    displays = [makeDisplay(1), makeDisplay(2), makeDisplay(3), makeDisplay(4), makeDisplay(5)];
    assert.equal(switcher.refresh(), false);
    assert.equal(toolbar.classList.contains('has-quick-displays'), false);
    assert.equal(container.hidden, true);
    assert.equal(items.children.length, 0);
  });
});

test('empty display refresh hides switcher and stale display clicks are discarded', () => {
  withFakeDom(() => {
    const toolbar = createElement('nav');
    const container = createElement('div');
    const items = createElement('div');
    const moreButton = createElement('button');
    let displays = [makeDisplay(1), makeDisplay(2)];
    let active = displays[0];
    const selected = [];
    let closedCount = 0;

    const switcher = installDisplaySwitcher({
      toolbar,
      container,
      items,
      moreButton,
      getHost: () => ({ displays }),
      getDisplay: () => active,
      onSelectDisplay: (d) => selected.push(d.id),
      onClosePanel: () => {
        closedCount += 1;
      },
    });

    assert.equal(switcher.refresh(), true);
    const staleSecondButton = items.children[1];

    // Remove second display before refresh; clicking stale button must be discarded
    displays = [displays[0]];
    staleSecondButton.click();
    assert.deepEqual(selected, []);
    assert.equal(closedCount, 0);

    // All displays gone and active cleared -> switcher hides cleanly
    displays = [];
    active = null;
    assert.equal(switcher.refresh(), false);
    assert.equal(toolbar.classList.contains('has-quick-displays'), false);
    assert.equal(container.hidden, true);
    assert.equal(items.children.length, 0);
  });
});
