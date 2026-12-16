import test from 'node:test';
import assert from 'node:assert/strict';
import { inputSender } from '../web/input-sender.js';

test('inputSender encodes IntlBackslash, IntlRo, and IntlYen into binary key frames', () => {
  const frames = [];
  const channel = {
    readyState: 'open',
    bufferedAmount: 0,
    send(data) {
      frames.push(new Uint8Array(data));
    },
  };
  const send = inputSender(channel);
  const decoder = new TextDecoder();

  for (const code of ['IntlBackslash', 'IntlRo', 'IntlYen']) {
    send({ type: 'key', action: 'down', code, modifiers: 1, repeat: false });
    send({ type: 'key', action: 'up', code, modifiers: 0, repeat: false });
  }

  assert.equal(frames.length, 6);
  const decoded = frames.map((f) => ({
    tag: f[0],
    mods: f[1],
    repeat: f[2],
    len: f[3],
    code: decoder.decode(f.subarray(4)),
  }));
  assert.deepEqual(decoded, [
    { tag: 0x05, mods: 1, repeat: 0, len: 13, code: 'IntlBackslash' },
    { tag: 0x06, mods: 0, repeat: 0, len: 13, code: 'IntlBackslash' },
    { tag: 0x05, mods: 1, repeat: 0, len: 6, code: 'IntlRo' },
    { tag: 0x06, mods: 0, repeat: 0, len: 6, code: 'IntlRo' },
    { tag: 0x05, mods: 1, repeat: 0, len: 7, code: 'IntlYen' },
    { tag: 0x06, mods: 0, repeat: 0, len: 7, code: 'IntlYen' },
  ]);
});

test('inputSender keeps drag moves on reliable channel and flushes pending drag move before mouse-up', () => {
  const relFrames = [];
  const unrelFrames = [];
  const channel = {
    readyState: 'open',
    bufferedAmount: 0,
    send(data) {
      relFrames.push(new Uint8Array(data.slice ? data.slice(0) : data));
    },
  };
  const mouseChannel = {
    readyState: 'open',
    bufferedAmount: 0,
    send(data) {
      unrelFrames.push(new Uint8Array(data.slice ? data.slice(0) : data));
    },
  };
  const send = inputSender(channel, mouseChannel);

  send({ type: 'pointer', action: 'down', button: 0, buttons: 1, x: 0.2, y: 0.2, modifiers: 0 });
  send({ type: 'pointer', action: 'move', button: 0, buttons: 1, x: 0.25, y: 0.25, modifiers: 0 });
  send({ type: 'pointer', action: 'move', button: 0, buttons: 1, x: 0.4, y: 0.4, modifiers: 0 });
  send({ type: 'pointer', action: 'up', button: 0, buttons: 0, x: 0.4, y: 0.4, modifiers: 0 });

  assert.equal(unrelFrames.length, 0);
  assert.deepEqual(
    relFrames.map((f) => f[0]),
    [0x02, 0x01, 0x01, 0x03],
  );
  const viewLastMove = new DataView(relFrames[2].buffer, relFrames[2].byteOffset, relFrames[2].byteLength);
  assert.equal(viewLastMove.getUint16(2, true), Math.round(0.4 * 65535));
  assert.equal(viewLastMove.getUint16(4, true), Math.round(0.4 * 65535));
});

test('inputSender flushes coalesced wheel before discrete keydown under backpressure', () => {
  const relFrames = [];
  const channel = {
    readyState: 'open',
    bufferedAmount: 128,
    send(data) {
      relFrames.push(new Uint8Array(data.slice ? data.slice(0) : data));
    },
  };
  const send = inputSender(channel);

  send({ type: 'wheel', x: 0.5, y: 0.5, dx: 0, dy: 40, modifiers: 0 });
  send({ type: 'wheel', x: 0.5, y: 0.5, dx: 0, dy: 60, modifiers: 0 });
  assert.equal(relFrames.length, 0);

  send({ type: 'key', action: 'down', code: 'ControlLeft', modifiers: 2, repeat: false });
  assert.deepEqual(
    relFrames.map((f) => f[0]),
    [0x04, 0x05],
  );
  const wheelView = new DataView(relFrames[0].buffer, relFrames[0].byteOffset, relFrames[0].byteLength);
  assert.equal(wheelView.getFloat32(11, true), 100);
});

