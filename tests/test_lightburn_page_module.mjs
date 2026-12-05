import test from 'node:test';
import assert from 'node:assert/strict';
import {uploadNativeFile, installLightBurn} from '../serverless_web/lightburn-integration.js';
import {installPaletteImport} from '../serverless_web/lightburn-palette-import.js';

for (const [origin, allowed] of [
  ['https://serverless-staging.mopa-laser-rasterizer.com', true],
  ['https://mopa-laser-rasterizer.com', true],
  ['https://www.mopa-laser-rasterizer.com', true],
  ['http://mopa-laser-rasterizer.com', false],
  ['https://mopa-laser-rasterizer.com:8443', false],
  ['https://mopa-laser-rasterizer.com.example.org', false],
  ['https://untrusted.example.org', false],
]) {
  test(`History and Vault discovery respect the exact website origin: ${origin}`, t => {
    const messages = [], listeners = [], timers = [];
    const globals = {
      location: {origin},
      window: {
        addEventListener: (...args) => listeners.push(args),
        postMessage: (...args) => messages.push(args),
      },
      document: {
        body: {}, querySelector: () => ({}), querySelectorAll: () => [],
        createElement: () => assert.fail('Controls must not appear without extension discovery'),
      },
      MutationObserver: class { observe() {} },
      setInterval: (...args) => timers.push(args),
    };
    for (const [key, value] of Object.entries(globals)) {
      const descriptor = Object.getOwnPropertyDescriptor(globalThis, key);
      Object.defineProperty(globalThis, key, {value, configurable: true, writable: true});
      t.after(() => descriptor ? Object.defineProperty(globalThis, key, descriptor) : delete globalThis[key]);
    }
    installLightBurn();
    installPaletteImport({});
    assert.equal(messages.length, allowed ? 2 : 0);
    assert.equal(listeners.length, allowed ? 2 : 0);
    assert.equal(timers.length, allowed ? 2 : 0);
    for (const [message, targetOrigin] of messages) {
      assert.deepEqual(message, {type: 'mopa-lightburn-discover'});
      assert.equal(targetOrigin, origin);
    }
  });
}
test('native download omits credentials, rejects HTTP, and discards interrupted chunks', async () => {
  const commands = [];
  const send = async command => {commands.push(command); if (command === 'appendNativeUpload') throw new Error('Storage full'); return {uploadId: 'test'};};
  await assert.rejects(uploadNativeFile('https://example.test/file', 'test.lbrn2', send, () => {}, async (_url, options) => {
    assert.equal(options.credentials, 'omit'); return new Response('<LightBurnProject/>');
  }), /Storage full/);
  assert.deepEqual(commands, ['beginNativeUpload', 'appendNativeUpload', 'discardNativeImport']);
  await assert.rejects(uploadNativeFile('http://example.test/file', 'test.lbrn2', send));
});
test('an interrupted transfer with failed cleanup tells the user to discard partial data', async () => {
  const send = async command => {if (command === 'beginNativeUpload') return {uploadId: 'test'}; throw new Error('Extension unavailable');};
  await assert.rejects(uploadNativeFile('https://example.test/file', 'test.lbrn2', send, () => {}, async () => new Response('<LightBurnProject/>')), /Discard \/ clear result/);
});
