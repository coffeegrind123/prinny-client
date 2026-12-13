#!/usr/bin/env node
/**
 * Drive the web client in Chrome over the DevTools protocol with TRUSTED input.
 * See context/live-testing.md.
 *
 * Trusted input is the point of this file. The browser MCP's `type_text`,
 * `human_type` and `press_key` do not produce what a real keyboard does:
 * `press_key` dispatches untrusted synthetic events that insert nothing, and
 * the typing tools insert text without any keydown at all. Every composer bug
 * so far has lived in the keydown -> beforeinput -> native-insertion path, so a
 * test driven by those tools passes while the bug stands.
 *
 *   cdp.mjs login <session.json>     put a session in localStorage and reload
 *   cdp.mjs goto <url>
 *   cdp.mjs reload
 *   cdp.mjs type <text> [delayMs]    one real keyDown/keyUp pair per character
 *   cdp.mjs key <Name>...            Enter Escape Tab Backspace Delete Arrow* Home End
 *   cdp.mjs chord <mods+key>         e.g. ctrl+k, ctrl+shift+e, ctrl+shift+/ (trusted)
 *   cdp.mjs click <css>              trusted click at the element's centre, scrolled into view if off-screen
 *   cdp.mjs clickxy <x> <y>
 *   cdp.mjs wheel <x> <y> <dy>
 *   cdp.mjs hover <css>              move the pointer onto the element
 *   cdp.mjs composer                 composer text, DOM caret, focus, Slate model
 *   cdp.mjs eval <js>                evaluate an expression, print the value
 *   cdp.mjs shot <file.png>          screenshot of the tab, for a Chrome the browser MCP did not start
 *
 * Env: CDP_PORT (default: found from the running Chrome's command line),
 *      CDP_PAGE (substring of the tab URL to drive, default ":5199").
 */
import { readdirSync, readFileSync, writeFileSync } from 'node:fs';

const PAGE_MATCH = process.env.CDP_PAGE ?? ':5199';

/** Named keys: [key, code, windowsVirtualKeyCode, text]. */
const NAMED_KEYS = {
  Enter: ['Enter', 'Enter', 13, '\r'],
  Escape: ['Escape', 'Escape', 27, ''],
  Tab: ['Tab', 'Tab', 9, ''],
  Backspace: ['Backspace', 'Backspace', 8, ''],
  Delete: ['Delete', 'Delete', 46, ''],
  ArrowUp: ['ArrowUp', 'ArrowUp', 38, ''],
  ArrowDown: ['ArrowDown', 'ArrowDown', 40, ''],
  ArrowLeft: ['ArrowLeft', 'ArrowLeft', 37, ''],
  ArrowRight: ['ArrowRight', 'ArrowRight', 39, ''],
  Home: ['Home', 'Home', 36, ''],
  End: ['End', 'End', 35, ''],
};

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** The browser MCP picks a random port per launch; read it off the process. */
const findPort = () => {
  if (process.env.CDP_PORT) return process.env.CDP_PORT;
  for (const pid of readdirSync('/proc').filter((p) => /^\d+$/.test(p))) {
    let cmdline;
    try {
      cmdline = readFileSync(`/proc/${pid}/cmdline`, 'utf8');
    } catch {
      continue;
    }
    const match = cmdline.match(/--remote-debugging-port=(\d+)/);
    if (match && match[1] !== '0') return match[1];
  }
  throw new Error('no Chrome with --remote-debugging-port found; set CDP_PORT');
};

const connect = async () => {
  const port = findPort();
  const tabs = await (await fetch(`http://127.0.0.1:${port}/json`)).json();
  const tab = tabs.find((t) => t.type === 'page' && t.url.includes(PAGE_MATCH));
  if (!tab) throw new Error(`no tab whose URL contains "${PAGE_MATCH}" (port ${port})`);

  const ws = new WebSocket(tab.webSocketDebuggerUrl);
  await new Promise((resolve, reject) => {
    ws.onopen = resolve;
    ws.onerror = reject;
  });
  let nextId = 0;
  const pending = new Map();
  ws.onmessage = (msg) => {
    const data = JSON.parse(msg.data);
    if (data.id && pending.has(data.id)) {
      pending.get(data.id)(data);
      pending.delete(data.id);
    }
  };
  const send = (method, params = {}) =>
    new Promise((resolve) => {
      nextId += 1;
      pending.set(nextId, resolve);
      ws.send(JSON.stringify({ id: nextId, method, params }));
    });
  return { send, close: () => ws.close() };
};

