import test from 'node:test';
import assert from 'node:assert/strict';
import { createZoom } from '../web/zoom.js';

function createHarness({ stageRect = { left: 0, top: 0, width: 412, height: 915 }, videoWidth = 1920, videoHeight = 1080, dpr = 2.625 } = {}) {
  const windowListeners = new Map();
  const videoListeners = new Map();
  let resizeCallback = null;

  const add = (map, type, fn) => {
    if (!map.has(type)) map.set(type, new Set());
    map.get(type).add(fn);
  };
  const emit = (map, type) => {
    for (const fn of map.get(type) ?? []) fn();
  };

  let currentRect = { ...stageRect };
  const stage = {
    getBoundingClientRect: () => ({ ...currentRect }),
  };
  const classes = new Set();
  const video = {
    videoWidth,
    videoHeight,
    style: {},
    classList: {
      add: (c) => classes.add(c),
      remove: (c) => classes.delete(c),
      contains: (c) => classes.has(c),
    },
    addEventListener: (type, fn) => add(videoListeners, type, fn),
  };

  globalThis.window = {
    devicePixelRatio: dpr,
    addEventListener: (type, fn) => add(windowListeners, type, fn),
  };
  globalThis.ResizeObserver = class {
    constructor(cb) {
      resizeCallback = cb;
    }
    observe() {}
  };
  globalThis.matchMedia = () => ({
    addEventListener() {},
  });

  const view = createZoom(stage, video);

  function focalPoint() {
    const { viewport, frame } = view;
    assert.ok(frame, 'expected non-null frame');
    const cx = viewport.left + viewport.width / 2;
    const cy = viewport.top + viewport.height / 2;
    return {
      u: (cx - frame.left) / frame.width,
      v: (cy - frame.top) / frame.height,
    };
  }

  return {
    view,
    stage,
    video,
    focalPoint,
    setStageRect(next) {
      currentRect = { ...next };
      resizeCallback?.();
    },
    setVideoSize(w, h, event = 'resize') {
      video.videoWidth = w;
      video.videoHeight = h;
      emit(videoListeners, event);
    },
    triggerWindowResize() {
      emit(windowListeners, 'resize');
    },
  };
}

test('preserves scale and off-center focal point across transient 0x0 and emptied events', () => {
  const h = createHarness();
  assert.equal(h.view.scale, 1);

  // Zoom to 2.5x anchored at an off-center point.
  const anchor = { x: 310, y: 490 };
  h.view.zoomAt(2.5, anchor, anchor);
  assert.ok(Math.abs(h.view.scale - 2.5) < 1e-9);
  const before = h.focalPoint();
  assert.notEqual(before.u, 0.5);

  // Simulate Android Chrome tab-switcher: stage shrinks to 0x0 and video empties.
  h.setStageRect({ left: 0, top: 0, width: 0, height: 0 });
  assert.equal(h.view.frame, null);
  assert.equal(h.view.scale, 1);

  h.setVideoSize(0, 0, 'emptied');
  assert.equal(h.view.frame, null);
  assert.equal(h.view.scale, 1);

  // Restore viewport and video stream with the same display resolution.
  h.setStageRect({ left: 0, top: 0, width: 412, height: 915 });
  assert.equal(h.view.frame, null); // still waiting on video frames

  h.setVideoSize(1920, 1080, 'resize');
  assert.ok(h.view.frame, 'expected frame to be restored');
  assert.ok(Math.abs(h.view.scale - 2.5) < 1e-9, `expected scale ~2.5, got ${h.view.scale}`);

  const after = h.focalPoint();
  assert.ok(Math.abs(after.u - before.u) < 1e-9, `expected u=${before.u}, got ${after.u}`);
  assert.ok(Math.abs(after.v - before.v) < 1e-9, `expected v=${before.v}, got ${after.v}`);
});

test('preserves pan position across transient emptied event', () => {
  const h = createHarness();
  h.view.zoomAt(2.5, { x: 206, y: 457.5 });
  h.view.panBy(-60, -25);
  const before = h.focalPoint();

  h.setVideoSize(0, 0, 'emptied');
  assert.equal(h.view.frame, null);

  h.setVideoSize(1920, 1080, 'resize');
  assert.ok(Math.abs(h.view.scale - 2.5) < 1e-9);
  const after = h.focalPoint();
  assert.ok(Math.abs(after.u - before.u) < 1e-9);
  assert.ok(Math.abs(after.v - before.v) < 1e-9);
});