test('inputSender cancels hover tail-settle schedule on wheel event', async () => {
  const relFrames = [];
  const unrelFrames = [];
  const channel = {
    readyState: 'open',
    bufferedAmount: 0,
    send(data) {
      relFrames.push(new Uint8Array(data.slice ? data.slice(0) : data));
    },
  };
  const mouseChannel = {
    readyState: 'open',
    bufferedAmount: 0,
    send(data) {
      unrelFrames.push(new Uint8Array(data.slice ? data.slice(0) : data));
    },
  };
  const send = inputSender(channel, mouseChannel);

  send({ type: 'pointer', action: 'move', button: 0, buttons: 0, x: 0.2, y: 0.2, modifiers: 0 });
  assert.equal(unrelFrames.length, 1);

  send({ type: 'wheel', x: 0.8, y: 0.8, dx: 0, dy: 30, modifiers: 0 });
  assert.deepEqual(
    relFrames.map((f) => f[0]),
    [0x01, 0x04],
  );

  await new Promise((resolve) => setTimeout(resolve, 40));
  assert.equal(unrelFrames.length, 1);
});

test('inputSender flushes pending drag move before key and JSON control boundaries', () => {
  const relFrames = [];
  const channel = {
    readyState: 'open',
    bufferedAmount: 0,
    send(data) {
      relFrames.push(typeof data === 'string' ? data : new Uint8Array(data.slice ? data.slice(0) : data));
    },
  };
  const send = inputSender(channel);

  send({ type: 'pointer', action: 'down', button: 0, buttons: 1, x: 0.1, y: 0.1, modifiers: 1 });
  send({ type: 'pointer', action: 'move', button: 0, buttons: 1, x: 0.2, y: 0.2, modifiers: 1 });
  send({ type: 'pointer', action: 'move', button: 0, buttons: 1, x: 0.3, y: 0.3, modifiers: 1 });
  send({ type: 'key', action: 'up', code: 'ShiftLeft', modifiers: 0, repeat: false });
  send({ type: 'pointer', action: 'move', button: 0, buttons: 1, x: 0.4, y: 0.4, modifiers: 0 });
  send({ type: 'magnify', phase: 'begin', x: 0.4, y: 0.4, amount: 0 });

  assert.deepEqual(
    relFrames.map((f) => (typeof f === 'string' ? 'json' : f[0])),
    [0x02, 0x01, 0x01, 0x06, 0x01, 'json'],
  );
  const beforeKeyView = new DataView(relFrames[2].buffer, relFrames[2].byteOffset, relFrames[2].byteLength);
  assert.equal(beforeKeyView.getUint16(2, true), Math.round(0.3 * 65535));
  const beforeJsonView = new DataView(relFrames[4].buffer, relFrames[4].byteOffset, relFrames[4].byteLength);
  assert.equal(beforeJsonView.getUint16(2, true), Math.round(0.4 * 65535));
});

test('inputSender cancels hover tail-settle schedule on key and JSON control boundaries', async () => {
  const relFrames = [];
  const unrelFrames = [];
  const channel = {
    readyState: 'open',
    bufferedAmount: 0,
    send(data) {
      relFrames.push(typeof data === 'string' ? data : new Uint8Array(data.slice ? data.slice(0) : data));
    },
  };
  const mouseChannel = {
    readyState: 'open',
    bufferedAmount: 0,
    send(data) {
      unrelFrames.push(new Uint8Array(data.slice ? data.slice(0) : data));
    },
  };
  const send = inputSender(channel, mouseChannel);

  send({ type: 'pointer', action: 'move', button: 0, buttons: 0, x: 0.2, y: 0.2, modifiers: 1 });
  assert.equal(unrelFrames.length, 1);
  send({ type: 'key', action: 'up', code: 'ShiftLeft', modifiers: 0, repeat: false });
  await new Promise((resolve) => setTimeout(resolve, 40));
  assert.equal(unrelFrames.length, 1);

  send({ type: 'pointer', action: 'move', button: 0, buttons: 0, x: 0.3, y: 0.3, modifiers: 0 });
  assert.equal(unrelFrames.length, 2);
  send({ type: 'magnify', phase: 'end', x: 0.3, y: 0.3, amount: 0 });
  await new Promise((resolve) => setTimeout(resolve, 40));
  assert.equal(unrelFrames.length, 2);
});

