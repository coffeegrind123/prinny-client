#!/usr/bin/env node
/**
 * Runs a local frontend build inside the installed Android app, so that a change
 * can be tried on Android before there is a release with it. See "Android app on
 * an emulator" in context/live-testing.md.
 *
 *   CDP_PORT=9334 android-frontend.mjs <dist-dir>
 *
 * It answers the page's requests from <dist-dir> over DevTools and stays running
 * for as long as that page does. Reload the page once it prints "ready". The
 * native half (Kotlin, Rust, tauri.conf.json, and so the CSP header) is still the
 * installed one: only a release tests that.
 */
import { existsSync, readFileSync, statSync } from 'node:fs';
import { extname, join, resolve, sep } from 'node:path';

const APP = 'http://localhost:44548';
const PORT = process.env.CDP_PORT ?? '9334';
const MIME = {
  '.css': 'text/css',
  '.html': 'text/html',
  '.js': 'text/javascript',
  '.json': 'application/json',
  '.mjs': 'text/javascript',
  '.mp3': 'audio/mpeg',
  '.ogg': 'audio/ogg',
  '.png': 'image/png',
  '.svg': 'image/svg+xml',
  '.wasm': 'application/wasm',
  '.woff2': 'font/woff2',
};

const dist = resolve(process.argv[2] ?? '');
if (!process.argv[2] || !existsSync(join(dist, 'index.html'))) {
  console.error('usage: CDP_PORT=9334 android-frontend.mjs <dist-dir>');
  process.exit(2);
}

const tabs = await (await fetch(`http://127.0.0.1:${PORT}/json`)).json();
const tab = tabs.find((t) => t.type === 'page' && t.url.startsWith(APP));
if (!tab) throw new Error(`no ${APP} page on port ${PORT}`);

const ws = new WebSocket(tab.webSocketDebuggerUrl);
await new Promise((done, failed) => {
  ws.onopen = done;
  ws.onerror = failed;
});

let nextId = 0;
const pending = new Map();
const send = (method, params = {}) =>
  new Promise((done) => {
    nextId += 1;
    pending.set(nextId, done);
    ws.send(JSON.stringify({ id: nextId, method, params }));
  });

const answer = ({ requestId, request }) => {
  const { pathname } = new URL(request.url);
  const file = join(dist, pathname === '/' ? 'index.html' : decodeURIComponent(pathname));
  if (!file.startsWith(dist + sep) || !existsSync(file) || !statSync(file).isFile()) {
    send('Fetch.continueRequest', { requestId });
    return;
  }
  send('Fetch.fulfillRequest', {
    requestId,
    responseCode: 200,
    responseHeaders: [
      { name: 'Content-Type', value: MIME[extname(file)] ?? 'application/octet-stream' },
    ],
    body: readFileSync(file).toString('base64'),
  });
};

ws.onclose = () => process.exit(0);
ws.onmessage = ({ data }) => {
  const message = JSON.parse(data);
  if (message.id) {
    pending.get(message.id)?.(message);
    pending.delete(message.id);
    return;
  }
  if (message.method === 'Fetch.requestPaused') answer(message.params);
};

// The service worker would answer from its own cache of the installed frontend.
await send('Network.enable');
await send('Network.setBypassServiceWorker', { bypass: true });
await send('Fetch.enable', { patterns: [{ urlPattern: `${APP}/*` }] });
console.log('ready');