test('explicit zoom-out to 1.0 clears savedZoom', () => {
  const h = createHarness();
  h.view.zoomAt(2.5, { x: 310, y: 490 });
  assert.ok(h.view.isZoomed);

  // Explicitly zoom back out to 1.0.
  h.view.zoomAt(1, { x: 206, y: 457.5 });
  assert.equal(h.view.scale, 1);
  assert.equal(h.view.isZoomed, false);

  // Transient 0x0 / emptied -> restore should stay at 1.0 centered.
  h.setStageRect({ left: 0, top: 0, width: 0, height: 0 });
  h.setVideoSize(0, 0, 'emptied');
  h.setStageRect({ left: 0, top: 0, width: 412, height: 915 });
  h.setVideoSize(1920, 1080, 'resize');

  assert.equal(h.view.scale, 1);
  const after = h.focalPoint();
  assert.ok(Math.abs(after.u - 0.5) < 1e-9);
  assert.ok(Math.abs(after.v - 0.5) < 1e-9);
});

test('switching to a different display resolution clears savedZoom', () => {
  const h = createHarness({ videoWidth: 1920, videoHeight: 1080 });
  h.view.zoomAt(2.5, { x: 310, y: 490 });
  assert.ok(h.view.isZoomed);

  h.setVideoSize(0, 0, 'emptied');
  assert.equal(h.view.frame, null);

  // New display with a different resolution arrives.
  h.setVideoSize(2560, 1440, 'resize');
  assert.equal(h.view.scale, 1);
  const after = h.focalPoint();
  assert.ok(Math.abs(after.u - 0.5) < 1e-9);
  assert.ok(Math.abs(after.v - 0.5) < 1e-9);
});

test('keyboardInset adds upward pan slack at scale 1 and restores on dismiss', () => {
  const h = createHarness({ stageRect: { left: 0, top: 0, width: 390, height: 844 }, videoWidth: 1920, videoHeight: 1080 });
  const centeredTop = h.view.frame.top;

  // Without keyboardInset, panBy at scale 1 is a no-op.
  h.view.panBy(0, -100);
  assert.equal(h.view.frame.top, centeredTop);

  // With keyboardInset = 320, user can pan upward by up to 320px at scale 1.
  h.view.setKeyboardInset(320);
  assert.equal(h.view.keyboardInset, 320);
  assert.equal(h.view.frame.top, centeredTop);

  h.view.panBy(0, -180);
  assert.ok(Math.abs(h.view.frame.top - (centeredTop - 180)) < 1e-9);
  assert.equal(h.video.classList.contains('kb-pan'), false);

  // Panning further clamps at centeredTop - 320.
  h.view.panBy(0, -500);
  assert.ok(Math.abs(h.view.frame.top - (centeredTop - 320)) < 1e-9);

  // Panning downward cannot go past centeredTop.
  h.view.panBy(0, 500);
  assert.ok(Math.abs(h.view.frame.top - centeredTop) < 1e-9);

  // Pan up again, then dismiss keyboard -> smoothly restores to centeredTop.
  h.view.panBy(0, -200);
  assert.ok(Math.abs(h.view.frame.top - (centeredTop - 200)) < 1e-9);
  h.view.setKeyboardInset(0);
  assert.equal(h.view.keyboardInset, 0);
  assert.ok(Math.abs(h.view.frame.top - centeredTop) < 1e-9);
  assert.equal(h.video.classList.contains('kb-pan'), true);
});

test('keyboardInset auto-reveals covered anchor Y and restores cleanly on dismiss', () => {
  const h = createHarness({ stageRect: { left: 0, top: 0, width: 390, height: 844 }, videoWidth: 1080, videoHeight: 1920 });
  const initialTop = h.view.frame.top;

  // Stage bottom = 844, inset = 340, safeBottom = 844 - 340 - 36 = 468.
  // Anchor at y = 620 is covered by 152px -> frame should shift up by 152px.
  h.view.setKeyboardInset(340, 620);
  assert.ok(Math.abs(h.view.frame.top - (initialTop - 152)) < 1e-9);
  assert.equal(h.video.classList.contains('kb-pan'), true);

  // Dismissing keyboard restores frame back to initialTop.
  h.view.setKeyboardInset(0);
  assert.ok(Math.abs(h.view.frame.top - initialTop) < 1e-9);
  assert.equal(h.video.classList.contains('kb-pan'), true);
});

