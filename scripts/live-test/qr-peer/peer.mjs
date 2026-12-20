// The "other device" for live-testing sign in with QR (MSC4108, 2024) against Prinny.
// It scans: it decodes the QR code from a screenshot of Prinny's dialog.
//
// Setup and the drivers that use it: context/live-testing.md, "OAuth homeserver (Synapse + MAS)".
// Run `npm install` in this folder once; the SDK and the crypto WASM come from cinny/node_modules,
// so the peer runs the same matrix-js-sdk as the client.
//
//   node peer.mjs link   <screenshot.png> <out.json>
//       Plays the NEW device scanning Prinny's "Link New Device" code. Prints the check code
//       and the approval page Prinny should open; writes the tokens and the secrets it received.
//   node peer.mjs signin <screenshot.png> <session.json> <out.json>
//       Plays a SIGNED-IN device (session from `oauth.sh login`) scanning Prinny's "Sign in
//       with QR code". Sets up cross-signing and a key backup first, so there is something to send.
//
// Every step is logged with a timestamp; read the output file while it runs.
import fs from 'node:fs';
import crypto from 'node:crypto';
import jsQR from 'jsqr';
import { PNG } from 'pngjs';

const CINNY = new URL('../../../cinny/node_modules', import.meta.url).pathname;
const sdk = await import(`${CINNY}/matrix-js-sdk/lib/index.js`);
const rz = await import(`${CINNY}/matrix-js-sdk/lib/rendezvous/index.js`);
const wasm = await import(`${CINNY}/@matrix-org/matrix-sdk-crypto-wasm/node.mjs`);
await wasm.initAsync();

const t0 = Date.now();
const log = (...a) => console.log(`[${((Date.now() - t0) / 1000).toFixed(1)}s]`, ...a);
const quiet = { trace() {}, debug() {}, info() {}, warn: console.warn, error: console.error, getChild: () => quiet };
sdk.logger?.setLevel?.('warn');

const decodeQr = (file) => {
  const png = PNG.sync.read(fs.readFileSync(file));
  const found = jsQR(new Uint8ClampedArray(png.data), png.width, png.height);
  if (!found) throw new Error(`no QR code in ${file}`);
  return new Uint8Array(found.binaryData);
};

const ed25519Public = (seedB64) => {
  const seed = Buffer.from(seedB64, 'base64');
  const der = Buffer.concat([Buffer.from('302e020100300506032b657004220420', 'hex'), seed]);
  const key = crypto.createPrivateKey({ key: der, format: 'der', type: 'pkcs8' });
  const jwk = crypto.createPublicKey(key).export({ format: 'jwk' });
  return Buffer.from(jwk.x, 'base64url').toString('base64').replace(/=+$/, '');
};

const [, , mode, png, ...rest] = process.argv;
// Loading the sdk and the WASM takes ~20 s off the 9p mount, and Synapse gives an MSC4108 session
// only 60 s from the moment the code is shown. So start first and wait for the screenshot.
const scan = async () => {
  log('READY, waiting for', png);
  while (!fs.existsSync(png)) await new Promise((r) => setTimeout(r, 100));
  const bytes = decodeQr(png);
  const qr = wasm.QrCodeData.fromBytes(bytes);
  log('QR decoded:', { bytes: bytes.length, mode: qr.mode, rendezvousUrl: qr.rendezvousUrl, serverName: qr.serverName });
  return qr;
};

const onFailure = (reason) => log('FAILURE reported:', reason);