test('inputSender flushes pending wheel before emitting a newer pointer move', () => {
  const order = [];
  const channel = {
    readyState: 'open',
    bufferedAmount: 128,
    send(data) {
      const bytes = new Uint8Array(data.slice ? data.slice(0) : data);
      order.push(['rel', bytes[0]]);
    },
  };
  const mouseChannel = {
    readyState: 'open',
    bufferedAmount: 0,
    send(data) {
      const bytes = new Uint8Array(data.slice ? data.slice(0) : data);
      order.push(['unrel', bytes[0]]);
    },
  };
  const send = inputSender(channel, mouseChannel);

  send({ type: 'wheel', x: 0.2, y: 0.2, dx: 0, dy: 50, modifiers: 0 });
  assert.equal(order.length, 0);

  channel.bufferedAmount = 0;
  send({ type: 'pointer', action: 'move', button: 0, buttons: 0, x: 0.8, y: 0.8, modifiers: 0 });
  assert.deepEqual(order, [
    ['rel', 0x04],
    ['unrel', 0x01],
  ]);
});

test('inputSender flushes queued hover move reliably before key and JSON boundaries', async () => {
  const relFrames = [];
  const unrelFrames = [];
  const channel = {
    readyState: 'open',
    bufferedAmount: 0,
    send(data) {
      relFrames.push(typeof data === 'string' ? data : new Uint8Array(data.slice ? data.slice(0) : data));
    },
  };
  const mouseChannel = {
    readyState: 'open',
    bufferedAmount: 0,
    send(data) {
      unrelFrames.push(new Uint8Array(data.slice ? data.slice(0) : data));
    },
  };
  const send = inputSender(channel, mouseChannel);

  send({ type: 'pointer', action: 'move', button: 0, buttons: 0, x: 0.2, y: 0.2, modifiers: 1 });
  mouseChannel.bufferedAmount = 16;
  send({ type: 'pointer', action: 'move', button: 0, buttons: 0, x: 0.21, y: 0.21, modifiers: 1 });
  assert.equal(unrelFrames.length, 1);

  send({ type: 'key', action: 'up', code: 'ShiftLeft', modifiers: 0, repeat: false });
  mouseChannel.bufferedAmount = 0;
  mouseChannel.onbufferedamountlow?.();
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.equal(unrelFrames.length, 1);
  assert.deepEqual(
    relFrames.map((f) => (typeof f === 'string' ? 'json' : f[0])),
    [0x01, 0x06],
  );
  const moveView = new DataView(relFrames[0].buffer, relFrames[0].byteOffset, relFrames[0].byteLength);
  assert.equal(moveView.getUint16(2, true), Math.round(0.21 * 65535));
  assert.equal(moveView.getUint8(1), 1);
});

test('inputSender does not deduplicate reliable move against prior unreliable move at same coordinates', () => {
  const relFrames = [];
  const unrelFrames = [];
  const channel = {
    readyState: 'open',
    bufferedAmount: 0,
    send(data) {
      relFrames.push(new Uint8Array(data.slice ? data.slice(0) : data));
    },
  };
  const mouseChannel = {
    readyState: 'open',
    bufferedAmount: 0,
    send(data) {
      unrelFrames.push(new Uint8Array(data.slice ? data.slice(0) : data));
    },
  };
  const send = inputSender(channel, mouseChannel);

  send({ type: 'pointer', action: 'move', button: 0, buttons: 0, x: 0.5, y: 0.5, modifiers: 0 });
  assert.equal(unrelFrames.length, 1);
  assert.equal(relFrames.length, 0);

  mouseChannel.readyState = 'closed';
  send({ type: 'pointer', action: 'move', button: 0, buttons: 0, x: 0.5, y: 0.5, modifiers: 0 });
  assert.equal(relFrames.length, 1);
  assert.equal(relFrames[0][0], 0x01);

  send({ type: 'pointer', action: 'move', button: 0, buttons: 0, x: 0.5, y: 0.5, modifiers: 0 });
  assert.equal(relFrames.length, 1);
});