test('keyboardInset rechecks covered anchor after viewport shrink and restores exact zoomed position', () => {
  const h = createHarness({ stageRect: { left: 0, top: 0, width: 390, height: 844 }, videoWidth: 1920, videoHeight: 1080 });
  // Zoom in to 5x near center so frame can pan freely in both directions
  h.view.zoomAt(5, { x: 195, y: 422 });
  const beforeKbTop = h.view.frame.top;

  // Open keyboard with inset=44 (resizes-content case: first call before viewport shrinks)
  h.view.setKeyboardInset(44, 499);
  // Now layout viewport shrinks to 390x504 and syncKeyBarPosition calls setKeyboardInset(44, 499) again
  h.setStageRect({ left: 0, top: 0, width: 390, height: 504 });
  h.triggerWindowResize();
  const topAfterResize = h.view.frame.top;
  h.view.setKeyboardInset(44, 499);
  // safeBottom = 504 - 44 - 36 = 424; anchor 499 must shift up by 75px
  assert.ok(Math.abs(h.view.frame.top - (topAfterResize - 75)) < 1e-6);

  // Dismissing keyboard without manual pan restores exact pre-reveal zoomed top
  h.view.setKeyboardInset(0);
  assert.ok(Math.abs(h.view.frame.top - topAfterResize) < 1e-6);

  // Also verify reveal + dismiss at fixed 844 viewport restores exact beforeKbTop
  h.setStageRect({ left: 0, top: 0, width: 390, height: 844 });
  h.triggerWindowResize();
  const zoomedTop = h.view.frame.top;
  h.view.setKeyboardInset(340, 620);
  assert.ok(h.view.frame.top < zoomedTop);
  h.view.setKeyboardInset(0);
  assert.ok(Math.abs(h.view.frame.top - zoomedTop) < 1e-6);
  assert.ok(beforeKbTop !== 0);
});

test('keyboardInset is a no-op when anchor Y is already in upper visible area', () => {
  const h = createHarness({ stageRect: { left: 0, top: 0, width: 390, height: 844 }, videoWidth: 1080, videoHeight: 1920 });
  const initialTop = h.view.frame.top;

  // Stage bottom = 844, inset = 340, safeBottom = 468. Anchor at 240 is already visible.
  h.view.setKeyboardInset(340, 240);
  assert.equal(h.view.frame.top, initialTop);
  assert.equal(h.video.classList.contains('kb-pan'), false);
});

test('keyboardInset adds bottom pan slack when zoomed in and clamps back on dismiss', () => {
  const h = createHarness({ stageRect: { left: 0, top: 0, width: 390, height: 844 }, videoWidth: 1920, videoHeight: 1080 });
  h.view.zoomAt(4, { x: 195, y: 422 });
  const normalMinTop = h.view.viewport.height - h.view.frame.height;
  assert.ok(normalMinTop < 0, 'expected zoomed video taller than viewport');

  // Pan to bottom edge normally.
  h.view.panBy(0, -10000);
  assert.ok(Math.abs(h.view.frame.top - normalMinTop) < 1e-9);

  // With keyboardInset = 300, can pan 300px further up to reveal bottom above keyboard.
  h.view.setKeyboardInset(300);
  h.view.panBy(0, -10000);
  assert.ok(Math.abs(h.view.frame.top - (normalMinTop - 300)) < 1e-9);

  // Dismissing keyboard clamps back to normalMinTop.
  h.view.setKeyboardInset(0);
  assert.ok(Math.abs(h.view.frame.top - normalMinTop) < 1e-9);
});