const evaluate = async (cdp, expression) => {
  const res = await cdp.send('Runtime.evaluate', {
    expression,
    returnByValue: true,
    awaitPromise: true,
  });
  if (res.result?.exceptionDetails) {
    throw new Error(res.result.exceptionDetails.exception?.description ?? 'evaluation failed');
  }
  return res.result?.result?.value;
};

/**
 * US-layout punctuation: char -> [code, windowsVirtualKeyCode, shifted].
 * The virtual key code must be the key's own, never the char code: '.' is 46,
 * which Chrome takes as VK_DELETE and inserts nothing; '-' (45) is Insert, and
 * '(' '&' '%' "'" '$' '#' '!' '"' land on the arrows, Home, End and Page keys.
 */
const PUNCT_KEYS = {
  ' ': ['Space', 32, false],
  '.': ['Period', 190, false], '>': ['Period', 190, true],
  ',': ['Comma', 188, false], '<': ['Comma', 188, true],
  '-': ['Minus', 189, false], '_': ['Minus', 189, true],
  '=': ['Equal', 187, false], '+': ['Equal', 187, true],
  '/': ['Slash', 191, false], '?': ['Slash', 191, true],
  ';': ['Semicolon', 186, false], ':': ['Semicolon', 186, true],
  "'": ['Quote', 222, false], '"': ['Quote', 222, true],
  '[': ['BracketLeft', 219, false], '{': ['BracketLeft', 219, true],
  ']': ['BracketRight', 221, false], '}': ['BracketRight', 221, true],
  '\\': ['Backslash', 220, false], '|': ['Backslash', 220, true],
  '`': ['Backquote', 192, false], '~': ['Backquote', 192, true],
};
const SHIFTED_DIGITS = ')!@#$%^&*(';

const charKey = (ch) => {
  if (/[a-z]/i.test(ch)) {
    return { code: `Key${ch.toUpperCase()}`, keyCode: ch.toUpperCase().charCodeAt(0), shift: ch !== ch.toLowerCase() };
  }
  if (/[0-9]/.test(ch)) {
    return { code: `Digit${ch}`, keyCode: ch.charCodeAt(0), shift: false };
  }
  const digit = SHIFTED_DIGITS.indexOf(ch);
  if (digit >= 0) {
    return { code: `Digit${digit}`, keyCode: 48 + digit, shift: true };
  }
  const punct = PUNCT_KEYS[ch];
  if (punct) {
    return { code: punct[0], keyCode: punct[1], shift: punct[2] };
  }
  // Anything else (emoji, accented letters) has no key of its own: send the
  // text with no key code, so Chrome cannot read it as some control key.
  return { code: '', keyCode: 0, shift: false };
};

const pressChar = async (cdp, ch) => {
  const { code, keyCode, shift } = charKey(ch);
  const base = {
    key: ch,
    code,
    windowsVirtualKeyCode: keyCode,
    nativeVirtualKeyCode: keyCode,
    modifiers: shift ? MODIFIER_BITS.shift : 0,
  };
  await cdp.send('Input.dispatchKeyEvent', { type: 'keyDown', text: ch, unmodifiedText: ch, ...base });
  await cdp.send('Input.dispatchKeyEvent', { type: 'keyUp', ...base });
};

const pressNamed = async (cdp, name) => {
  const def = NAMED_KEYS[name];
  if (!def) throw new Error(`unknown key "${name}" — one of ${Object.keys(NAMED_KEYS).join(' ')}`);
  const [key, code, keyCode, text] = def;
  const base = { key, code, windowsVirtualKeyCode: keyCode, nativeVirtualKeyCode: keyCode };
  // A key that produces text goes as keyDown with that text; one that does not
  // goes as rawKeyDown, which is what Chrome itself sends for it.
  await cdp.send('Input.dispatchKeyEvent', { type: text ? 'keyDown' : 'rawKeyDown', text, ...base });
  await cdp.send('Input.dispatchKeyEvent', { type: 'keyUp', ...base });
};

/** CDP `modifiers` bits. */
const MODIFIER_BITS = { alt: 1, ctrl: 2, meta: 4, shift: 8 };

/** Physical key for a chord's final key — `code` is what hotkey matchers read. */
const chordKey = (name) => {
  if (NAMED_KEYS[name]) {
    const [key, code, keyCode, text] = NAMED_KEYS[name];
    return { key, code, keyCode, text };
  }
  if (/^[a-z]$/i.test(name)) {
    return { key: name.toLowerCase(), code: `Key${name.toUpperCase()}`, keyCode: name.toUpperCase().charCodeAt(0) };
  }
  if (/^[0-9]$/.test(name)) return { key: name, code: `Digit${name}`, keyCode: name.charCodeAt(0) };
  if (name === '/') return { key: '/', code: 'Slash', keyCode: 191 };
  throw new Error(`unsupported chord key "${name}"`);
};

