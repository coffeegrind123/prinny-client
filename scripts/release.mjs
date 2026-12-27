import { getOctokit, context } from "@actions/github";

const WINDOWS_X86_64_ARCHIVE = /x86_64-setup\.nsis\.zip$/;
const WINDOWS_X86_64_SIG = /x86_64-setup\.nsis\.zip\.sig$/;
const WINDOWS_AARCH64_ARCHIVE = /aarch64-setup\.nsis\.zip$/;
const WINDOWS_AARCH64_SIG = /aarch64-setup\.nsis\.zip\.sig$/;

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// A just-uploaded release asset is not immediately servable. GitHub's asset CDN
// answers 503 (or refuses the connection outright) for a short window after the
// upload, and this script runs seconds after the last platform job finishes —
// squarely inside it. 404 is retried for the same reason: the asset exists in
// the API response we are iterating, so a 404 from the download host means "not
// there yet", not "not there".
const RETRYABLE_STATUS = new Set([403, 404, 408, 425, 429, 500, 502, 503, 504]);

async function getAssetSign(url, attempts = 6) {
  let lastError;

  for (let attempt = 1; attempt <= attempts; attempt += 1) {
    try {
      const response = await fetch(url, {
        method: "GET",
        headers: {
          "Content-Type": "application/octet-stream",
        },
      });

      // Without this check an HTTP error body ("Not Found", an S3 XML error, a
      // rate-limit page) is returned as if it were the signature/digest, gets
      // written into release.json, and every client then fails minisign
      // verification ("Invalid encoding in minisign data") — or, for Android,
      // compares its APK against a digest that was never a digest.
      if (response.ok) return await response.text();

      lastError = new Error(`HTTP ${response.status} ${response.statusText}`);
      if (!RETRYABLE_STATUS.has(response.status)) break;
    } catch (err) {
      // Network-level failure, which surfaces as a bare "fetch failed".
      lastError = err instanceof Error ? err : new Error(String(err));
    }

    if (attempt < attempts) {
      const backoff = Math.min(2 ** attempt * 500, 15000) + Math.floor(Math.random() * 250);
      console.log(
        `Retrying ${url} in ${backoff}ms (attempt ${attempt}/${attempts}): ${lastError.message}`
      );
      await sleep(backoff);
    }
  }

  throw new Error(
    `Failed to download ${url} after ${attempts} attempts: ${lastError?.message}`
  );
}

const FEED_NAME = 'release.json';
const PENDING_FEED_NAME = 'release.pending.json';
const RETRY_DELAY_MS = Number(process.env.RETRY_DELAY_MS ?? 5000);

async function withRetries(what, action, attempts = 5) {
  for (let attempt = 1; ; attempt += 1) {
    try {
      return await action();
    } catch (err) {
      if (attempt >= attempts) throw err;
      console.log(`${what} failed (attempt ${attempt}/${attempts}): ${err.message}`);
      await sleep(attempt * RETRY_DELAY_MS);
    }
  }
}

