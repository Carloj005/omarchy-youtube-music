#!/usr/bin/env node

"use strict";

const assert = require("assert");
const { execFile } = require("child_process");
const { promisify } = require("util");
const execFileAsync = promisify(execFile);
const fs = require("fs");
const http = require("http");
const os = require("os");
const path = require("path");

const PLUGIN_DIR = path.resolve(__dirname, "..");
const Model = require(path.join(PLUGIN_DIR, "Model.js"));
const HELPER = path.join(PLUGIN_DIR, "bin", "ytm-ctl.py");
const enCatalog = JSON.parse(fs.readFileSync(path.join(PLUGIN_DIR, "i18n", "en.json"), "utf8"));
const itCatalog = JSON.parse(fs.readFileSync(path.join(PLUGIN_DIR, "i18n", "it.json"), "utf8"));

function makeT(catalog) {
  return function(key) {
    const v = catalog[key];
    if (v && typeof v === "object") return v.other || key;
    return typeof v === "string" ? v : key;
  };
}

// Replicates Omarchy's multi-pass entity decode loop to verify neutralized text
// cannot reopen HTML/rich-text tags inside shared tooltips or notifications.
function decodeMultiPass(text) {
  const entities = { amp: "&", lt: "<", gt: ">", quot: "\"", apos: "'", nbsp: " " };
  let cur = String(text || "");
  for (let i = 0; i < 4; i++) {
    const next = cur
      .replace(/&#(\d{1,7});/g, (w, n) => {
        const c = parseInt(n, 10);
        return c > 0 && c < 0x110000 ? String.fromCodePoint(c) : w;
      })
      .replace(/&#x([0-9a-f]{1,6});/gi, (w, n) => {
        const c = parseInt(n, 16);
        return c > 0 && c < 0x110000 ? String.fromCodePoint(c) : w;
      })
      .replace(/&([a-z]+);/gi, (w, name) => {
        const hit = entities[name.toLowerCase()];
        return hit === undefined ? w : hit;
      });
    if (next === cur) break;
    cur = next;
  }
  return cur;
}

function testMarkupNeutralization() {
  const payloads = [
    '<img src="https://example.invalid/tracker">Song Title',
    '&lt;img src="https://example.invalid/tracker"&gt;Track',
    '&amp;lt;script&amp;gt;alert(1)&amp;lt;/script&amp;gt;Artist',
    '&#60;a href="https://evil.invalid"&#62;Click&#60;/a&#62;Mix',
    '&#x3C;b&#x3E;Bold&#x3C;/b&#x3E; <svg onload=1>',
    'Track\n\r\t<iframe src="https://tracker.invalid"></iframe>'
  ];

  for (const payload of payloads) {
    const clean = Model.neutralizeMarkup(payload);
    const decoded = decodeMultiPass(clean);
    assert(!decoded.includes("<"), `Leaked '<' from ${payload} -> ${decoded}`);
    assert(!decoded.includes(">"), `Leaked '>' from ${payload} -> ${decoded}`);
    assert(!decoded.includes("example.invalid"), `Leaked tracker tag from ${payload} -> ${decoded}`);
    assert(!/[\x00-\x1f\x7f]/.test(clean), `Leaked control char from ${payload}`);
  }

  // Tooltip sink with markup-shaped title and artist
  const song = Model.normalizeSong({
    title: '<img src="https://example.invalid/t">Burn Me',
    artist: '&lt;b&gt;VIOLENT VIRA&lt;/b&gt;',
    songDuration: 245,
    elapsedSeconds: 30,
    isPaused: false
  });
  const tipEn = Model.buildTooltip(song, true, makeT(enCatalog));
  const tipIt = Model.buildTooltip(song, true, makeT(itCatalog));
  for (const tip of [tipEn, tipIt]) {
    const dec = decodeMultiPass(tip);
    assert(!dec.includes("<") && !dec.includes(">"), `Tooltip leaked markup: ${dec}`);
    assert(dec.includes("Burn Me"), `Tooltip lost title text: ${dec}`);
    assert(dec.includes("VIOLENT VIRA"), `Tooltip lost artist text: ${dec}`);
  }
  console.log("PASS testMarkupNeutralization");
}