/**
 * A modifier chord as Chrome sends it: each modifier held down, the key with
 * the `modifiers` bitmask set, then everything released in reverse. Without
 * the held modifiers' own keyDowns, handlers reading `evt.ctrlKey` still see
 * it (that comes from the bitmask), but anything tracking held keys does not.
 */
const pressChord = async (cdp, spec) => {
  const parts = spec.split('+');
  const last = parts.pop();
  let modifiers = 0;
  const held = [];
  for (const mod of parts) {
    const bit = MODIFIER_BITS[mod.toLowerCase()];
    if (!bit) throw new Error(`unknown modifier "${mod}" — one of ${Object.keys(MODIFIER_BITS).join(' ')}`);
    modifiers |= bit;
    const name = mod[0].toUpperCase() + mod.slice(1).toLowerCase();
    const def = { key: name === 'Ctrl' ? 'Control' : name, code: `${name === 'Ctrl' ? 'Control' : name}Left`, modifiers };
    held.push(def);
    await cdp.send('Input.dispatchKeyEvent', { type: 'rawKeyDown', ...def });
  }
  const { key, code, keyCode, text } = chordKey(last);
  const base = { key, code, modifiers, windowsVirtualKeyCode: keyCode, nativeVirtualKeyCode: keyCode };
  // Shift+Enter still produces text ("\r"), and Chrome sends it as a keyDown
  // carrying that text; without it no insertLineBreak beforeinput fires.
  // Ctrl, Alt and Meta chords produce no text.
  const typed = text && (modifiers & ~MODIFIER_BITS.shift) === 0 ? text : '';
  await cdp.send('Input.dispatchKeyEvent', { type: typed ? 'keyDown' : 'rawKeyDown', text: typed, ...base });
  await cdp.send('Input.dispatchKeyEvent', { type: 'keyUp', ...base });
  for (const def of held.reverse()) {
    await cdp.send('Input.dispatchKeyEvent', { type: 'keyUp', ...def, modifiers: 0 });
  }
};

/**
 * Centre of the first match, read at the moment of use. Never reuse a position
 * across steps: banners like "Connecting to …" come and go and shift the whole
 * layout by a line, which turns a stale coordinate into a click on the wrong
 * thing — a miss that looks exactly like a broken button.
 */
const centreOf = async (cdp, selector) => {
  const pos = await evaluate(
    cdp,
    `(() => { const el = document.querySelector(${JSON.stringify(selector)});
      if (!el) return null;
      // A point outside the viewport hits nothing, and the click is silently
      // lost. Bring the element in first, but leave one already in view where
      // it is, so a test of layout under the pointer is not disturbed.
      let r = el.getBoundingClientRect();
      const cy = r.y + r.height / 2, cx = r.x + r.width / 2;
      if (cy < 0 || cy > innerHeight || cx < 0 || cx > innerWidth) {
        el.scrollIntoView({ block: 'center', inline: 'center' });
        r = el.getBoundingClientRect();
      }
      const x = r.x + r.width / 2, y = r.y + r.height / 2;
      const hit = document.elementFromPoint(x, y);
      return { x, y, covered: !!hit && hit !== el && !el.contains(hit) ? hit.outerHTML.slice(0, 120) : null };
    })()`,
  );
  if (!pos) throw new Error(`no element matches ${selector}`);
  if (pos.covered) {
    process.stderr.write(`warning: ${selector} is covered at its centre by ${pos.covered}\n`);
  }
  return pos;
};

const clickAt = async (cdp, x, y) => {
  await cdp.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y });
  await cdp.send('Input.dispatchMouseEvent', { type: 'mousePressed', x, y, button: 'left', clickCount: 1 });
  await cdp.send('Input.dispatchMouseEvent', { type: 'mouseReleased', x, y, button: 'left', clickCount: 1 });
};

/**
 * Everything needed to tell the composer's failure modes apart. The DOM caret
 * and Slate's model selection can disagree, and which one is wrong is the whole
 * diagnosis — so both are reported, not just the text.
 */
