import test from 'node:test';
import assert from 'node:assert/strict';
import {
  createClipboardHarness,
  createFakeClock,
  flushMicrotasks,
} from './clipboard-harness.mjs';

test('large file drop autoPaste stays active with no time cap when idle, yields on stage input or session switch', async () => {
  const clock = createFakeClock();
  try {
    const h = createClipboardHarness({ session: { id: 'sess-A' } });
    h.setFetchHandler(async (url, init) => {
      if (url.startsWith('/api/drop-target?')) {
        return {
          ok: true,
          status: 200,
          async json() {
            return { kind: 'app', label: 'Files', pasteShortcut: 'Ctrl+V' };
          },
          async text() {
            return JSON.stringify({ kind: 'app', label: 'Files', pasteShortcut: 'Ctrl+V' });
          },
        };
      }
      if (url === '/api/clipboard' && init?.method === 'POST') {
        return {
          ok: true,
          status: 200,
          async text() { return JSON.stringify({ pasted: true }); },
        };
      }
      return { ok: true, status: 200, async text() { return '{}'; } };
    });

    const runDrop = async ({
      uploadDelayMs,
      stageEventAfterMs = null,
      stageEventType = 'pointerdown',
      switchSession = null,
    }) => {
      let finishUpload = null;
      h.setXhrHandler((_rec, complete) => {
        finishUpload = complete;
      });
      h.fetchCalls.length = 0;
      const file = { name: 'clip.mp4', size: 64 * 1024 * 1024, lastModified: 1 };
      h.emitWindow('drop', {
        preventDefault() {},
        clientX: 640,
        clientY: 360,
        target: null,
        dataTransfer: { types: ['Files'], items: [], files: [file] },
      });
      await flushMicrotasks();
      assert.equal(typeof finishUpload, 'function');

      if (stageEventAfterMs !== null) {
        await clock.advance(stageEventAfterMs);
        h.emitStage(stageEventType);
        await clock.advance(uploadDelayMs - stageEventAfterMs);
      } else {
        await clock.advance(uploadDelayMs);
      }
      if (switchSession) {
        h.setSession(switchSession);
      }
      finishUpload();
      await flushMicrotasks();

      const clipPost = h.fetchCalls.find((c) => c.url === '/api/clipboard' && c.method === 'POST');
      assert.ok(clipPost);
      return clipPost.body;
    };

    // 1. 10-minute multi-GB upload with no user interaction on stage -> keeps paste=true + drop coords
    const idleBody = await runDrop({ uploadDelayMs: 600000 });
    assert.equal(idleBody.paste, true);
    assert.equal(idleBody.x, 0.5);
    assert.equal(idleBody.y, 0.5);
    assert.equal(idleBody.display, 'display-1');

    // 2. Upload where user clicks stage mid-upload -> skips paste (clipboard fallback)
    const clickedBody = await runDrop({ uploadDelayMs: 6000, stageEventAfterMs: 3000, stageEventType: 'pointerdown' });
    assert.equal(clickedBody.paste, undefined);
    assert.equal(clickedBody.x, undefined);

    // 3. Upload where user presses a key on stage mid-upload -> skips paste
    const keyedBody = await runDrop({ uploadDelayMs: 6000, stageEventAfterMs: 3000, stageEventType: 'keydown' });
    assert.equal(keyedBody.paste, undefined);

    // 3b. Upload where user scrolls stage mid-upload -> skips paste
    const scrolledBody = await runDrop({ uploadDelayMs: 6000, stageEventAfterMs: 3000, stageEventType: 'wheel' });
    assert.equal(scrolledBody.paste, undefined);

    // 4. Upload where session switches mid-upload -> skips paste
    const switchedBody = await runDrop({ uploadDelayMs: 5000, switchSession: { id: 'sess-B' } });
    assert.equal(switchedBody.paste, undefined);

    // 5. Drop started while session id is null, then switches to sess-B -> skips paste
    h.setSession({ id: null });
    const nullStartBody = await runDrop({ uploadDelayMs: 1000, switchSession: { id: 'sess-B' } });
    assert.equal(nullStartBody.paste, undefined);
  } finally {
    clock.restore();
  }
});