test('keyboardInset removes excess automatic shift when keyboard height shrinks', () => {
  const h = createHarness({ stageRect: { left: 0, top: 0, width: 390, height: 844 }, videoWidth: 1280, videoHeight: 720 });
  const baseTop = h.view.frame.top;
  const anchorNormY = (514.14 - baseTop) / h.view.frame.height;
  const currentAnchorY = () => h.view.frame.top + anchorNormY * h.view.frame.height;

  // Inset 442, margin 36 -> safeBottom = 366; anchor 514.14 shifts up by 148.14px.
  h.view.setKeyboardInset(442, currentAnchorY(), 36);
  assert.ok(Math.abs(currentAnchorY() - 366) < 1e-6);
  assert.ok(Math.abs(h.view.frame.top - (baseTop - 148.14)) < 1e-6);

  // Partial shrink: inset 380 -> safeBottom = 428; excess shift reduced so anchor sits at 428.
  h.view.setKeyboardInset(380, currentAnchorY(), 36);
  assert.ok(Math.abs(currentAnchorY() - 428) < 1e-6);
  assert.ok(Math.abs(h.view.frame.top - (baseTop - 86.14)) < 1e-6);

  // Full shrink above anchor: inset 242 -> safeBottom = 566 > 514.14; returns to baseTop.
  h.view.setKeyboardInset(242, currentAnchorY(), 36);
  assert.ok(Math.abs(h.view.frame.top - baseTop) < 1e-6);
});

test('keyboardInset preserves baseline across resize at scale 1 and removes excess shift on shrink', () => {
  const h = createHarness({ stageRect: { left: 0, top: 0, width: 390, height: 844 }, videoWidth: 1280, videoHeight: 720 });
  const baseTop = h.view.frame.top;
  const anchorNormY = (514.14 - baseTop) / h.view.frame.height;
  const currentAnchorY = () => h.view.frame.top + anchorNormY * h.view.frame.height;

  h.view.setKeyboardInset(442, currentAnchorY(), 36);
  const shiftedTop = h.view.frame.top;
  assert.ok(shiftedTop < baseTop - 140);

  // Resize while keyboard is open at scale 1 keeps the shifted position and baseline intact.
  h.triggerWindowResize();
  assert.ok(Math.abs(h.view.frame.top - shiftedTop) < 1e-6);

  // Shrinking keyboard above original anchor returns frame to exact centered baseTop.
  h.view.setKeyboardInset(242, currentAnchorY(), 36);
  assert.ok(Math.abs(h.view.frame.top - baseTop) < 1e-6);
});

test('keyboardInset preserves baseline across stage dimension resize while zoomed and matches no-keyboard reference on dismiss', () => {
  const ref = createHarness({ stageRect: { left: 0, top: 0, width: 390, height: 844 }, videoWidth: 1920, videoHeight: 1080 });
  ref.view.zoomAt(5, { x: 195, y: 422 });
  ref.setStageRect({ left: 0, top: 0, width: 390, height: 1000 });
  ref.triggerWindowResize();
  const expectedTop = ref.view.frame.top;

  const h = createHarness({ stageRect: { left: 0, top: 0, width: 390, height: 844 }, videoWidth: 1920, videoHeight: 1080 });
  h.view.zoomAt(5, { x: 195, y: 422 });
  h.view.setKeyboardInset(340, 900, 36);
  assert.ok(h.view.frame.top < -500);

  // Resize stage to 390x1000 while zoomed + keyboard open, sync avoidance, then dismiss.
  h.setStageRect({ left: 0, top: 0, width: 390, height: 1000 });
  h.triggerWindowResize();
  h.view.setKeyboardInset(340, 620, 36);
  h.view.setKeyboardInset(0);
  assert.ok(Math.abs(h.view.frame.top - expectedTop) < 1e-6);
});

test('keyboardInset does not accumulate autoKbShiftY across repeated subpixel <=0.5px calls', () => {
  const h = createHarness({ stageRect: { left: 0, top: 0, width: 390, height: 844 }, videoWidth: 1920, videoHeight: 1080 });
  h.view.zoomAt(5, { x: 195, y: 422 });
  const beforeKbTop = h.view.frame.top;

  // safeBottom = 844 - 340 - 36 = 468; anchor 468.4 needs 0.4px <= 0.5px threshold (skipped).
  for (let i = 0; i < 100; i++) {
    h.view.setKeyboardInset(340, 468.4, 36);
  }
  assert.ok(Math.abs(h.view.frame.top - beforeKbTop) < 1e-6);

  // Dismissing keyboard must leave frame at exact pre-keyboard top (-126.4375).
  h.view.setKeyboardInset(0);
  assert.ok(Math.abs(h.view.frame.top - beforeKbTop) < 1e-6);
});