const COMPOSER_STATE = `(() => {
  const ed = document.querySelector('[data-slate-editor]');
  if (!ed) return { error: 'no composer on screen' };
  const sel = getSelection();
  const active = document.activeElement;
  const describe = (node) => !node ? null
    : node.nodeType === 3 ? 'text:' + JSON.stringify(node.data)
    : node.nodeName + (node.className ? '.' + String(node.className).split(' ')[0] : '');
  const fiberKey = Object.keys(ed).find((k) => k.startsWith('__reactFiber'));
  let fiber = fiberKey && ed[fiberKey];
  while (fiber && !(fiber.memoizedProps && fiber.memoizedProps.editor && fiber.memoizedProps.editor.children)) {
    fiber = fiber.return;
  }
  const editor = fiber && fiber.memoizedProps.editor;
  return {
    text: ed.innerText.replace(/[\\u00a0\\ufeff\\n]/g, ''),
    focus: active === ed ? 'composer' : describe(active),
    domCaret: sel.rangeCount === 0 ? 'none'
      : describe(sel.anchorNode) + '@' + sel.anchorOffset + (ed.contains(sel.anchorNode) ? '' : ' (outside composer)'),
    model: editor ? {
      selection: editor.selection,
      doc: editor.children.map((block) => (block.children || []).map((n) => n.text !== undefined ? n.text : '<' + n.type + '>')),
    } : 'editor not found',
  };
})()`;

const main = async () => {
  const [command, ...args] = process.argv.slice(2);
  if (!command) {
    const header = readFileSync(new URL(import.meta.url), 'utf8').split('*/')[0];
    const usage = header.split('\n').filter((line) => line.startsWith(' *   cdp.mjs'));
    console.log(usage.map((line) => line.slice(3)).join('\n'));
    process.exit(2);
  }

  const cdp = await connect();
  try {
    switch (command) {
      case 'login': {
        const session = JSON.parse(readFileSync(args[0], 'utf8'));
        await evaluate(
          cdp,
          `(() => {
            localStorage.setItem('cinny_access_token', ${JSON.stringify(session.access_token)});
            localStorage.setItem('cinny_device_id', ${JSON.stringify(session.device_id)});
            localStorage.setItem('cinny_user_id', ${JSON.stringify(session.user_id)});
            localStorage.setItem('cinny_hs_base_url', ${JSON.stringify(session.hs_base_url)});
            location.reload(); return true; })()`,
        );
        console.log(`logged in as ${session.user_id}`);
        break;
      }
      case 'goto':
        await cdp.send('Page.navigate', { url: args[0] });
        break;
      case 'reload':
        await evaluate(cdp, 'location.reload(), true');
        break;
      case 'type': {
        const delay = Number(args[1] ?? 40);
        for (const ch of args[0] ?? '') {
          await pressChar(cdp, ch);
          await sleep(delay);
        }
        break;
      }
      case 'key':
        for (const name of args) {
          await pressNamed(cdp, name);
          await sleep(50);
        }
        break;
      case 'chord':
        for (const spec of args) {
          await pressChord(cdp, spec);
          await sleep(50);
        }
        break;
      case 'click': {
        const { x, y } = await centreOf(cdp, args[0]);
        await clickAt(cdp, x, y);
        break;
      }
      case 'clickxy':
        await clickAt(cdp, Number(args[0]), Number(args[1]));
        break;
      // A trusted wheel at x,y — negative dy scrolls up. Setting scrollTop from
      // `eval` is not input: it fires no wheel/pointer event, so anything that
      // tells the reader's scrolling apart from the app's never sees it.
      case 'wheel':
        await cdp.send('Input.dispatchMouseEvent', {
          type: 'mouseWheel',
          x: Number(args[0]),
          y: Number(args[1]),
          deltaX: 0,
          deltaY: Number(args[2]),
        });
        break;
      case 'hover': {
        const { x, y } = await centreOf(cdp, args[0]);
        // Two moves: react-aria's useHover needs a pointer that ENTERS the
        // element, and a single move to where the pointer already is enters
        // nothing.
        await cdp.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: x - 4, y: y - 4 });
        await cdp.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y });
        break;
      }
      case 'composer':
        console.log(JSON.stringify(await evaluate(cdp, COMPOSER_STATE), null, 2));
        break;
      case 'eval':
        console.log(JSON.stringify(await evaluate(cdp, args.join(' '))));
        break;
      case 'shot': {
        const res = await cdp.send('Page.captureScreenshot', { format: 'png' });
        if (res.error) throw new Error(`captureScreenshot: ${res.error.message}`);
        writeFileSync(args[0], Buffer.from(res.result.data, 'base64'));
        console.log(args[0]);
        break;
      }
      default:
        throw new Error(`unknown command "${command}"`);
    }
  } finally {
    cdp.close();
  }
};

main().catch((err) => {
  console.error(err.message);
  process.exit(1);
});