test('tracked file-manager window drop preserves autoPaste across mid-upload click/wheel, yields on session switch', async () => {
  const clock = createFakeClock();
  try {
    const h = createClipboardHarness({ session: { id: 'sess-A' } });
    let dropTargetResponse = {
      kind: 'app',
      label: 'Folio',
      pasteShortcut: 'Ctrl+V',
      trackWindow: true,
      windowId: '0x55a1b2c3d4e0',
      relX: 320,
      relY: 180,
      winW: 900,
      winH: 600,
    };

    h.setFetchHandler(async (url, init) => {
      if (url.startsWith('/api/drop-target?')) {
        return {
          ok: true,
          status: 200,
          async json() { return dropTargetResponse; },
          async text() { return JSON.stringify(dropTargetResponse); },
        };
      }
      if (url === '/api/clipboard' && init?.method === 'POST') {
        return {
          ok: true,
          status: 200,
          async text() { return JSON.stringify({ pasted: true, dropped: true }); },
        };
      }
      return { ok: true, status: 200, async text() { return '{}'; } };
    });

    const runDrop = async ({
      uploadDelayMs = 4000,
      stageEventAfterMs = null,
      stageEventType = 'pointerdown',
      switchSession = null,
    } = {}) => {
      let finishUpload = null;
      h.setXhrHandler((_rec, complete) => {
        finishUpload = complete;
      });
      h.fetchCalls.length = 0;
      const file = { name: 'movie.mkv', size: 64 * 1024 * 1024, lastModified: 1 };
      h.emitWindow('drop', {
        preventDefault() {},
        clientX: 640,
        clientY: 360,
        target: null,
        dataTransfer: { types: ['Files'], items: [], files: [file] },
      });
      await flushMicrotasks();
      assert.equal(typeof finishUpload, 'function');

      if (stageEventAfterMs !== null) {
        await clock.advance(stageEventAfterMs);
        h.emitStage(stageEventType);
        await clock.advance(uploadDelayMs - stageEventAfterMs);
      } else {
        await clock.advance(uploadDelayMs);
      }
      if (switchSession) {
        h.setSession(switchSession);
      }
      finishUpload();
      await flushMicrotasks();

      const clipPost = h.fetchCalls.find((c) => c.url === '/api/clipboard' && c.method === 'POST');
      assert.ok(clipPost);
      return clipPost.body;
    };

    // 1. Tracked window drop with mid-upload click -> still sends paste=true + windowTrack + interacted=true
    const clickedBody = await runDrop({ stageEventAfterMs: 1500, stageEventType: 'pointerdown' });
    assert.equal(clickedBody.paste, true);
    assert.equal(clickedBody.x, 0.5);
    assert.equal(clickedBody.y, 0.5);
    assert.equal(clickedBody.display, 'display-1');
    assert.equal(clickedBody.windowId, '0x55a1b2c3d4e0');
    assert.equal(clickedBody.relX, 320);
    assert.equal(clickedBody.relY, 180);
    assert.equal(clickedBody.winW, 900);
    assert.equal(clickedBody.winH, 600);
    assert.equal(clickedBody.interacted, true);

    // 2. Tracked window drop with mid-upload wheel -> still sends paste=true + windowTrack + interacted=true
    const wheeledBody = await runDrop({ stageEventAfterMs: 1500, stageEventType: 'wheel' });
    assert.equal(wheeledBody.paste, true);
    assert.equal(wheeledBody.windowId, '0x55a1b2c3d4e0');
    assert.equal(wheeledBody.interacted, true);

    // 3. Tracked window drop with no interaction -> sends interacted=false
    const idleBody = await runDrop();
    assert.equal(idleBody.paste, true);
    assert.equal(idleBody.windowId, '0x55a1b2c3d4e0');
    assert.equal(idleBody.interacted, false);

    // 4. Non-tracked app drop with mid-upload click/wheel -> still omits paste
    dropTargetResponse = { kind: 'app', label: 'Browser', pasteShortcut: 'Ctrl+V' };
    const nonTrackedClick = await runDrop({ stageEventAfterMs: 1500, stageEventType: 'pointerdown' });
    assert.equal(nonTrackedClick.paste, undefined);
    assert.equal(nonTrackedClick.windowId, undefined);
    const nonTrackedWheel = await runDrop({ stageEventAfterMs: 1500, stageEventType: 'wheel' });
    assert.equal(nonTrackedWheel.paste, undefined);

    // 5. Session switch mid-upload still omits paste even for tracked window
    dropTargetResponse = {
      kind: 'app',
      label: 'Folio',
      pasteShortcut: 'Ctrl+V',
      trackWindow: true,
      windowId: '0x55a1b2c3d4e0',
      relX: 320,
      relY: 180,
      winW: 900,
      winH: 600,
    };
    const switchedBody = await runDrop({ switchSession: { id: 'sess-B' } });
    assert.equal(switchedBody.paste, undefined);
    assert.equal(switchedBody.windowId, undefined);
  } finally {
    clock.restore();
  }
});