test('keyboardInset preserves baseline across temporary 0x0 stage while zoomed', () => {
  const h = createHarness({ stageRect: { left: 0, top: 0, width: 390, height: 844 }, videoWidth: 1920, videoHeight: 1080 });
  h.view.zoomAt(5, { x: 195, y: 422 });
  const beforeKbTop = h.view.frame.top;

  h.view.setKeyboardInset(340, 900, 36);
  const shiftedTop = h.view.frame.top;
  assert.ok(shiftedTop < beforeKbTop - 100);

  // Transient 0x0 stage while zoomed + keyboard open, then restore stage dimensions.
  h.setStageRect({ left: 0, top: 0, width: 0, height: 0 });
  h.triggerWindowResize();
  assert.equal(h.view.frame, null);

  h.setStageRect({ left: 0, top: 0, width: 390, height: 844 });
  h.triggerWindowResize();
  assert.ok(Math.abs(h.view.frame.top - shiftedTop) < 1e-6);

  // Dismissing keyboard must restore exact pre-keyboard top (-126.4375).
  h.view.setKeyboardInset(0);
  assert.ok(Math.abs(h.view.frame.top - beforeKbTop) < 1e-6);
});

test('keyboardInset allows full one-row margin clearance for bottom anchor on full-height portrait video', () => {
  const h = createHarness({ stageRect: { left: 0, top: 0, width: 390, height: 845 }, videoWidth: 390, videoHeight: 845 });
  assert.equal(h.view.frame.top, 0);
  assert.equal(h.view.frame.height, 845);

  const anchorNormY = 835 / 845;
  h.view.setKeyboardInset(442, 835, 36);
  const movedAnchorY = h.view.frame.top + anchorNormY * h.view.frame.height;
  // safeBottom = 845 - 442 - 36 = 367; anchor must reach exact 367 instead of clamping at 393.
  assert.ok(Math.abs(movedAnchorY - 367) < 1e-6, `expected anchor at 367, got ${movedAnchorY}`);

  h.view.setKeyboardInset(0);
  assert.ok(Math.abs(h.view.frame.top) < 1e-6);
});

test('keyboardInset reapplies avoidance via ResizeObserver on stage shrink and 0x0 restore at scale 1', () => {
  const h = createHarness({ stageRect: { left: 0, top: 0, width: 390, height: 844 }, videoWidth: 1280, videoHeight: 720 });
  const baseTop = h.view.frame.top;
  const baseHeight = h.view.frame.height;
  const anchorNormY = (514 - baseTop) / baseHeight;

  h.view.setKeyboardInset(442, 514, 36);
  const anchorAt844 = h.view.frame.top + anchorNormY * h.view.frame.height;
  assert.ok(Math.abs(anchorAt844 - 366) < 1e-6);

  // Shrink ONLY the stage via ResizeObserver (no window resize event).
  h.setStageRect({ left: 0, top: 0, width: 390, height: 700 });
  const anchorAt700 = h.view.frame.top + anchorNormY * h.view.frame.height;
  // safeBottom = 700 - 442 - 36 = 222
  assert.ok(Math.abs(anchorAt700 - 222) < 1e-6, `expected anchor at 222, got ${anchorAt700}`);

  // Transient 0x0 -> 390x844 restore via ResizeObserver at scale 1 while keyboard stays open.
  h.setStageRect({ left: 0, top: 0, width: 0, height: 0 });
  assert.equal(h.view.frame, null);

  h.setStageRect({ left: 0, top: 0, width: 390, height: 844 });
  const anchorRestored = h.view.frame.top + anchorNormY * h.view.frame.height;
  assert.ok(Math.abs(anchorRestored - 366) < 1e-6, `expected anchor restored to 366, got ${anchorRestored}`);

  h.view.setKeyboardInset(0);
  assert.ok(Math.abs(h.view.frame.top - baseTop) < 1e-6);
});