function testBoundsAndValidation() {
  // Video IDs
  assert.strictEqual(Model.sanitizeVideoId("dQw4w9WgXcQ"), "dQw4w9WgXcQ");
  assert.strictEqual(Model.sanitizeVideoId("-GOV2xYJ04M"), "-GOV2xYJ04M");
  assert.strictEqual(Model.sanitizeVideoId("../etc/passwd"), "");
  assert.strictEqual(Model.sanitizeVideoId("abc;id"), "");
  assert.strictEqual(Model.sanitizeVideoId("short"), "");

  // Art URLs allowlist
  assert.strictEqual(
    Model.sanitizeArtUrl("https://lh3.googleusercontent.com/abc=w226-h226-l90-rj"),
    "https://lh3.googleusercontent.com/abc=w226-h226-l90-rj"
  );
  assert.strictEqual(
    Model.sanitizeArtUrl("https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg"),
    "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg"
  );
  assert.strictEqual(
    Model.sanitizeArtUrl("file:///tmp/.org.chromium.Chromium.AKFOdR"),
    "file:///tmp/.org.chromium.Chromium.AKFOdR"
  );
  assert.strictEqual(Model.sanitizeArtUrl("http://i.ytimg.com/vi/x/hq.jpg"), "");
  assert.strictEqual(Model.sanitizeArtUrl("https://example.invalid/tracker.png"), "");
  assert.strictEqual(Model.sanitizeArtUrl("https://ytimg.com.evil.invalid/x.png"), "");
  assert.strictEqual(Model.sanitizeArtUrl("file:///etc/passwd"), "");
  assert.strictEqual(Model.sanitizeArtUrl("file:///tmp/.org.chromium.Chromium.abc/../passwd"), "");

  // Long string capping & numeric clamping
  const longTitle = "A".repeat(400);
  const song = Model.normalizeSong({
    title: longTitle,
    artist: "B".repeat(300),
    songDuration: -10,
    elapsedSeconds: 999999,
    imageSrc: "https://evil.invalid/pixel.gif"
  });
  assert(song.title.length <= Model.MAX_STRING_LEN);
  assert(song.artist.length <= Model.MAX_STRING_LEN);
  assert.strictEqual(song.duration, 0);
  assert.strictEqual(song.artUrl, "");

  // Oversized queue capped at MAX_QUEUE_ITEMS
  const hugeItems = [];
  for (let i = 0; i < 150; i++) {
    if (i % 2 === 0) {
      hugeItems.push({
        playlistPanelVideoRenderer: {
          videoId: `vid_${String(i).padStart(7, "0")}`,
          title: { runs: [{ text: `Track ${i}` }] },
          shortBylineText: { runs: [{ text: `Artist ${i}` }] },
          lengthText: { runs: [{ text: "3:10" }] },
          selected: i === 4,
          thumbnail: { thumbnails: [{ url: "https://i.ytimg.com/vi/abc123/default.jpg", width: 226 }] }
        }
      });
    } else {
      hugeItems.push({
        playlistPanelVideoWrapperRenderer: {
          primaryRenderer: {
            playlistPanelVideoRenderer: {
              videoId: `vid_${String(i).padStart(7, "0")}`,
              title: { runs: [{ text: `Wrapped ${i}` }] },
              shortBylineText: { runs: [{ text: `Artist ${i}` }] },
              lengthText: { runs: [{ text: "4:02" }] },
              selected: false
            }
          }
        }
      });
    }
  }
  const queue = Model.normalizeQueue({ items: hugeItems, autoPlaying: true });
  assert.strictEqual(queue.items.length, Model.MAX_QUEUE_ITEMS);
  assert.strictEqual(queue.currentIndex, 4);
  assert.strictEqual(queue.autoPlaying, true);
  assert.strictEqual(queue.items[1].title, "Wrapped 1");

  // Search parser (card shelf + music shelf + dedup + cap)
  const shelfContents = [];
  for (let i = 0; i < 40; i++) {
    shelfContents.push({
      musicResponsiveListItemRenderer: {
        playlistItemData: { videoId: i === 0 ? "topVid12345" : `srch_${String(i).padStart(6, "0")}` },
        flexColumns: [
          { musicResponsiveListItemFlexColumnRenderer: { text: { runs: [{ text: `Result ${i}` }] } } },
          { musicResponsiveListItemFlexColumnRenderer: { text: { runs: [{ text: `Artist ${i} • 3:45` }] } } }
        ],
        thumbnail: {
          musicThumbnailRenderer: {
            thumbnail: { thumbnails: [{ url: "https://lh3.googleusercontent.com/thumb=w226", width: 226 }] }
          }
        }
      }
    });
  }
  const searchRaw = {
    contents: {
      tabbedSearchResultsRenderer: {
        tabs: [
          {
            tabRenderer: {
              content: {
                sectionListRenderer: {
                  contents: [
                    {
                      musicCardShelfRenderer: {
                        title: { runs: [{ text: "Top Song" }] },
                        subtitle: { runs: [{ text: "Song • Top Artist • 3:12" }] },
                        onTap: { watchEndpoint: { videoId: "topVid12345" } },
                        thumbnail: {
                          musicThumbnailRenderer: {
                            thumbnail: { thumbnails: [{ url: "https://lh3.googleusercontent.com/top=w226", width: 226 }] }
                          }
                        }
                      }
                    },
                    {
                      itemSectionRenderer: {
                        contents: [
                          {
                            musicResponsiveListItemRenderer: {
                              playlistItemData: { videoId: "itemSec00001" },
                              flexColumns: [
                                { musicResponsiveListItemFlexColumnRenderer: { text: { runs: [{ text: "Item Section Song" }] } } },
                                { musicResponsiveListItemFlexColumnRenderer: { text: { runs: [{ text: "Artist X • 2:40" }] } } }
                              ]
                            }
                          }
                        ]
                      }
                    },
                    {
                      musicShelfRenderer: {
                        title: { runs: [{ text: "Songs" }] },
                        contents: shelfContents
                      }
                    }
                  ]
                }
              }
            }
          }
        ]
      }
    }
  };
  const results = Model.normalizeSearchResults(searchRaw);
  assert.strictEqual(results.length, Model.MAX_SEARCH_ITEMS);
  assert.strictEqual(results[0].videoId, "topVid12345");
  assert.strictEqual(results[0].title, "Top Song");
  assert.strictEqual(results[0].durationText, "3:12");
  // Duplicate topVid12345 from musicShelfRenderer[0] must be deduplicated
  assert.strictEqual(results.filter((r) => r.videoId === "topVid12345").length, 1);

  // MPRIS PID matching distinguishes YT Music from other Chromium browsers
  assert.strictEqual(
    Model.isYoutubeMusicMpris({ dbusName: "org.mpris.MediaPlayer2.chromium.instance271947", identity: "Chromium" }, [271947]),
    true
  );
  assert.strictEqual(
    Model.isYoutubeMusicMpris({ dbusName: "org.mpris.MediaPlayer2.chromium.instance25666", identity: "Opera" }, [271947]),
    false
  );

  // Time formatting
  assert.strictEqual(Model.formatTime(0), "0:00");
  assert.strictEqual(Model.formatTime(65), "1:05");
  assert.strictEqual(Model.formatTime(3661), "1:01:01");

  console.log("PASS testBoundsAndValidation");
}