test('inputSender invalidates move dedup cache on wheel with coordinates for both move(B) and move(A)->wheel(B)->move(A)', async () => {
  const frames = [];
  const channel = { readyState: 'open', bufferedAmount: 0, send(d) { frames.push(new Uint8Array(d.slice ? d.slice(0) : d)[0]); } };
  const send = inputSender(channel);
  send({ type: 'wheel', x: 0.8, y: 0.8, dx: 0, dy: 40, modifiers: 0 });
  send({ type: 'pointer', action: 'move', button: 0, buttons: 0, x: 0.8, y: 0.8, modifiers: 0 });
  send({ type: 'wheel', x: 0.2, y: 0.2, dx: 0, dy: 20, modifiers: 0 });
  send({ type: 'pointer', action: 'move', button: 0, buttons: 0, x: 0.8, y: 0.8, modifiers: 0 });
  await new Promise((resolve) => setTimeout(resolve, 25));
  assert.deepEqual(frames, [0x04, 0x01, 0x04, 0x01]);
});

test('inputSender emits reliable move barrier with strictly newer seq before wheel and key after unreliable hover and settle', async () => {
  const relFrames = [];
  const unrelFrames = [];
  const channel = {
    readyState: 'open',
    bufferedAmount: 0,
    send(d) {
      relFrames.push(new Uint8Array(d.slice ? d.slice(0) : d));
    },
  };
  const mouseChannel = {
    readyState: 'open',
    bufferedAmount: 0,
    send(d) {
      unrelFrames.push(new Uint8Array(d.slice ? d.slice(0) : d));
    },
  };
  const send = inputSender(channel, mouseChannel);

  send({ type: 'pointer', action: 'move', button: 0, buttons: 0, x: 0.2, y: 0.2, modifiers: 1 });
  await new Promise((resolve) => setTimeout(resolve, 15));
  assert.ok(unrelFrames.length >= 2);
  const lastUnrel = unrelFrames[unrelFrames.length - 1];
  const lastUnrelSeq = new DataView(lastUnrel.buffer, lastUnrel.byteOffset, lastUnrel.byteLength).getUint32(6, true);

  send({ type: 'wheel', x: 0.8, y: 0.8, dx: 0, dy: 40, modifiers: 0 });
  assert.deepEqual(
    relFrames.map((f) => f[0]),
    [0x01, 0x04],
  );
  const wheelBarrierSeq = new DataView(relFrames[0].buffer, relFrames[0].byteOffset, relFrames[0].byteLength).getUint32(6, true);
  assert.ok(wheelBarrierSeq > lastUnrelSeq);

  send({ type: 'pointer', action: 'move', button: 0, buttons: 0, x: 0.4, y: 0.4, modifiers: 0 });
  const hoverAfterWheel = unrelFrames[unrelFrames.length - 1];
  const hoverAfterWheelSeq = new DataView(hoverAfterWheel.buffer, hoverAfterWheel.byteOffset, hoverAfterWheel.byteLength).getUint32(6, true);
  send({ type: 'key', action: 'down', code: 'KeyA', modifiers: 0, repeat: false });
  assert.deepEqual(
    relFrames.map((f) => f[0]),
    [0x01, 0x04, 0x01, 0x05],
  );
  const keyBarrierSeq = new DataView(relFrames[2].buffer, relFrames[2].byteOffset, relFrames[2].byteLength).getUint32(6, true);
  assert.ok(keyBarrierSeq > hoverAfterWheelSeq);
  send.cancelPending();
});