test('tracked window drop re-probes exact dropNorm when drop moves within 16px of dragover probe', async () => {
  const clock = createFakeClock();
  try {
    const h = createClipboardHarness({ session: { id: 'sess-A' } });
    const probeUrls = [];
    h.setFetchHandler(async (url, init) => {
      if (url.startsWith('/api/drop-target?')) {
        probeUrls.push(url);
        const qs = new URLSearchParams(url.split('?')[1]);
        const x = Number(qs.get('x'));
        const y = Number(qs.get('y'));
        const resp = {
          kind: 'app',
          label: 'Folio',
          pasteShortcut: 'Ctrl+V',
          trackWindow: true,
          windowId: '0xfolio-exact',
          relX: Math.round(x * 1280) - 100,
          relY: Math.round(y * 720) - 100,
          winW: 900,
          winH: 600,
        };
        return {
          ok: true,
          status: 200,
          async json() { return resp; },
          async text() { return JSON.stringify(resp); },
        };
      }
      if (url === '/api/clipboard' && init?.method === 'POST') {
        return {
          ok: true,
          status: 200,
          async text() { return JSON.stringify({ pasted: true, dropped: true }); },
        };
      }
      return { ok: true, status: 200, async text() { return '{}'; } };
    });

    // Hover triggers dragenter probe at (640, 360) -> relX=540, relY=260
    h.emitWindow('dragenter', {
      preventDefault() {},
      clientX: 640,
      clientY: 360,
      target: null,
      dataTransfer: { types: ['Files'] },
    });
    await flushMicrotasks();
    assert.equal(probeUrls.length, 1);

    // Drop occurs 10 CSS px away at (650, 360) — within 16px stale radius, but trackWindow must re-probe!
    const file = { name: 'exact.bin', size: 1024, lastModified: 1 };
    h.emitWindow('drop', {
      preventDefault() {},
      clientX: 650,
      clientY: 360,
      target: null,
      dataTransfer: { types: ['Files'], items: [], files: [file] },
    });
    await flushMicrotasks(16);

    assert.equal(probeUrls.length, 2);
    const clipPost = h.fetchCalls.find((c) => c.url === '/api/clipboard' && c.method === 'POST');
    assert.ok(clipPost);
    assert.equal(clipPost.body.paste, true);
    assert.equal(clipPost.body.windowId, '0xfolio-exact');
    assert.equal(clipPost.body.relX, 550);
    assert.equal(clipPost.body.relY, 260);
  } finally {
    clock.restore();
  }
});