function testTranslationsParity() {
  const enKeys = Object.keys(enCatalog).sort();
  const itKeys = Object.keys(itCatalog).sort();
  assert.deepStrictEqual(enKeys, itKeys, "en.json and it.json key sets must match");

  for (const key of enKeys) {
    const enVal = enCatalog[key];
    const itVal = itCatalog[key];
    assert.strictEqual(typeof enVal, typeof itVal, `Type mismatch for ${key}`);
    if (typeof enVal === "object") {
      assert(typeof enVal.one === "string" && typeof enVal.other === "string", `Plural forms missing in en for ${key}`);
      assert(typeof itVal.one === "string" && typeof itVal.other === "string", `Plural forms missing in it for ${key}`);
    } else {
      const enPh = (enVal.match(/%\d+/g) || []).sort();
      const itPh = (itVal.match(/%\d+/g) || []).sort();
      assert.deepStrictEqual(enPh, itPh, `Placeholder mismatch for ${key}: ${enVal} vs ${itVal}`);
    }
  }
  console.log("PASS testTranslationsParity");
}

function testQmlStaticSafety() {
  const panelQml = fs.readFileSync(path.join(PLUGIN_DIR, "Panel.qml"), "utf8");
  const plainQml = fs.readFileSync(path.join(PLUGIN_DIR, "PlainText.qml"), "utf8");

  assert(plainQml.includes("textFormat: Text.PlainText"), "PlainText.qml must set Text.PlainText");
  // Ensure Panel.qml contains no raw QML `Text {` elements (which default to AutoText)
  assert(!/(^|\s)Text\s*\{/.test(panelQml), "Panel.qml must use PlainText instead of raw Text {}");
  // Ensure every Animation duration wraps ms in Style.duration(...)
  const animBlocks = [...panelQml.matchAll(/(?:Number|Color|Property|Rotation)Animation\s*\{[^}]*\}/g)].map((m) => m[0]);
  assert(animBlocks.length > 0, "Expected motion animations in Panel.qml");
  for (const block of animBlocks) {
    const m = block.match(/duration\s*:\s*([^\n;}]+)/);
    assert(m, `Animation missing duration: ${block}`);
    assert(m[1].trim().startsWith("Style.duration("), `Bare animation duration found: ${m[1].trim()}`);
  }
  // Never read Omarchy's internal translation catalog
  assert(!panelQml.includes("Commons.I18n.t("), "Plugin must not call Commons.I18n.t()");
  assert(!panelQml.includes("Qt.formatDate"), "Plugin must not call Qt.formatDate");
  // Search Return/Enter must be explicitly consumed so it cannot bubble to PanelKeyCatcher and toggle playback
  assert(panelQml.includes("Keys.onReturnPressed"), "searchField must consume Return key explicitly");
  assert(panelQml.includes("if (root.activeTab === \"player\") root.togglePlayPause()"), "activateRequested must only toggle playback on player tab");
  console.log("PASS testQmlStaticSafety");
}