test('inputSender flushes queued hover move reliably before coordinate-free wheel', () => {
  const relFrames = [];
  const unrelFrames = [];
  const channel = {
    readyState: 'open',
    bufferedAmount: 0,
    send(d) {
      relFrames.push(new Uint8Array(d.slice ? d.slice(0) : d));
    },
  };
  const mouseChannel = {
    readyState: 'open',
    bufferedAmount: 0,
    send(d) {
      unrelFrames.push(new Uint8Array(d.slice ? d.slice(0) : d));
    },
  };
  const send = inputSender(channel, mouseChannel);

  send({ type: 'pointer', action: 'move', button: 0, buttons: 0, x: 0.2, y: 0.2, modifiers: 0 });
  mouseChannel.bufferedAmount = 16;
  send({ type: 'pointer', action: 'move', button: 0, buttons: 0, x: 0.7, y: 0.7, modifiers: 0 });
  send({ type: 'wheel', dx: 0, dy: 50, modifiers: 0 });

  assert.equal(unrelFrames.length, 1);
  assert.deepEqual(
    relFrames.map((f) => f[0]),
    [0x01, 0x04],
  );
  const view = new DataView(relFrames[0].buffer, relFrames[0].byteOffset, relFrames[0].byteLength);
  assert.equal(view.getUint16(2, true), Math.round(0.7 * 65535));
  assert.equal(view.getUint16(4, true), Math.round(0.7 * 65535));
});

test('inputSender flushes queued hover move to reliable channel when mouseChannel closes', () => {
  const relFrames = [];
  const unrelFrames = [];
  const closeListeners = [];
  const channel = {
    readyState: 'open',
    bufferedAmount: 0,
    send(d) {
      relFrames.push(new Uint8Array(d.slice ? d.slice(0) : d));
    },
  };
  const mouseChannel = {
    readyState: 'open',
    bufferedAmount: 0,
    addEventListener(type, fn) {
      if (type === 'close') closeListeners.push(fn);
    },
    send(d) {
      unrelFrames.push(new Uint8Array(d.slice ? d.slice(0) : d));
    },
  };
  const send = inputSender(channel, mouseChannel);

  send({ type: 'pointer', action: 'move', button: 0, buttons: 0, x: 0.2, y: 0.2, modifiers: 0 });
  mouseChannel.bufferedAmount = 16;
  send({ type: 'pointer', action: 'move', button: 0, buttons: 0, x: 0.6, y: 0.6, modifiers: 0 });
  assert.equal(unrelFrames.length, 1);
  assert.equal(relFrames.length, 0);

  mouseChannel.readyState = 'closed';
  for (const fn of closeListeners) fn();
  assert.equal(relFrames.length, 1);
  assert.equal(relFrames[0][0], 0x01);
  const view = new DataView(relFrames[0].buffer, relFrames[0].byteOffset, relFrames[0].byteLength);
  assert.equal(view.getUint16(2, true), Math.round(0.6 * 65535));
  assert.equal(view.getUint16(4, true), Math.round(0.6 * 65535));
});

test('inputSender forwards repeated edge-pinned moves while deduplicating interior moves', async () => {
  const frames = [];
  const channel = {
    readyState: 'open',
    bufferedAmount: 0,
    send(d) {
      frames.push(new Uint8Array(d.slice ? d.slice(0) : d));
    },
  };
  const send = inputSender(channel);

  send({ type: 'pointer', action: 'move', button: 0, buttons: 0, x: 0.5, y: 0.5, modifiers: 0 });
  await new Promise((resolve) => setTimeout(resolve, 6));
  send({ type: 'pointer', action: 'move', button: 0, buttons: 0, x: 0.5, y: 0.5, modifiers: 0 });
  assert.equal(frames.length, 1);

  for (const [x, y] of [
    [0.5, 1],
    [0, 0.5],
    [1, 0.5],
    [0.5, 0],
  ]) {
    const before = frames.length;
    await new Promise((resolve) => setTimeout(resolve, 6));
    send({ type: 'pointer', action: 'move', button: 0, buttons: 0, x, y, modifiers: 0 });
    await new Promise((resolve) => setTimeout(resolve, 6));
    send({ type: 'pointer', action: 'move', button: 0, buttons: 0, x, y, modifiers: 0 });
    assert.equal(frames.length, before + 2);
  }
  send.cancelPending();
});