test('tracked window drop always re-probes even at same pointer position if window moved', async () => {
  const clock = createFakeClock();
  try {
    const h = createClipboardHarness({ session: { id: 'sess-A' } });
    let probeCount = 0;
    h.setFetchHandler(async (url, init) => {
      if (url.startsWith('/api/drop-target?')) {
        probeCount++;
        const winOriginX = probeCount === 1 ? 100 : 220;
        const resp = {
          kind: 'app',
          label: 'Folio',
          pasteShortcut: 'Ctrl+V',
          trackWindow: true,
          windowId: '0xfolio-moved',
          relX: 640 - winOriginX,
          relY: 260,
          winW: 900,
          winH: 600,
        };
        return {
          ok: true,
          status: 200,
          async json() { return resp; },
          async text() { return JSON.stringify(resp); },
        };
      }
      if (url === '/api/clipboard' && init?.method === 'POST') {
        return {
          ok: true,
          status: 200,
          async text() { return JSON.stringify({ pasted: true, dropped: true }); },
        };
      }
      return { ok: true, status: 200, async text() { return '{}'; } };
    });

    h.emitWindow('dragenter', {
      preventDefault() {},
      clientX: 640,
      clientY: 360,
      target: null,
      dataTransfer: { types: ['Files'] },
    });
    await flushMicrotasks();
    assert.equal(probeCount, 1);

    const file = { name: 'same-pos.bin', size: 1024, lastModified: 1 };
    h.emitWindow('drop', {
      preventDefault() {},
      clientX: 640,
      clientY: 360,
      target: null,
      dataTransfer: { types: ['Files'], items: [], files: [file] },
    });
    await flushMicrotasks(16);

    assert.equal(probeCount, 2);
    const clipPost = h.fetchCalls.find((c) => c.url === '/api/clipboard' && c.method === 'POST');
    assert.ok(clipPost);
    assert.equal(clipPost.body.windowId, '0xfolio-moved');
    assert.equal(clipPost.body.relX, 420);
    assert.equal(clipPost.body.relY, 260);
  } finally {
    clock.restore();
  }
});

test('indeterminate native drag response (pending: true) does not show manual paste instruction', async () => {
  const clock = createFakeClock();
  try {
    const h = createClipboardHarness({ session: { id: 'sess-A' } });
    h.setFetchHandler(async (url, init) => {
      if (url.startsWith('/api/drop-target?')) {
        const resp = { kind: 'app', label: 'Notes', pasteShortcut: '⌘V' };
        return {
          ok: true,
          status: 200,
          async json() { return resp; },
          async text() { return JSON.stringify(resp); },
        };
      }
      if (url === '/api/clipboard' && init?.method === 'POST') {
        return {
          ok: true,
          status: 200,
          async text() { return JSON.stringify({ pasted: false, dropped: false, pending: true }); },
        };
      }
      return { ok: true, status: 200, async text() { return '{}'; } };
    });

    h.emitWindow('dragenter', {
      preventDefault() {},
      clientX: 400,
      clientY: 300,
      target: null,
      dataTransfer: { types: ['Files'] },
    });
    await flushMicrotasks();

    const file = { name: 'pending-drop.pdf', size: 2048, lastModified: 1 };
    h.emitWindow('drop', {
      preventDefault() {},
      clientX: 400,
      clientY: 300,
      target: null,
      dataTransfer: { types: ['Files'], items: [], files: [file] },
    });
    await flushMicrotasks(16);

    const toastText = h.els.get('transferToastText')?.textContent || '';
    assert.ok(toastText.length > 0, 'Expected completion toast text');
    assert.ok(!toastText.includes('⌘V'), `Should not instruct manual ⌘V paste when pending:true, got: "${toastText}"`);
  } finally {
    clock.restore();
  }
});