async function createTauriRelease() {
  if (process.env.GITHUB_TOKEN === undefined) {
    throw new Error("GITHUB_TOKEN is not found!");
  }

  const github = getOctokit(process.env.GITHUB_TOKEN);
  const { repos } = github.rest;
  const repoMetaData = {
    owner: context.repo.owner,
    repo: context.repo.repo,
  };

  // CI names the release it just published. Asked seconds later, the tag list
  // can still end at the previous one, whose version the feed would then offer.
  let version = process.env.TAG;
  if (!version) {
    const tagsResult = await repos.listTags({ ...repoMetaData, per_page: 10, page: 1 });
    version = tagsResult.data.find((tag) => tag.name.startsWith("v")).name;
  }
  console.log(`Updater feed for ${version}`);

  const latestRelease = await repos.getReleaseByTag({ ...repoMetaData, tag: version });
  const latestAssets = latestRelease.data.assets;

  // Signed updater artifacts: Windows x86_64 and aarch64 (.nsis.zip), Linux
  // (.AppImage.tar.gz), macOS universal (.app.tar.gz).
  //
  // The two Windows archives are told apart by the architecture in the name
  // build.yml gives them (Prinny_desktop-<arch>-setup.nsis.zip). A bare
  // /\.nsis\.zip$/ would match both, and whichever asset resolved last would
  // become the x86_64 entry: x64 machines offered an ARM installer. darwin-x86_64 and darwin-aarch64 share
  // the same universal artifact. Android uses its own native UpdateChecker
  // (DownloadManager + APK install prompt) with a sha256 instead of minisign.
  const windowsX86_64 = {};
  const windowsAarch64 = {};
  const linuxX86_64 = {};
  const darwinUniversal = {};
  const android = {};

  const promises = latestAssets.map(async (asset) => {
    const { name, browser_download_url } = asset;

    if (WINDOWS_X86_64_ARCHIVE.test(name)) {
      windowsX86_64.url = browser_download_url;
    }
    if (WINDOWS_X86_64_SIG.test(name)) {
      windowsX86_64.signature = await getAssetSign(browser_download_url);
    }

    if (WINDOWS_AARCH64_ARCHIVE.test(name)) {
      windowsAarch64.url = browser_download_url;
    }
    if (WINDOWS_AARCH64_SIG.test(name)) {
      windowsAarch64.signature = await getAssetSign(browser_download_url);
    }

    if (/\.AppImage\.tar\.gz$/.test(name)) {
      linuxX86_64.url = browser_download_url;
    }
    if (/\.AppImage\.tar\.gz\.sig$/.test(name)) {
      linuxX86_64.signature = await getAssetSign(browser_download_url);
    }

    if (/\.app\.tar\.gz$/.test(name)) {
      darwinUniversal.url = browser_download_url;
    }
    if (/\.app\.tar\.gz\.sig$/.test(name)) {
      darwinUniversal.signature = await getAssetSign(browser_download_url);
    }

    // Android: universal APK
    if (/prinny-android-universal\.apk$/.test(name)) {
      android.url = browser_download_url;
      android.version = version;
    }
    if (/prinny-android-universal\.apk\.sha256$/.test(name)) {
      const sha256Text = await getAssetSign(browser_download_url);
      const digest = sha256Text.split(/\s+/)[0];
      // `sha256sum` output is "<64 hex>  <filename>". Anything else (an error
      // page that still returned 200, a truncated download) is not a digest
      // and must not reach the client that verifies against it.
      if (!/^[0-9a-f]{64}$/i.test(digest)) {
        throw new Error(`Malformed sha256 for ${name}: ${JSON.stringify(digest.slice(0, 80))}`);
      }
      android.sha256 = digest.toLowerCase();
    }
  });

  const settled = await Promise.allSettled(promises);
  for (const result of settled) {
    if (result.status === "rejected") {
      console.error(`Asset fetch failed: ${result.reason?.message ?? result.reason}`);
    }
  }

  const releaseData = {
    version,
    notes: `https://github.com/${repoMetaData.owner}/${repoMetaData.repo}/releases/tag/${version}`,
    pub_date: new Date().toISOString(),
    platforms: {},
  };

  // Each desktop platform is only emitted when BOTH the updater archive
  // and its .sig are present. Emitting with an empty signature crashes
  // the updater with "Invalid encoding in minisign data" on download.
  // The Tauri updater plugin deserializes every entry under `platforms`
  // as { signature, url } — adding android here would fail with
  // "missing field signature". Android lives at top-level instead and
  // is read by our native UpdateChecker.kt.
  //
  // A platform whose signature asset EXISTS but could not be downloaded is a
  // different thing from one that was never built, and it must not be treated
  // the same way. On 2026-08-12 the asset CDN 503'd on every .sig in the run;
  // every platform was silently dropped, the job reported success, and the
  // published release.json contained `"platforms": {}` — which every client
  // reports as "None of the fallback platforms were found in the response".
  // That is collected below and made fatal.
  const hasAsset = (pattern) => latestAssets.some((asset) => pattern.test(asset.name));
  const problems = [];

  const emit = (key, obj, sigPattern) => {
    if (obj.url && obj.signature) {
      releaseData.platforms[key] = obj;
      return;
    }
    if (obj.url && hasAsset(sigPattern)) {
      problems.push(`${key}: the signature asset was uploaded but could not be downloaded`);
      return;
    }
    console.log(`No signed ${key} updater artifact (TAURI_SIGNING_PRIVATE_KEY not set, or build failed?)`);
  };
  emit('windows-x86_64', windowsX86_64, WINDOWS_X86_64_SIG);
  emit('windows-aarch64', windowsAarch64, WINDOWS_AARCH64_SIG);
  emit('linux-x86_64', linuxX86_64, /\.AppImage\.tar\.gz\.sig$/);
  emit('darwin-x86_64', darwinUniversal, /\.app\.tar\.gz\.sig$/);
  emit('darwin-aarch64', darwinUniversal, /\.app\.tar\.gz\.sig$/);

  // Android mirrors the desktop emit() guard: BOTH the APK url and its sha256
  // must be present. The client (UpdateChecker.kt) verifies the digest of the
  // downloaded APK, so an entry with a url and no sha256 either fails the
  // update or — worse, if a client ever treated a missing digest as "nothing
  // to check" — installs an unverified APK. No digest, no update offer.
  if (android.url && android.sha256) {
    releaseData.android = android;
  } else if (android.url && hasAsset(/prinny-android-universal\.apk\.sha256$/)) {
    problems.push('android: the .sha256 asset was uploaded but could not be downloaded');
  } else if (android.url) {
    console.log('Android APK found but no .sha256 digest — skipping android entry');
  } else {
    console.log('No android artifact');
  }

  // Publishing a release.json with no platforms at all does not degrade the
  // updater, it disables it: every client reports that none of its fallback
  // platforms were found. There is no situation where that file is the right
  // thing to publish, so fail instead.
  if (Object.keys(releaseData.platforms).length === 0) {
    problems.push('no desktop platforms resolved — release.json would disable the updater');
  }

  // Deliberately before the release.json is replaced below: a failed run must
  // leave the previous, working file in place rather than overwrite it with a
  // worse one. A red build is recoverable by re-running; a published empty
  // release.json breaks updates for everyone until the next release.
  if (problems.length > 0) {
    throw new Error(
      `Refusing to publish release.json:\n  - ${problems.join('\n  - ')}\n` +
        'The assets are present on the release; re-run this job to retry the downloads.'
    );
  }

  // Get or create the "tauri" release used as updater metadata storage
  let tauriRelease;
  try {
    const result = await repos.getReleaseByTag({ ...repoMetaData, tag: 'tauri' });
    tauriRelease = result.data;
  } catch (err) {
    if (err.status === 404) {
      console.log('Creating tauri release for updater metadata...');
      tauriRelease = await repos.createRelease({
        ...repoMetaData,
        tag_name: 'tauri',
        name: 'Updater Metadata',
        body: 'Auto-generated release for Tauri updater metadata. Do not delete.',
        draft: false,
        prerelease: false,
      });
      tauriRelease = tauriRelease.data;
    } else {
      throw err;
    }
  }

  console.log(releaseData);

  // This file is the only place installed clients look for an update, so it is
  // never deleted before its replacement is on GitHub. The new one goes up under
  // another name; only then do two short calls swap them. Every attempt starts
  // from what is really there, since a failed call may have worked after all.
  await withRetries('Replacing release.json', async () => {
    const assets = await repos.listReleaseAssets({
      ...repoMetaData,
      release_id: tauriRelease.id,
      per_page: 100,
    });
    const find = (name) => assets.data.find((asset) => asset.name === name);

    const leftover = find(PENDING_FEED_NAME);
    if (leftover) {
      await repos.deleteReleaseAsset({ ...repoMetaData, asset_id: leftover.id });
    }
    const uploaded = await repos.uploadReleaseAsset({
      ...repoMetaData,
      release_id: tauriRelease.id,
      name: PENDING_FEED_NAME,
      data: JSON.stringify(releaseData, null, 2),
    });

    const previous = find(FEED_NAME);
    if (previous) {
      await repos.deleteReleaseAsset({ ...repoMetaData, asset_id: previous.id });
    }
    await withRetries('Renaming the new release.json', () =>
      repos.updateReleaseAsset({ ...repoMetaData, asset_id: uploaded.data.id, name: FEED_NAME })
    );
  });
}
createTauriRelease();