if (mode === 'link') {
  const [out] = rest;
  const qr = await scan();
  if (qr.mode !== wasm.QrCodeIntent.Reciprocate) throw new Error('expected a reciprocate (link) code');
  const session = new rz.MSC4108RendezvousSession({ url: qr.rendezvousUrl, onFailure });
  const channel = new rz.MSC4108SecureChannel(session, qr.publicKey, onFailure);
  const flow = new rz.MSC4108SignInWithQR(channel, true, undefined, onFailure);

  await flow.negotiateProtocols();
  log('CHECK CODE:', flow.checkCode);

  const discovered = await sdk.AutoDiscovery.findClientConfig(qr.serverName);
  // A test server named `localhost` has no .well-known; its rendezvous lives on the homeserver.
  const baseUrl = discovered['m.homeserver']?.base_url ?? rest[1] ?? new URL(qr.rendezvousUrl).origin;
  const metadata = await sdk.createClient({ baseUrl }).getAuthMetadata();
  const clientId = await sdk.OAuth2.registerClient(metadata, {
    client_name: 'QR peer',
    client_uri: 'https://prinny.app/',
    grant_types: ['urn:ietf:params:oauth:grant-type:device_code', 'refresh_token'],
    response_types: undefined,
  });
  const deviceId = 'PEER' + crypto.randomBytes(3).toString('hex').toUpperCase();
  const { verificationUri, userCode } = await flow.deviceAuthorizationGrant({ metadata, clientId, deviceId });
  log('sent protocol', { deviceId, verificationUri, userCode });

  const tokens = await flow.completeLoginOnNewDevice({ clientId });
  log('token response:', { access: !!tokens?.access_token, refresh: !!tokens?.refresh_token, expires_in: tokens?.expires_in });
  const { secrets } = await flow.shareSecrets();
  const me = await sdk.createClient({ baseUrl, accessToken: tokens.access_token }).whoami();
  const result = {
    baseUrl,
    deviceId,
    whoami: me,
    secretsKeys: secrets ? Object.keys(secrets) : null,
    masterPublic: secrets ? ed25519Public(secrets.cross_signing.master_key) : null,
    backupVersion: secrets?.backup?.backup_version ?? null,
  };
  fs.writeFileSync(out, JSON.stringify(result, null, 2));
  log('DONE', result);
  // No close(): as Element's LoginWithQR, leave the rendezvous to expire. A DELETE right after
  // sending lets the other side's next poll (1 s) hit 404 before it reads the message.
  process.exit(0);
}

if (mode === 'signin') {
  const [sessionFile, out] = rest;
  const s = JSON.parse(fs.readFileSync(sessionFile, 'utf8'));
  const mx = sdk.createClient({
    baseUrl: s.hs_base_url,
    accessToken: s.access_token,
    userId: s.user_id,
    deviceId: s.device_id,
    logger: quiet,
  });
  await mx.initRustCrypto({ useIndexedDB: false });
  const c = mx.getCrypto();
  await c.bootstrapCrossSigning({ setupNewCrossSigning: true, authUploadDeviceSigningKeys: (f) => f(null) });
  await c.resetKeyBackup();
  log('peer identity ready:', await c.getCrossSigningStatus(), 'backup', (await c.getActiveSessionBackupVersion()));
  const qr = await scan();
  if (qr.mode !== wasm.QrCodeIntent.Login) throw new Error('expected a login code');

  const session = new rz.MSC4108RendezvousSession({ url: qr.rendezvousUrl, onFailure });
  const channel = new rz.MSC4108SecureChannel(session, qr.publicKey, onFailure);
  const flow = new rz.MSC4108SignInWithQR(channel, true, mx, onFailure);
  await flow.negotiateProtocols();
  log('CHECK CODE:', flow.checkCode);

  const { verificationUri } = await flow.deviceAuthorizationGrant();
  log('APPROVE AT:', verificationUri);
  fs.writeFileSync(out + '.uri', verificationUri ?? '');

  const { secrets } = await flow.shareSecrets();
  const published = await mx.http.authedRequest('POST', '/keys/query', undefined, { device_keys: { [s.user_id]: [] } });
  const result = {
    sentSecrets: secrets ? Object.keys(secrets) : null,
    sentMasterPublic: secrets ? ed25519Public(secrets.cross_signing.master_key) : null,
    publishedMaster: Object.values(published.master_keys[s.user_id].keys)[0],
    backupVersion: secrets?.backup?.backup_version ?? null,
    devices: Object.keys(published.device_keys[s.user_id]),
  };
  fs.writeFileSync(out, JSON.stringify(result, null, 2));
  log('DONE', result);
  // No close(): as Element's LoginWithQR, leave the rendezvous to expire. A DELETE right after
  // sending lets the other side's next poll (1 s) hit 404 before it reads the message.
  mx.stopClient();
  process.exit(0);
}

console.error('usage: peer.mjs link|signin ...');
process.exit(2);