async function testPythonHelperWithMockApi() {
  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), "ytm-plugin-test-"));
  const cfgDir = path.join(tmpRoot, "config", "YouTube Music");
  const cacheDir = path.join(tmpRoot, "cache");
  fs.mkdirSync(cfgDir, { recursive: true });
  fs.mkdirSync(cacheDir, { recursive: true });

  // Seed a Pear Desktop config similar to the user's real config
  const cfgPath = path.join(cfgDir, "config.json");
  fs.writeFileSync(cfgPath, JSON.stringify({
    "window-maximized": true,
    options: { tray: false, appVisible: true, resumeOnStart: true },
    plugins: { sponsorblock: { enabled: true }, "do-not-track": { enabled: true } }
  }, null, "\t"));

  const env = {
    ...process.env,
    XDG_CONFIG_HOME: path.join(tmpRoot, "config"),
    XDG_CACHE_HOME: cacheDir
  };

  async function runHelper(args) {
    const { stdout } = await execFileAsync(HELPER, args, { env, encoding: "utf8" });
    return JSON.parse(stdout);
  }

  // 1. Test setup-background (without restart) including high-entropy client ID,
  // legacy client cleanup, 0600 config/backup permissions, 0700 directory tightening,
  // and symlink refusal.
  const preSetupConfig = JSON.stringify({
    "window-maximized": true,
    options: { tray: false, appVisible: true, resumeOnStart: true },
    plugins: {
      sponsorblock: { enabled: true },
      "do-not-track": { enabled: true },
      "api-server": {
        enabled: false,
        secret: "existing-secret-token-1234567890",
        authorizedClients: ["omarchy-ytm-panel"]
      }
    }
  }, null, "\t");
  fs.chmodSync(cfgDir, 0o755);
  fs.writeFileSync(cfgPath, preSetupConfig, { mode: 0o644 });
  fs.chmodSync(cfgPath, 0o644);

  const setupOut = await runHelper(["--port", "26539", "setup-background"]);
  assert.strictEqual(setupOut.configured, true);
  const updatedCfg = JSON.parse(fs.readFileSync(cfgPath, "utf8"));
  assert.strictEqual(updatedCfg["window-maximized"], false, "Must clear window-maximized so Electron does not force window visible");
  assert.strictEqual(updatedCfg.options.tray, true);
  assert.strictEqual(updatedCfg.options.appVisible, false);
  assert.strictEqual(updatedCfg.plugins.sponsorblock.enabled, true, "Must preserve existing plugins");
  assert.strictEqual(updatedCfg.plugins["api-server"].enabled, true);
  assert.strictEqual(updatedCfg.plugins["api-server"].hostname, "127.0.0.1");
  assert.strictEqual(updatedCfg.plugins["api-server"].port, 26539);
  assert.strictEqual(updatedCfg.plugins["api-server"].authStrategy, "AUTH_AT_FIRST");
  assert.strictEqual(updatedCfg.plugins["api-server"].secret, "existing-secret-token-1234567890");
  const authClients = updatedCfg.plugins["api-server"].authorizedClients;
  assert(!authClients.includes("omarchy-ytm-panel"), "Must remove legacy predictable client ID");
  const generatedClientId = authClients.find((c) => /^omarchy-ytm-[0-9a-f]{32}$/.test(c));
  assert(generatedClientId, `Expected 128-bit random client ID, got: ${JSON.stringify(authClients)}`);
  assert.strictEqual(fs.statSync(cfgDir).mode & 0o777, 0o700, "config directory must be tightened to 0700");
  assert.strictEqual(fs.statSync(cfgPath).mode & 0o777, 0o600, "config.json must be 0600");
  const cfgEntries = fs.readdirSync(cfgDir);
  const backupFiles = cfgEntries.filter((name) => name.startsWith("config.json.bak."));
  assert.strictEqual(backupFiles.length, 1, `Expected one timestamped backup, found: ${JSON.stringify(backupFiles)}`);
  assert(!cfgEntries.some((name) => name.startsWith(".ytm-")), `Leftover temp files in config dir: ${JSON.stringify(cfgEntries)}`);
  const backupPath = path.join(cfgDir, backupFiles[0]);
  assert.strictEqual(fs.statSync(backupPath).mode & 0o777, 0o600, "config backup must be 0600");
  assert.strictEqual(fs.readFileSync(backupPath, "utf8"), preSetupConfig, "config backup must preserve pre-setup contents");

  // Verify copy_file_private enforces 0700 dir and 0600 backup mode BEFORE writing any bytes
  await execFileAsync("python3", ["-c", `
import importlib.util, os, shutil, sys, tempfile
spec = importlib.util.spec_from_file_location("ytm_ctl", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

with tempfile.TemporaryDirectory() as root:
    d = os.path.join(root, "YouTube Music")
    os.mkdir(d, 0o755)
    os.chmod(d, 0o755)
    src = os.path.join(d, "config.json")
    dst = os.path.join(d, "config.json.bak.1")
    with open(src, "w", encoding="utf-8") as fh:
        fh.write('{"secret":"super-secret-value"}')
    os.chmod(src, 0o644)

    observed = {}
    orig_copy = shutil.copyfileobj
    def checked_copy(fsrc, fdst, *a, **kw):
        observed["dir_mode"] = os.stat(d).st_mode & 0o777
        st = os.fstat(fdst.fileno())
        observed["dst_mode"] = st.st_mode & 0o777
        observed["dst_size_before_write"] = st.st_size
        return orig_copy(fsrc, fdst, *a, **kw)

    shutil.copyfileobj = checked_copy
    try:
        mod.copy_file_private(src, dst)
    finally:
        shutil.copyfileobj = orig_copy

    assert observed["dir_mode"] == 0o700, f"expected 0700 dir before write, got {oct(observed['dir_mode'])}"
    assert observed["dst_mode"] == 0o600, f"expected 0600 backup before write, got {oct(observed['dst_mode'])}"
    assert observed["dst_size_before_write"] == 0, f"expected empty backup before write, got {observed['dst_size_before_write']}"
    assert (os.stat(dst).st_mode & 0o777) == 0o600, "final backup must be 0600"

    sym_dst = os.path.join(d, "config.json.bak.sym")
    os.symlink(src, sym_dst)
    try:
        mod.copy_file_private(src, sym_dst)
        raise AssertionError("expected symlink destination refusal")
    except OSError as exc:
        assert "refusing_symlink_target" in str(exc)
`, HELPER], { env, encoding: "utf8" });

  // Symlink target must be refused
  const symDir = path.join(tmpRoot, "sym-config", "YouTube Music");
  fs.mkdirSync(symDir, { recursive: true });
  fs.symlinkSync(cfgPath, path.join(symDir, "config.json"));
  const symOut = JSON.parse((await execFileAsync(HELPER, ["--port", "26539", "setup-background"], {
    env: { ...env, XDG_CONFIG_HOME: path.join(tmpRoot, "sym-config") },
    encoding: "utf8"
  })).stdout);
  assert.strictEqual(symOut.ok, false);
  assert.strictEqual(symOut.error, "refusing_symlink_config");

  // 2. Spin up a local 127.0.0.1 mock Pear Desktop API server with JWT auth
  const state = {
    token: "mock-jwt-token-1234567890",
    paused: false,
    volume: 60,
    muted: false,
    likeState: "INDIFFERENT",
    repeatMode: "NONE",
    shuffle: false,
    queue: [
      {
        playlistPanelVideoRenderer: {
          videoId: "track000001",
          title: { runs: [{ text: "First Track" }] },
          shortBylineText: { runs: [{ text: "Artist A" }] },
          lengthText: { runs: [{ text: "3:20" }] },
          selected: true
        }
      },
      {
        playlistPanelVideoRenderer: {
          videoId: "track000002",
          title: { runs: [{ text: "Second Track" }] },
          shortBylineText: { runs: [{ text: "Artist B" }] },
          lengthText: { runs: [{ text: "4:10" }] },
          selected: false
        }
      }
    ],
    oversizeNext: false
  };

  const server = http.createServer((req, res) => {
    let body = "";
    req.on("data", (chunk) => { body += chunk; });
    req.on("end", () => {
      if (req.method === "POST" && req.url === `/auth/${generatedClientId}`) {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ accessToken: state.token }));
        return;
      }
      if (req.method === "POST" && req.url.startsWith("/auth/")) {
        res.writeHead(403, { "Content-Type": "text/plain" });
        res.end("Forbidden");
        return;
      }
      if (req.headers.authorization !== `Bearer ${state.token}`) {
        res.writeHead(401, { "Content-Type": "text/plain" });
        res.end("Unauthorized");
        return;
      }
      if (state.oversizeNext && req.url === "/api/v1/search") {
        state.oversizeNext = false;
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end("{\"blob\":\"" + "x".repeat(2 * 1024 * 1024 + 500) + "\"}");
        return;
      }
      const jsonBody = body ? JSON.parse(body) : {};
      if (req.method === "GET" && req.url === "/api/v1/song") {
        const cur = state.queue.find((q) => q.playlistPanelVideoRenderer.selected) || state.queue[0];
        const r = cur.playlistPanelVideoRenderer;
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({
          title: r.title.runs[0].text,
          artist: r.shortBylineText.runs[0].text,
          album: "Mock Album",
          isPaused: state.paused,
          songDuration: 200,
          elapsedSeconds: 45,
          videoId: r.videoId,
          imageSrc: "https://lh3.googleusercontent.com/mock=w226"
        }));
      } else if (req.method === "GET" && req.url === "/api/v1/volume") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ state: state.volume, isMuted: state.muted }));
      } else if (req.method === "GET" && req.url === "/api/v1/like-state") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ state: state.likeState }));
      } else if (req.method === "GET" && req.url === "/api/v1/repeat-mode") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ mode: state.repeatMode }));
      } else if (req.method === "GET" && req.url === "/api/v1/shuffle") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ state: state.shuffle }));
      } else if (req.method === "GET" && req.url === "/api/v1/queue") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ items: state.queue, autoPlaying: false }));
      } else if (req.method === "POST" && req.url === "/api/v1/toggle-play") {
        state.paused = !state.paused;
        res.writeHead(204); res.end();
      } else if (req.method === "POST" && req.url === "/api/v1/play") {
        state.paused = false;
        res.writeHead(204); res.end();
      } else if (req.method === "POST" && req.url === "/api/v1/volume") {
        state.volume = jsonBody.volume;
        res.writeHead(204); res.end();
      } else if (req.method === "POST" && req.url === "/api/v1/like") {
        state.likeState = state.likeState === "LIKE" ? "INDIFFERENT" : "LIKE";
        res.writeHead(204); res.end();
      } else if (req.method === "POST" && req.url === "/api/v1/switch-repeat") {
        state.repeatMode = state.repeatMode === "NONE" ? "ALL" : (state.repeatMode === "ALL" ? "ONE" : "NONE");
        res.writeHead(204); res.end();
      } else if (req.method === "POST" && req.url === "/api/v1/queue") {
        const entry = {
          playlistPanelVideoRenderer: {
            videoId: jsonBody.videoId,
            title: { runs: [{ text: `Added ${jsonBody.videoId}` }] },
            shortBylineText: { runs: [{ text: "Search Artist" }] },
            lengthText: { runs: [{ text: "2:55" }] },
            selected: false
          }
        };
        if (jsonBody.insertPosition === "INSERT_AFTER_CURRENT_VIDEO") {
          const curIdx = state.queue.findIndex((q) => q.playlistPanelVideoRenderer.selected);
          state.queue.splice((curIdx >= 0 ? curIdx + 1 : state.queue.length), 0, entry);
        } else {
          state.queue.push(entry);
        }
        res.writeHead(204); res.end();
      } else if (req.method === "PATCH" && req.url === "/api/v1/queue") {
        state.queue.forEach((q, idx) => { q.playlistPanelVideoRenderer.selected = (idx === jsonBody.index); });
        res.writeHead(204); res.end();
      } else if (req.method === "POST" && req.url === "/api/v1/search") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({
          contents: {
            tabbedSearchResultsRenderer: {
              tabs: [{
                tabRenderer: {
                  content: {
                    sectionListRenderer: {
                      contents: [{
                        musicShelfRenderer: {
                          title: { runs: [{ text: "Songs" }] },
                          contents: [{
                            musicResponsiveListItemRenderer: {
                              playlistItemData: { videoId: "dQw4w9WgXcQ" },
                              flexColumns: [
                                { musicResponsiveListItemFlexColumnRenderer: { text: { runs: [{ text: "Never Gonna Give You Up" }] } } },
                                { musicResponsiveListItemFlexColumnRenderer: { text: { runs: [{ text: "Rick Astley • 3:32" }] } } }
                              ]
                            }
                          }]
                        }
                      }]
                    }
                  }
                }
              }]
            }
          }
        }));
      } else {
        res.writeHead(404); res.end();
      }
    });
  });

  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const port = server.address().port;

  try {
    // Snapshot with automatic pre-authorized JWT exchange using 128-bit client ID
    const snap = await runHelper(["--port", String(port), "snapshot", "--include-queue"]);
    assert.strictEqual(snap.apiReachable, true);
    assert.strictEqual(snap.authRequired, false);
    assert.strictEqual(snap.song.title, "First Track");
    assert.strictEqual(snap.volume.state, 60);
    assert.strictEqual(snap.queue.items.length, 2);
    const tokenPath = path.join(cacheDir, "omarchy-youtube-music", "token.json");
    assert.strictEqual(fs.statSync(tokenPath).mode & 0o777, 0o600, "token.json must be 0600");

    // Actions
    const afterVol = await runHelper(["--port", String(port), "action", "set-volume", "42"]);
    assert.strictEqual(afterVol.volume.state, 42);

    const afterLike = await runHelper(["--port", String(port), "action", "like"]);
    assert.strictEqual(afterLike.likeState.state, "LIKE");

    const afterRepeat = await runHelper(["--port", String(port), "action", "switch-repeat"]);
    assert.strictEqual(afterRepeat.repeatMode.mode, "ALL");

    // Search
    const searchOut = await runHelper(["--port", String(port), "search", "rick astley"]);
    assert.strictEqual(searchOut.ok, true);
    const parsedSearch = Model.normalizeSearchResults(searchOut.data);
    assert.strictEqual(parsedSearch.length, 1);
    assert.strictEqual(parsedSearch[0].videoId, "dQw4w9WgXcQ");

    // Play video from search inserts after current, jumps, and plays
    const afterPlay = await runHelper(["--port", String(port), "action", "play-video", "dQw4w9WgXcQ"]);
    assert.strictEqual(afterPlay.song.videoId, "dQw4w9WgXcQ");
    assert.strictEqual(afterPlay.song.isPaused, false);

    // Reject oversized response
    state.oversizeNext = true;
    const tooBig = await runHelper(["--port", String(port), "search", "huge"]);
    assert.strictEqual(tooBig.ok, false);
    assert.strictEqual(tooBig.error, "response_too_large");

    // Reject invalid videoId
    const badVid = await runHelper(["--port", String(port), "action", "play-video", "../evil"]);
    assert.strictEqual(badVid.ok, false);
    assert.strictEqual(badVid.error, "invalid_video_id");

    console.log("PASS testPythonHelperWithMockApi");
  } finally {
    server.close();
    fs.rmSync(tmpRoot, { recursive: true, force: true });
  }
}

(async function run() {
  testMarkupNeutralization();
  testBoundsAndValidation();
  testTranslationsParity();
  testQmlStaticSafety();
  await testPythonHelperWithMockApi();
  console.log("ALL TESTS PASSED");
})().catch((err) => {
  console.error(err);
  process.exit(1);
});
