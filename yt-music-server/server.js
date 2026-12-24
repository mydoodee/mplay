const express = require("express");
const cors = require("cors");
const { execFile, spawn } = require("child_process");
const path = require("path");
const fs = require("fs");
const https = require("https");
const http = require("http");
const readline = require("readline");

// โหลดตัวแปรแวดล้อมจากไฟล์ .env (ถ้ามี) โดยไม่เขียนทับ env ของระบบ/Docker
(function loadDotEnv() {
  try {
    const envPath = path.join(__dirname, ".env");
    if (!fs.existsSync(envPath)) return;
    const raw = fs.readFileSync(envPath, "utf8");
    for (const line of raw.split(/\r?\n/)) {
      const trimmed = line.trim();
      if (!trimmed || trimmed.startsWith("#")) continue;
      const eqIdx = trimmed.indexOf("=");
      if (eqIdx <= 0) continue;
      const key = trimmed.slice(0, eqIdx).trim();
      let val = trimmed.slice(eqIdx + 1).trim();
      if (
        (val.startsWith('"') && val.endsWith('"')) ||
        (val.startsWith("'") && val.endsWith("'"))
      ) {
        val = val.slice(1, -1);
      }
      if (key && !process.env[key]) {
        process.env[key] = val;
      }
    }
  } catch (e) {
    console.warn("Failed to load .env:", e.message);
  }
})();

// GVS requires an isolated TLS socket per stream (keepAlive reuse causes 403)
const isolatedHttpsAgent = new https.Agent({ keepAlive: false });
const isolatedHttpAgent = new http.Agent({ keepAlive: false });

const app = express();
app.use(cors());
app.use(express.json({ limit: "15mb" }));
app.use(express.static("public"));
const PORT = process.env.PORT || 3456;

// ============================================
// 🔧 Config
// ============================================
const CONFIG = {
  CACHE_TTL: 25 * 60 * 1000,           // 25 นาที — URL cache (เพลงปกติ)
  LIVE_CACHE_TTL: 3 * 60 * 1000,       // 3 นาที — Live URL หมดอายุเร็วกว่ามาก
  CACHE_MAX: 500,
  CACHE_SWEEP: 50,
  SEARCH_CACHE_TTL: 10 * 60 * 1000,   // 10 นาที — Search cache
  SEARCH_CACHE_MAX: 100,
  BATCH_MAX: 3,                         // 🔧 ลดจาก 15 → 3 เพื่อประหยัด CPU บน QNAP
  YTDLP_TIMEOUT: 30_000,
  MAX_REDIRECTS: 5,
  STREAM_TIMEOUT: 15_000,
  MAX_CONCURRENT_YTDLP: 2,             // 🔧 จำกัด yt-dlp สูงสุด 2 ตัวพร้อมกัน (เฉพาะ CLI fallback)
  LOG: process.env.LOG === "true",

  // 🚀 v88: Persistent worker pool + prewarm isolation + fresh session guard
  POOL_SIZE: parseInt(process.env.POOL_SIZE) || 3,           // 3 Python workers (RAM ~135MB รวม — กัน prewarm บล็อกผู้ใช้กดเล่น)
  MAX_LOW_WORKERS: parseInt(process.env.MAX_LOW_WORKERS) || 1, // จำกัด prewarm เบื้องหลังให้ใช้ได้สูงสุด 1 worker (เหลือ 2 worker ว่างให้คนกดเล่นทันที!)
  WORKER_TIMEOUT: 25_000,                                    // timeout ต่อ 1 งานใน worker
  WORKER_MAX_JOBS: 200,                                      // recycle worker หลังทำครบ N งาน
  PREWARM_ON_SEARCH: parseInt(process.env.PREWARM_ON_SEARCH ?? "4"), // resolve เพลงบนสุดของผลค้นหาล่วงหน้า
  PREWARM_MAX_QUEUE: 24,                                     // คิว prewarm สูงสุด
  MAX_CACHE_TTL: 45 * 60 * 1000,                             // สูงสุด 45 นาที (YouTube VISIONOS URLs มักติด 403 ถ้าเก็บเกิน ~1 ชม.)
  EXPIRE_SAFETY: 20 * 60 * 1000,                             // หมดอายุก่อน YouTube 20 นาที
  CACHE_FILE: process.env.CACHE_FILE || path.join(__dirname, ".cache", "url-cache.json"),
  CACHE_SAVE_INTERVAL: 60_000,
};

const DEFAULT_STREAM_UA =
  "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";

// yt-dlp executable path
const YT_DLP_PATH =
  process.platform === "win32"
    ? path.join(
      process.env.APPDATA || "",
      "Python",
      "Python313",
      "Scripts",
      "yt-dlp.exe",
    )
    : "yt-dlp";

// ============================================
// Logger — ปิดทั้งหมดถ้า LOG=false
// ============================================
const log = {
  info: (...args) => CONFIG.LOG && console.log(...args),
  warn: (...args) => CONFIG.LOG && console.warn(...args),
  error: (...args) => CONFIG.LOG && console.error(...args),
};

// ============================================
// 🔧 Semaphore — จำกัดจำนวน yt-dlp process ที่รันพร้อมกัน
// ป้องกัน CPU 100% บน QNAP เมื่อหลายเครื่องใช้งานพร้อมกัน
// ============================================
let _activeYtDlp = 0;
const _ytDlpQueue = [];

function acquireSemaphore() {
  return new Promise((resolve) => {
    if (_activeYtDlp < CONFIG.MAX_CONCURRENT_YTDLP) {
      _activeYtDlp++;
      resolve();
    } else {
      _ytDlpQueue.push(resolve);
    }
  });
}

function releaseSemaphore() {
  if (_ytDlpQueue.length > 0) {
    const next = _ytDlpQueue.shift();
    next(); // ส่งต่อให้ request ถัดไปที่รอคิวอยู่
  } else {
    _activeYtDlp--;
  }
}

// ============================================
// 🚀 URL Cache & Pending Resolutions (Coalescing)
// ============================================
const urlCache = new Map();
const pendingResolutions = new Map();

function getCachedUrl(videoId) {
  const cached = urlCache.get(videoId);
  if (!cached) return null;
  if (Date.now() < cached.expiresAt) {
    return cached;
  }
  urlCache.delete(videoId);
  return null;
}

// 🚀 v82: TTL ตามเวลาหมดอายุจริงของ YouTube (?expire=...) แทน 25 นาทีตายตัว
function computeExpiresAt(url, isLive) {
  const now = Date.now();
  if (isLive) return now + CONFIG.LIVE_CACHE_TTL;
  let ttl = CONFIG.CACHE_TTL;
  try {
    const u = new URL(url);
    let expire = parseInt(u.searchParams.get("expire"));
    if (!expire) {
      const m = u.pathname.match(/\/expire\/(\d+)/);
      if (m) expire = parseInt(m[1]);
    }
    if (expire) {
      ttl = Math.min(expire * 1000 - now - CONFIG.EXPIRE_SAFETY, CONFIG.MAX_CACHE_TTL);
    }
  } catch { }
  return now + Math.max(ttl, 60_000);
}

function setCachedUrl(videoId, url, isLive = false, isHls = false, userAgent = "") {
  urlCache.delete(videoId); // re-insert → ย้ายไปท้าย Map (LRU-ish)
  urlCache.set(videoId, {
    url,
    isLive,
    isHls,
    userAgent: userAgent || DEFAULT_STREAM_UA,
    timestamp: Date.now(),
    expiresAt: computeExpiresAt(url, isLive),
  });
  if (urlCache.size > CONFIG.CACHE_MAX) {
    const keys = urlCache.keys();
    for (let i = 0; i < CONFIG.CACHE_SWEEP; i++) {
      const key = keys.next().value;
      if (key) urlCache.delete(key);
    }
  }
}

// ============================================
// 🔧 Search Cache & Pending Searches (Coalescing)
// ป้องกันการ spawn yt-dlp ซ้ำเมื่อค้นหาคำเดิม
// ============================================
const searchCache = new Map();
const pendingSearches = new Map();

function getCachedSearch(cacheKey) {
  const cached = searchCache.get(cacheKey);
  if (cached && Date.now() - cached.timestamp < CONFIG.SEARCH_CACHE_TTL) {
    return cached.results;
  }
  searchCache.delete(cacheKey);
  return null;
}

function setCachedSearch(cacheKey, results) {
  searchCache.set(cacheKey, { results, timestamp: Date.now() });
  if (searchCache.size > CONFIG.SEARCH_CACHE_MAX) {
    const keys = searchCache.keys();
    for (let i = 0; i < 20; i++) {
      const key = keys.next().value;
      if (key) searchCache.delete(key);
    }
  }
}

// ============================================
// Utility: Run yt-dlp command (with Semaphore)
// ============================================
function runYtDlp(args, timeoutMs = CONFIG.YTDLP_TIMEOUT) {
  return new Promise((resolve, reject) => {
    const options = {
      maxBuffer: 1024 * 1024 * 10,
      timeout: timeoutMs,
      env: { ...process.env, PYTHONIOENCODING: "utf-8" },
    };
    execFile(YT_DLP_PATH, args, options, (error, stdout, stderr) => {
      if (error) {
        log.error("yt-dlp error:", stderr);
        reject(new Error("yt-dlp failed"));
        return;
      }
      resolve(stdout.trim());
    });
  });
}

// runYtDlp แบบมี Semaphore ป้องกัน CPU spike
async function runYtDlpLimited(args, timeoutMs = CONFIG.YTDLP_TIMEOUT) {
  await acquireSemaphore();
  try {
    return await runYtDlp(args, timeoutMs);
  } finally {
    releaseSemaphore();
  }
}

// ============================================
// 🚀 v82: Persistent yt-dlp Worker Pool (resolver.py)
// - yt-dlp ถูก import ค้างไว้ใน memory → ไม่ต้องเสียเวลาเปิด Python ใหม่ทุกครั้ง
// - คิว 2 ระดับ: "high" = ผู้ใช้กดเล่น/ค้นหา, "low" = prewarm เบื้องหลัง
// - ถ้า worker ใช้ไม่ได้ → fallback ไปใช้ yt-dlp CLI แบบเดิม
// ============================================
const PYTHON_BIN = process.env.PYTHON_BIN || (process.platform === "win32" ? "python" : "python3");
const RESOLVER_SCRIPT = path.join(__dirname, "resolver.py");

class WorkerPool {
  constructor(size) {
    this.size = size;
    this.workers = [];
    this.high = [];
    this.low = [];
    this.seq = 1;
    this.disabled = !fs.existsSync(RESOLVER_SCRIPT);
    this.stats = { done: 0, failed: 0, restarts: 0 };
    this.failStreak = new Array(size).fill(0);
    if (this.disabled) {
      console.warn("⚠️ resolver.py not found — using yt-dlp CLI only");
      return;
    }
    for (let i = 0; i < size; i++) this._spawn(i);
  }

  _spawn(slot) {
    const proc = spawn(PYTHON_BIN, ["-u", RESOLVER_SCRIPT], {
      env: { ...process.env, PYTHONIOENCODING: "utf-8" },
      stdio: ["pipe", "pipe", "pipe"],
    });
    const w = { slot, proc, ready: false, busy: null, jobs: 0, dead: false, stderrTail: [] };
    this.workers[slot] = w;

    readline.createInterface({ input: proc.stderr }).on("line", (line) => {
      const trimmed = line.trim();
      if (!trimmed) return;
      w.stderrTail.push(trimmed);
      if (w.stderrTail.length > 8) w.stderrTail.shift();
      log.warn(`🐍 Worker #${slot} stderr:`, trimmed);
    });

    readline.createInterface({ input: proc.stdout }).on("line", (line) => {
      let msg;
      try { msg = JSON.parse(line); } catch { return; }
      if (msg.ready) {
        w.ready = true;
        this.failStreak[slot] = 0;
        log.info(`🐍 Worker #${slot} ready (yt-dlp ${msg.version})`);
        this._dispatch();
        return;
      }
      const job = w.busy;
      if (!job || msg.id !== job.id) return;
      clearTimeout(job.timer);
      w.busy = null;
      w.jobs++;
      if (msg.ok) { this.stats.done++; job.resolve(msg); }
      else {
        this.stats.failed++;
        log.warn(`🐍 Worker #${slot} job failed:`, msg.error || "worker error");
        job.reject(new Error(msg.error || "worker error"));
      }
      if (w.jobs >= CONFIG.WORKER_MAX_JOBS) this._recycle(w);
      else this._dispatch();
    });

    const onExit = (code) => {
      if (w.dead) return;
      w.dead = true;
      if (w.busy) {
        clearTimeout(w.busy.timer);
        w.busy.reject(new Error("worker exited"));
        w.busy = null;
      }
      this.stats.restarts++;
      if (!w.ready) {
        this.failStreak[slot] = Math.min((this.failStreak[slot] || 0) + 1, 5);
        console.error(
          `🐍 Worker #${slot} exited before ready (code=${code}): ${w.stderrTail.join(" | ")}`
        );
      } else {
        this.failStreak[slot] = 0;
      }
      const delayMs = w.ready ? 1000 : Math.min(2000 * Math.pow(2, this.failStreak[slot] - 1), 30_000);
      setTimeout(() => { if (this.workers[slot] === w) this._spawn(slot); }, delayMs);
    };
    proc.on("exit", onExit);
    proc.on("error", (err) => {
      log.error(`🐍 Worker #${slot} spawn error:`, err.message);
      onExit(-1);
    });
  }

  _recycle(w) {
    w.ready = false;
    try { w.proc.kill(); } catch { }
  }

  get readyCount() {
    return this.workers.filter((w) => w && w.ready && !w.dead).length;
  }

  available() {
    return !this.disabled && this.readyCount > 0;
  }

  run(payload, priority = "high") {
    return new Promise((resolve, reject) => {
      const job = { id: this.seq++, payload, priority, resolve, reject, timer: null };
      if (priority === "low") {
        if (this.low.length >= CONFIG.PREWARM_MAX_QUEUE) {
          return reject(new Error("prewarm queue full"));
        }
        this.low.push(job);
      } else {
        this.high.push(job);
      }
      this._dispatch();
    });
  }

  // ย้ายงาน low → high (เมื่อผู้ใช้กดเล่นเพลงที่กำลังรอ prewarm อยู่)
  promote(predicate) {
    const idx = this.low.findIndex((j) => predicate(j.payload));
    if (idx !== -1) {
      const [job] = this.low.splice(idx, 1);
      job.priority = "high";
      this.high.unshift(job);
      this._dispatch();
    }
  }

  _dispatch() {
    let activeLow = this.workers.filter((w) => w && w.busy && w.busy.priority === "low").length;
    for (const w of this.workers) {
      if (!w || !w.ready || w.dead || w.busy) continue;
      let job = this.high.shift();
      if (!job) {
        if (activeLow >= CONFIG.MAX_LOW_WORKERS) continue;
        job = this.low.shift();
        if (job) activeLow++;
      }
      if (!job) return;
      w.busy = job;
      job.timer = setTimeout(() => {
        if (w.busy === job) {
          log.warn(`⏱ Worker #${w.slot} job timeout — restarting worker`);
          w.busy = null;
          this.stats.failed++;
          job.reject(new Error("worker timeout"));
          this._recycle(w);
        }
      }, CONFIG.WORKER_TIMEOUT);
      try {
        w.proc.stdin.write(JSON.stringify({ id: job.id, ...job.payload }) + "\n");
      } catch (err) {
        clearTimeout(job.timer);
        w.busy = null;
        job.reject(err);
        this._recycle(w);
      }
    }
  }

  shutdown() {
    for (const w of this.workers) {
      if (!w) continue;
      w.dead = true;
      try { w.proc.kill(); } catch { }
    }
  }
}

const pool = new WorkerPool(CONFIG.POOL_SIZE);

// ============================================
// 🚀 v82: Persistent URL cache (รอด restart container)
// ============================================
function loadUrlCache() {
  try {
    const raw = fs.readFileSync(CONFIG.CACHE_FILE, "utf-8");
    const data = JSON.parse(raw);
    const now = Date.now();
    let n = 0;
    for (const [id, entry] of Object.entries(data)) {
      if (entry && entry.url && entry.expiresAt > now && !entry.isLive) {
        urlCache.set(id, entry);
        n++;
      }
    }
    console.log(`💾 Loaded ${n} cached URLs from disk`);
  } catch { }
}

function saveUrlCache() {
  try {
    const now = Date.now();
    const out = {};
    for (const [id, entry] of urlCache) {
      if (!entry.isLive && entry.expiresAt > now) out[id] = entry;
    }
    fs.mkdirSync(path.dirname(CONFIG.CACHE_FILE), { recursive: true });
    const tmp = CONFIG.CACHE_FILE + ".tmp";
    fs.writeFileSync(tmp, JSON.stringify(out));
    fs.renameSync(tmp, CONFIG.CACHE_FILE);
  } catch (err) {
    log.warn("Cache save failed:", err.message);
  }
}

loadUrlCache();
setInterval(saveUrlCache, CONFIG.CACHE_SAVE_INTERVAL).unref();

// ============================================
// 🚀 v82: Prewarm — resolve เพลงล่วงหน้าเบื้องหลัง (priority ต่ำ)
// ทำให้ผู้ใช้กดเพลงแล้วเล่นทันที (cache hit ~50ms)
// ============================================
function prewarm(videoIds) {
  let queued = 0;
  for (const id of videoIds) {
    if (!isValidVideoId(id)) continue;
    if (getCachedUrl(id) || pendingResolutions.has(id)) continue;
    resolveAudioUrl(id, "low").catch(() => null);
    queued++;
  }
  return queued;
}

// ============================================
// Helper: Get audio URL (shared logic)
// Returns: { url, isLive, isHls, userAgent } or null
// ============================================
async function resolveAudioUrl(videoId, priority = "high", opts = {}) {
  const forceFresh = Boolean(opts && opts.fresh);

  // 1. Check Cache (skip only when forceFresh=true)
  if (!forceFresh) {
    const cachedEntry = getCachedUrl(videoId);
    if (cachedEntry) return cachedEntry;
  }

  // 2. Check if already resolving (Request Coalescing)
  if (pendingResolutions.has(videoId)) {
    log.info(`⏳ Coalescing URL request for: ${videoId}`);
    // ผู้ใช้กดเพลงที่กำลังรอ prewarm อยู่ → ดันขึ้นหัวคิว
    if (priority !== "high") return pendingResolutions.get(videoId);
    pool.promote((p) => p.op === "resolve" && p.videoId === videoId);
    const shared = await pendingResolutions.get(videoId);
    if (shared) return shared;
    // prewarm (priority ต่ำ) ล้มเหลว → ลองใหม่แบบ high (มี CLI fallback)
    if (pendingResolutions.has(videoId)) return pendingResolutions.get(videoId);
    const cachedNow = getCachedUrl(videoId);
    if (cachedNow) return cachedNow;
  }

  // 3. Resolve — worker pool ก่อน (เร็ว), ถ้าล้มเหลว fallback เป็น yt-dlp CLI แบบเดิม
  const resolutionPromise = (async () => {
    if (pool.available()) {
      try {
        const t0 = Date.now();
        const r = await pool.run({ op: "resolve", videoId, fresh: forceFresh }, priority);
        if (r && r.url) {
          setCachedUrl(videoId, r.url, !!r.isLive, !!r.isHls, r.userAgent || "");
          log.info(`⚡ Worker resolved ${videoId} in ${Date.now() - t0}ms (${priority}${forceFresh ? ",fresh" : ""}) isLive=${r.isLive}`);
          return getCachedUrl(videoId);
        }
      } catch (err) {
        log.warn(`⚠️ Worker resolve failed for ${videoId}: ${err.message} → CLI fallback`);
        if (priority === "low") {
          // prewarm ล้มเหลว → ไม่ต้อง fallback (ประหยัด CPU) ให้ผู้ใช้กดแล้วค่อยลองใหม่
          return null;
        }
      }
    }
    try {
      // ดึง JSON metadata เพื่อตรวจ is_live + hls_manifest_url
      const infoArgs = [
        `https://www.youtube.com/watch?v=${videoId}`,
        "--no-warnings",
        "--no-playlist",
        "--no-check-certificates",
        "--no-cache-dir",
        "--socket-timeout",
        "8",
        "--retries",
        "1",
        "--extractor-retries",
        "1",
        ...(process.env.YTDLP_PLAYER_CLIENT
          ? ["--extractor-args", `youtube:player_client=${process.env.YTDLP_PLAYER_CLIENT}`]
          : []),
        "--print",
        "%(is_live)s\t%(live_status)s\t%(url)s\t%(hls_manifest_url)s",
        "-f",
        process.env.YTDLP_FORMAT || "bestaudio[ext=m4a]/bestaudio/best",
      ];

      let output = await runYtDlpLimited(infoArgs);
      output = output.split("\n")[0].trim();
      const parts = output.split("\t");

      const rawIsLive = parts[0] || "";
      const liveStatus = parts[1] || "";
      const directUrl = (parts[2] || "").trim();
      const hlsUrl = (parts[3] || "").trim();

      // ตรวจว่าเป็น live หรือไม่
      const isLive = rawIsLive === "True" || liveStatus === "is_live" || liveStatus === "is_upcoming";
      const isHls = isLive && hlsUrl && hlsUrl.startsWith("http");

      const finalUrl = isHls ? hlsUrl : directUrl;

      if (finalUrl) {
        setCachedUrl(videoId, finalUrl, isLive, isHls);
        log.info(`✅ Resolved: ${videoId} isLive=${isLive} isHls=${isHls}`);
        return { url: finalUrl, isLive, isHls };
      }
      return null;
    } catch (err) {
      log.error(`❌ Resolve failed for ${videoId}:`, err.message);
      return null;
    }
  })();

  const tracked = resolutionPromise.finally(() => {
    if (pendingResolutions.get(videoId) === tracked) pendingResolutions.delete(videoId);
  });
  pendingResolutions.set(videoId, tracked);
  return tracked;
}

// ============================================
// API: Search for songs
// GET /api/search?q=keyword&limit=20&offset=0
// ============================================
app.get("/api/search", async (req, res) => {
  try {
    const query = req.query.q;
    const limit = Math.min(parseInt(req.query.limit) || 20, 50);
    const offset = Math.max(parseInt(req.query.offset) || 0, 0);

    if (!query) {
      return res.status(400).json({ error: 'Missing query parameter "q"' });
    }

    // 🔧 Cache Key รวม query + offset + limit
    const cacheKey = `${query.toLowerCase().trim()}__${offset}__${limit}`;

    // 1. ตรวจ Search Cache ก่อน — คืนผลทันทีโดยไม่ต้อง spawn yt-dlp
    const cached = getCachedSearch(cacheKey);
    if (cached) {
      log.info(`⚡ Search cache hit: "${query}"`);
      res.json({ results: cached });
      if (offset === 0 && CONFIG.PREWARM_ON_SEARCH > 0) {
        prewarm(cached.filter((r) => !r.isLive).slice(0, CONFIG.PREWARM_ON_SEARCH).map((r) => r.id));
      }
      return;
    }

    // 2. Coalescing — ถ้ากำลังค้นหาคำเดิมอยู่ ให้รอผลจากอันเดิม
    if (pendingSearches.has(cacheKey)) {
      log.info(`⏳ Coalescing search for: "${query}"`);
      const results = await pendingSearches.get(cacheKey);
      return res.json({ results: results || [] });
    }

    log.info(`🔍 Searching: "${query}" (limit: ${limit}, offset: ${offset})`);

    // 3. รัน yt-dlp (จำกัดด้วย Semaphore)
    const isUrl = query.includes("youtube.com/") || query.includes("youtu.be/");
    const maxResults = offset + limit;
    const searchArg = isUrl ? query : `ytsearch${maxResults}:${query}`;

    const args = [
      searchArg,
      "--flat-playlist",
      "--no-warnings",
      "--playlist-start",
      (offset + 1).toString(),
      "--playlist-end",
      (offset + limit).toString(),
      "--print",
      "%(id)s\t%(title)s\t%(channel)s\t%(duration)s\t%(thumbnail)s",
    ];

    const searchPromise = (async () => {
      // 🚀 v82: ค้นหาผ่าน worker ก่อน (ไม่ต้องเปิด Python ใหม่)
      if (pool.available()) {
        try {
          const r = await pool.run({ op: "search", query, offset, limit }, "high");
          if (r && Array.isArray(r.results)) {
            setCachedSearch(cacheKey, r.results);
            log.info(`⚡ Worker search: "${query}" → ${r.results.length} results`);
            pendingSearches.delete(cacheKey);
            return r.results;
          }
        } catch (err) {
          log.warn(`⚠️ Worker search failed: ${err.message} → CLI fallback`);
        }
      }
      try {
        const output = await runYtDlpLimited(args);
        const lines = output.split("\n").filter((line) => line.trim());

        const results = lines
          .map((line) => {
            const [id, title, artist, duration, thumbnail] = line.split("\t");
            const cleanId = (id || "").trim();
            if (!cleanId) return null;
            const thumb =
              thumbnail && thumbnail.startsWith("http")
                ? thumbnail
                : `https://i.ytimg.com/vi/${cleanId}/mqdefault.jpg`;
            return {
              id: cleanId,
              title: title || "ไม่ระบุชื่อเพลง",
              artist: artist || "ไม่ระบุชื่อศิลปิน",
              duration: parseInt(duration) || 0,
              thumbnail: thumb,
              isLive: duration === "0" || duration === "None", // yt-dlp คืน 0/None สำหรับ live
            };
          })
          .filter(Boolean);

        // บันทึก Cache
        setCachedSearch(cacheKey, results);
        log.info(`✅ Search done & cached: "${query}" → ${results.length} results`);
        return results;
      } catch (err) {
        log.error("Search yt-dlp error:", err.message);
        return null;
      } finally {
        pendingSearches.delete(cacheKey);
      }
    })();

    pendingSearches.set(cacheKey, searchPromise);

    const results = await searchPromise;
    if (results === null) {
      return res.status(500).json({ error: "Search failed" });
    }
    res.json({ results });

    // 🚀 v82: prewarm เพลงบนสุด (หลังส่งผลลัพธ์แล้ว — ไม่ทำให้ค้นหาช้าลง)
    if (offset === 0 && CONFIG.PREWARM_ON_SEARCH > 0) {
      prewarm(results.filter((r) => !r.isLive).slice(0, CONFIG.PREWARM_ON_SEARCH).map((r) => r.id));
    }
  } catch (error) {
    log.error("Search error:", error.message);
    res.status(500).json({ error: "Search failed" });
  }
});

// ============================================
// API: Get song info
// GET /api/info/:videoId
// ============================================
app.get("/api/info/:videoId", async (req, res) => {
  try {
    const { videoId } = req.params;

    if (!isValidVideoId(videoId)) {
      return res.status(400).json({ error: "Invalid video ID" });
    }

    log.info(`ℹ️ Getting info: ${videoId}`);

    const args = [
      `https://www.youtube.com/watch?v=${videoId}`,
      "--no-warnings",
      "--skip-download",
      "--print",
      "%(id)s\t%(title)s\t%(channel)s\t%(duration)s\t%(thumbnail)s\t%(view_count)s",
    ];

    const output = await runYtDlpLimited(args);
    const [id, title, artist, duration, thumbnail, viewCount] =
      output.split("\t");
    const cleanId = (id || "").trim();
    const thumb =
      thumbnail && thumbnail.startsWith("http")
        ? thumbnail
        : `https://i.ytimg.com/vi/${cleanId}/mqdefault.jpg`;

    res.json({
      id: cleanId,
      title: title || "Unknown",
      artist: artist || "Unknown",
      duration: parseInt(duration) || 0,
      thumbnail: thumb,
      viewCount: parseInt(viewCount) || 0,
      isLive: duration === "0" || duration === "None",
    });
  } catch (error) {
    log.error("Info error:", error.message);
    res.status(500).json({ error: "Failed to get info" });
  }
});

// ============================================
// API: Stream audio (proxied)
// GET /api/stream/:videoId
// ============================================
app.get("/api/stream/:videoId", async (req, res) => {
  try {
    const { videoId } = req.params;

    if (!isValidVideoId(videoId)) {
      return res.status(400).json({ error: "Invalid video ID" });
    }

    log.info(`🎵 Streaming: ${videoId}`);

    const resolved = await resolveAudioUrl(videoId);
    if (!resolved) {
      return res.status(404).json({ error: "No audio stream found" });
    }

    const { url: audioUrl, isLive, isHls } = resolved;
    log.info(`🔗 Audio URL resolved for: ${videoId} (isLive=${isLive})`);

    let retriedExpired = false;

    // 🔴 Live/HLS: proxy manifest พร้อม Content-Type ที่ถูกต้อง + redirect + 403/410 retry
    if (isLive || isHls) {
      log.info(`📡 Live stream — proxying HLS manifest: ${videoId}`);
      const proxyHls = (url, depth = 0) => {
        if (depth > CONFIG.MAX_REDIRECTS) {
          if (!res.headersSent) res.status(500).json({ error: "Too many redirects" });
          return;
        }
        const parsedHlsUrl = new URL(url);
        const hlsProtocol = parsedHlsUrl.protocol === "https:" ? https : http;
        const hlsReq = hlsProtocol.get(
          url,
          {
            agent: parsedHlsUrl.protocol === "https:" ? isolatedHttpsAgent : isolatedHttpAgent,
            timeout: CONFIG.STREAM_TIMEOUT,
            headers: {
              "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36",
              "Accept-Encoding": "identity",
            },
          },
          (hlsRes) => {
            if (
              hlsRes.statusCode >= 300 &&
              hlsRes.statusCode < 400 &&
              hlsRes.headers.location
            ) {
              hlsRes.resume();
              proxyHls(hlsRes.headers.location, depth + 1);
              return;
            }
            if ((hlsRes.statusCode === 403 || hlsRes.statusCode === 410) && !retriedExpired) {
              retriedExpired = true;
              hlsRes.resume();
              urlCache.delete(videoId);
              resolveAudioUrl(videoId, "high")
                .then((fresh) => {
                  if (fresh && fresh.url && !res.headersSent) proxyHls(fresh.url, 0);
                  else if (!res.headersSent) res.status(502).json({ error: "HLS unavailable" });
                })
                .catch(() => {
                  if (!res.headersSent) res.status(502).json({ error: "HLS unavailable" });
                });
              return;
            }
            if (!res.headersSent) {
              const status = hlsRes.statusCode >= 200 && hlsRes.statusCode < 300 ? 200 : hlsRes.statusCode;
              res.setHeader("Content-Type", status === 200 ? "application/vnd.apple.mpegurl" : (hlsRes.headers["content-type"] || "text/plain"));
              res.setHeader("Access-Control-Allow-Origin", "*");
              res.setHeader("Cache-Control", "no-cache");
              res.status(status);
              hlsRes.pipe(res);
            }
            hlsRes.on("error", (err) => {
              log.error("HLS upstream stream error:", err.message);
              if (!res.writableEnded) res.end();
            });
          }
        );
        hlsReq.on("timeout", () => hlsReq.destroy(new Error("HLS upstream timeout")));
        hlsReq.on("error", (err) => {
          log.error("HLS proxy error:", err.message);
          if (!res.headersSent) res.status(502).json({ error: "HLS proxy failed" });
        });
        res.on("close", () => {
          if (!res.writableEnded) hlsReq.destroy();
        });
      };
      proxyHls(audioUrl);
      return;
    }

    const isClientRange = Boolean(req.headers.range);
    const proxyStream = (url, streamUa, depth = 0) => {
      if (depth > CONFIG.MAX_REDIRECTS) {
        if (!res.headersSent)
          res.status(500).json({ error: "Too many redirects" });
        return;
      }

      const parsedUrl = new URL(url);
      const protocol = parsedUrl.protocol === "https:" ? https : http;

      const headers = {
        Connection: "close",
        "Accept-Encoding": "identity",
        // ใช้ User-Agent จริงจาก yt-dlp แทน "Mozilla/5.0" สั้นๆ จากแอป เพื่อไม่ให้ YouTube GVS ปฏิเสธ 403
        "User-Agent": streamUa || DEFAULT_STREAM_UA,
        "Range": req.headers.range || "bytes=0-",
      };

      // GVS requires isolated TLS socket per video stream (reusing keep-alive socket causes 403)
      const proxyReq = protocol.get(
        url,
        {
          headers,
          agent: parsedUrl.protocol === "https:" ? isolatedHttpsAgent : isolatedHttpAgent,
          timeout: CONFIG.STREAM_TIMEOUT,
        },
        (proxyRes) => {
          if (
            proxyRes.statusCode >= 300 &&
            proxyRes.statusCode < 400 &&
            proxyRes.headers.location
          ) {
            proxyRes.resume();
            log.info(`↪️ Redirect [${depth}]`);
            proxyStream(proxyRes.headers.location, streamUa, depth + 1);
            return;
          }

          // 🚀 v88: URL ใน cache หมดอายุ/403 → เช็กก่อนว่ามี URL ใหม่กว่าใน cache แล้วหรือยัง (กัน race condition รีโหลดซ้ำ 5 รอบ!)
          // ถ้ายังไม่มี → สั่ง resolver รีเฟรช YouTube session (fresh=true) แล้วลองใหม่ 1 ครั้งทันที
          if ((proxyRes.statusCode === 403 || proxyRes.statusCode === 410) && !retriedExpired) {
            retriedExpired = true;
            proxyRes.resume();
            const currentCached = getCachedUrl(videoId);
            if (currentCached && currentCached.url && currentCached.url !== url) {
              log.info(`♻️ Upstream ${proxyRes.statusCode} for ${videoId} — using newer cached URL`);
              if (!res.headersSent) proxyStream(currentCached.url, currentCached.userAgent, 0);
              return;
            }
            log.warn(`🔁 Upstream ${proxyRes.statusCode} for ${videoId} — refreshing session & re-resolving`);
            if (urlCache.get(videoId)?.url === url) {
              urlCache.delete(videoId);
            }
            resolveAudioUrl(videoId, "high", { fresh: true })
              .then((fresh) => {
                if (fresh && fresh.url && !res.headersSent) proxyStream(fresh.url, fresh.userAgent, 0);
                else if (!res.headersSent) res.status(502).json({ error: "Stream unavailable" });
              })
              .catch(() => {
                if (!res.headersSent) res.status(502).json({ error: "Stream unavailable" });
              });
            return;
          }

          const responseHeaders = {
            "Content-Type": proxyRes.headers["content-type"] || "audio/mp4",
            "Accept-Ranges": "bytes",
            "Cache-Control": "no-cache",
            "Access-Control-Allow-Origin": "*",
            Connection: "keep-alive",
          };

          if (proxyRes.headers["content-length"]) {
            responseHeaders["Content-Length"] =
              proxyRes.headers["content-length"];
          }

          let statusCode = proxyRes.statusCode;
          if (isClientRange && proxyRes.headers["content-range"]) {
            responseHeaders["Content-Range"] = proxyRes.headers["content-range"];
          } else if (!isClientRange && statusCode === 206) {
            statusCode = 200;
          }

          res.writeHead(statusCode, responseHeaders);
          proxyRes.pipe(res);
          proxyRes.on("error", (err) => {
            log.error("Upstream stream error:", err.message);
            if (!res.writableEnded) res.end();
          });
        });

      proxyReq.on("timeout", () => proxyReq.destroy(new Error("Upstream stream timeout")));
      proxyReq.on("error", (error) => {
        log.error("Proxy error:", error.message);
        if (!res.headersSent) res.status(502).json({ error: "Stream failed" });
      });

      res.on("close", () => {
        if (!res.writableEnded) proxyReq.destroy();
      });
    };

    proxyStream(audioUrl, resolved.userAgent);
  } catch (error) {
    log.error("Stream error:", error.message);
    res.status(500).json({ error: "Stream failed" });
  }
});

// ============================================
// API: Get audio URL (direct CDN or Stream Proxy URL)
// GET /api/audio-url/:videoId
// ============================================
app.get("/api/audio-url/:videoId", async (req, res) => {
  try {
    const { videoId } = req.params;

    if (!isValidVideoId(videoId)) {
      return res.status(400).json({ error: "Invalid video ID" });
    }

    log.info(`🔗 Getting audio URL: ${videoId}`);

    const resolved = await resolveAudioUrl(videoId);
    if (!resolved) {
      return res.status(404).json({ error: "No audio stream found" });
    }

    const host = req.get("host") || "music.growkub.com";
    const protocol = req.headers["x-forwarded-proto"] || req.protocol || "https";
    const streamProxyUrl = `${protocol}://${host}/api/stream/${videoId}`;

    // For regular streams, return stream proxy URL so phone avoids YouTube IP lock
    const playbackUrl = (resolved.isLive || resolved.isHls) ? resolved.url : streamProxyUrl;

    res.json({
      url: playbackUrl,
      isLive: resolved.isLive || false,
      isHls: resolved.isHls || false,
    });
  } catch (error) {
    log.error("Audio URL error:", error.message);
    res.status(500).json({ error: "Failed to get audio URL" });
  }
});

// ============================================
// API: Batch pre-resolve URLs
// POST /api/audio-urls
// Body: { videoIds: ["id1", "id2", ...] }
// ============================================
app.post("/api/audio-urls", async (req, res) => {
  try {
    const { videoIds } = req.body;

    if (!Array.isArray(videoIds) || videoIds.length === 0) {
      return res.status(400).json({ error: "Missing or empty videoIds array" });
    }

    // 🔧 จำกัด BATCH_MAX = 3 เพื่อป้องกัน CPU spike บน QNAP
    const batch = videoIds.filter(isValidVideoId).slice(0, CONFIG.BATCH_MAX);

    log.info(`📦 Batch resolving ${batch.length} URLs (max ${CONFIG.BATCH_MAX})...`);

    const host = req.get("host") || "music.growkub.com";
    const protocol = req.headers["x-forwarded-proto"] || req.protocol || "https";

    const results = {};

    // 🚀 v82: ใช้ worker pool (priority ต่ำ) แบบขนาน — คิวจัดการโหลดเอง
    await Promise.all(
      batch.map(async (videoId) => {
        try {
          const resolved = await resolveAudioUrl(videoId, "low");
          if (resolved) {
            const streamProxyUrl = `${protocol}://${host}/api/stream/${videoId}`;
            results[videoId] = (resolved.isLive || resolved.isHls) ? resolved.url : streamProxyUrl;
          } else {
            results[videoId] = null;
          }
        } catch {
          results[videoId] = null;
        }
      }),
    );

    log.info(
      `✅ Batch resolved: ${Object.values(results).filter(Boolean).length}/${batch.length}`,
    );
    res.json({ urls: results });
  } catch (error) {
    log.error("Batch resolve error:", error.message);
    res.status(500).json({ error: "Batch resolve failed" });
  }
});

// ============================================
// API: Health check
// GET /health and /api/health
// ============================================
// ============================================
// 🚀 v82: API: Prewarm (fire-and-forget)
// POST /api/prewarm  Body: { videoIds: ["id1", ...] }
// แอปเรียกตอนนิ้วแตะเพลง / ตอนเปิดแอป เพื่อให้ server resolve ไว้ก่อน
// ============================================
app.post("/api/prewarm", (req, res) => {
  const { videoIds } = req.body || {};
  if (!Array.isArray(videoIds)) {
    return res.status(400).json({ error: "Missing videoIds array" });
  }
  const queued = prewarm(videoIds.slice(0, 10));
  res.status(202).json({ queued });
});

app.get("/health", (req, res) => res.json({ status: "ok" }));
app.get("/api/health", async (req, res) => {
  try {
    const version = await runYtDlp(["--version"]);
    res.json({
      status: "ok",
      server_version: "v82",
      ytdlp_version: version,
      url_cache_size: urlCache.size,
      search_cache_size: searchCache.size,
      active_ytdlp: _activeYtDlp,
      queued_ytdlp: _ytDlpQueue.length,
      pool: {
        size: CONFIG.POOL_SIZE,
        ready: pool.readyCount,
        queued_high: pool.high.length,
        queued_low: pool.low.length,
        ...pool.stats,
      },
      server_time: new Date().toISOString(),
    });
  } catch {
    res.json({
      status: "error",
      message: "yt-dlp not found. Please install: pip install yt-dlp",
      server_time: new Date().toISOString(),
    });
  }
});

// ============================================
// API: Heartbeat & Active Users (Admin Dashboard)
// POST /api/heartbeat , POST /api/admin/users
// ============================================
const activeUsers = new Map();
const USER_TIMEOUT_MS = 5 * 60 * 1000;

setInterval(() => {
  const now = Date.now();
  for (const [deviceId, data] of activeUsers.entries()) {
    if (now - data.lastSeen > USER_TIMEOUT_MS) {
      activeUsers.delete(deviceId);
    }
  }
}, 60 * 1000).unref();

app.post("/api/heartbeat", (req, res) => {
  const { deviceId, deviceName, platform } = req.body || {};
  if (!deviceId) return res.status(400).json({ error: "Missing deviceId" });
  const now = Date.now();
  if (activeUsers.has(deviceId)) {
    const user = activeUsers.get(deviceId);
    user.lastSeen = now;
    user.deviceName = deviceName || user.deviceName;
    user.platform = platform || user.platform;
  } else {
    activeUsers.set(deviceId, {
      firstSeen: now,
      lastSeen: now,
      deviceName: deviceName || "Unknown Device",
      platform: platform || "Unknown",
    });
    log.info(`❤️ Heartbeat new user: ${deviceName} (${platform}) — ${deviceId}`);
  }
  res.json({ status: "ok", success: true, activeUsersCount: activeUsers.size });
});

app.post("/api/admin/users", (req, res) => {
  const { username, password } = req.body || {};
  const adminUser = process.env.ADMIN_USER || "admingrow";
  const adminPass = process.env.ADMIN_PASS || "Kub@987*";
  if (username !== adminUser || password !== adminPass) {
    return res.status(401).json({ error: "Unauthorized" });
  }
  const now = Date.now();
  const users = Array.from(activeUsers.entries()).map(([deviceId, data]) => {
    const durationMs = now - data.firstSeen;
    const hours = Math.floor(durationMs / (1000 * 60 * 60));
    const minutes = Math.floor((durationMs % (1000 * 60 * 60)) / (1000 * 60));
    return {
      deviceId,
      deviceName: data.deviceName,
      platform: data.platform,
      hoursUsed: hours,
      minutesUsed: minutes,
      isOnline: now - data.lastSeen <= USER_TIMEOUT_MS,
      lastSeenISO: new Date(data.lastSeen).toISOString(),
    };
  });
  users.sort((a, b) => new Date(b.lastSeenISO) - new Date(a.lastSeenISO));
  res.json({
    success: true,
    totalOnline: users.filter((u) => u.isOnline).length,
    users,
  });
});

// ============================================
// API: Speech-to-Text (Gemini 2.5 Flash + Groq Whisper v3 + Car Audio DSP)
// POST /api/speech-to-text
// รองรับทั้ง WAV (Android AudioRecord PCM 16kHz) และ M4A (AAC)
// ============================================
const WHISPER_HALLUCINATION_RE =
  /^(sous-titres|subtitles by|amara\.org|mbc|thank you for watching|thanks for watching|ขอบคุณที่รับชม|โปรดติดตามตอนต่อไป|โปรดติดตาม|อย่าลืมกดติดตาม|empty|\.+|\s*)$/i;

function analyzeWavPcm(wavBuffer) {
  if (!wavBuffer || wavBuffer.length <= 44) {
    return { durationMs: 0, maxAbs: 0, rmsDbfs: -96, dcOffset: 0, clippedPct: 0 };
  }
  const sampleCount = Math.floor((wavBuffer.length - 44) / 2);
  let maxAbs = 0;
  let sumSq = 0;
  let sum = 0;
  let clipped = 0;
  for (let i = 44; i + 1 < wavBuffer.length; i += 2) {
    const s = wavBuffer.readInt16LE(i);
    const a = Math.abs(s);
    if (a > maxAbs) maxAbs = a;
    if (a >= 32700) clipped++;
    sum += s;
    sumSq += s * s;
  }
  const rmsNorm = sampleCount > 0 ? Math.sqrt(sumSq / sampleCount) / 32768 : 0;
  const rmsDbfs = rmsNorm > 1e-6 ? Number((20 * Math.log10(rmsNorm)).toFixed(1)) : -96;
  const dcOffset = sampleCount > 0 ? Math.round(sum / sampleCount) : 0;
  const clippedPct = sampleCount > 0 ? Number(((clipped * 100) / sampleCount).toFixed(2)) : 0;
  const durationMs = Math.round((sampleCount * 1000) / 16000);
  return { durationMs, maxAbs, rmsDbfs, dcOffset, clippedPct };
}

/**
 * กรองเสียงรบกวนในห้องโดยสารรถยนต์ด้วย ffmpeg:
 * 1. highpass=130Hz + lowpass=7000Hz: ตัดเสียงหึ่งเครื่องยนต์/แอร์และ DC offset
 * 2. dynaudnorm ก่อน afftdn (สำคัญมาก!): ดันเสียงไมค์รถที่เบา (-42dB) ขึ้นมาก่อนเพื่อไม่ให้ตัวลด noise ลบเสียงพูด
 * 3. afftdn=nr=8:nf=-36: ลดเสียงพัดลม/พื้นถนนเบาๆ หลังเสียงพูดชัดแล้ว
 */
function enhanceCarAudioWithFfmpeg(audioBuffer, format) {
  return new Promise((resolve) => {
    const isWav = String(format).toLowerCase() === "wav";
    const inFile = `/tmp/last_stt_raw.${isWav ? "wav" : "m4a"}`;
    const outFile = "/tmp/last_stt_clean.wav";
    const t0 = Date.now();
    try {
      fs.writeFileSync(inFile, audioBuffer);
    } catch {
      return resolve({ buffer: audioBuffer, isWav, elapsedMs: 0, cleaned: false });
    }

    const args = [
      "-y",
      "-hide_banner",
      "-loglevel", "error",
      "-i", inFile,
      "-af", "highpass=f=130,lowpass=f=7000,dynaudnorm=f=120:g=11:p=0.92:m=35,afftdn=nr=8:nf=-36:tn=1",
      "-ar", "16000",
      "-ac", "1",
      "-c:a", "pcm_s16le",
      outFile,
    ];

    execFile("ffmpeg", args, { timeout: 3500 }, (err) => {
      const elapsedMs = Date.now() - t0;
      if (err) {
        log.warn(`STT ffmpeg cleanup skipped (${elapsedMs}ms):`, err.message);
        return resolve({ buffer: audioBuffer, isWav, elapsedMs, cleaned: false });
      }
      try {
        const cleanedBuf = fs.readFileSync(outFile);
        if (cleanedBuf.length > 44) {
          return resolve({ buffer: cleanedBuf, isWav: true, elapsedMs, cleaned: true });
        }
      } catch { }
      resolve({ buffer: audioBuffer, isWav, elapsedMs, cleaned: false });
    });
  });
}

function postMultipartTranscription({ hostname, apiPath, apiKey, model, lang, prompt, filename, mimeType, audioBuffer }) {
  return new Promise((resolve, reject) => {
    const boundary = "----MPlaySttBoundary" + Math.random().toString(36).substring(2);
    const parts = [];

    const fields = {
      model,
      language: lang,
      temperature: "0.0",
      response_format: "json",
      prompt,
    };

    for (const [key, value] of Object.entries(fields)) {
      parts.push(
        Buffer.from(
          `--${boundary}\r\nContent-Disposition: form-data; name="${key}"\r\n\r\n${value}\r\n`
        )
      );
    }

    parts.push(
      Buffer.from(
        `--${boundary}\r\nContent-Disposition: form-data; name="file"; filename="${filename}"\r\nContent-Type: ${mimeType}\r\n\r\n`
      )
    );
    parts.push(audioBuffer);
    parts.push(Buffer.from(`\r\n--${boundary}--\r\n`));

    const postBody = Buffer.concat(parts);

    const reqUp = https.request(
      {
        hostname,
        path: apiPath,
        method: "POST",
        headers: {
          Authorization: `Bearer ${apiKey}`,
          "Content-Type": `multipart/form-data; boundary=${boundary}`,
          "Content-Length": postBody.length,
        },
        timeout: 14000,
      },
      (resUp) => {
        let body = "";
        resUp.on("data", (chunk) => (body += chunk));
        resUp.on("end", () => {
          resolve({ statusCode: resUp.statusCode || 500, body });
        });
      }
    );

    reqUp.on("timeout", () => {
      reqUp.destroy(new Error("Upstream STT timeout"));
    });
    reqUp.on("error", reject);
    reqUp.write(postBody);
    reqUp.end();
  });
}

function postGeminiTranscription({ apiKey, mimeType, audioBase64, isThai }) {
  return new Promise((resolve, reject) => {
    const instruction = isThai
      ? "ถอดเสียงพูดในไฟล์เสียงที่อัดจากในรถยนต์นี้ให้เป็นคำค้นหาเพลง YouTube (ภาษาไทยหรืออังกฤษตามที่ผู้พูดพูดจริง) อาจมีเสียงแอร์หรือเสียงรถแทรก ให้จับเฉพาะเสียงคนพูดชื่อเพลง ชื่อศิลปิน หรือคำที่พูด ตอบกลับเฉพาะคำที่พูดสั้นๆ ห้ามใส่คำอธิบายหรือเครื่องหมายคำพูด หากไม่มีเสียงคนพูดที่ชัดเจนให้ตอบ EMPTY"
      : "Transcribe this car-cabin voice search audio for YouTube music. Ignore AC/engine background noise and return ONLY the spoken song title, artist, or words with no quotes or explanation. If there is no intelligible speech, return EMPTY.";

    const payload = JSON.stringify({
      contents: [
        {
          parts: [
            { text: instruction },
            { inline_data: { mime_type: mimeType, data: audioBase64 } },
          ],
        },
      ],
      generationConfig: {
        temperature: 0.0,
        maxOutputTokens: 80,
      },
    });
    const postBody = Buffer.from(payload, "utf8");

    const reqUp = https.request(
      {
        hostname: "generativelanguage.googleapis.com",
        path: `/v1beta/models/gemini-3.5-flash-lite:generateContent?key=${encodeURIComponent(apiKey)}`,
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "Content-Length": postBody.length,
        },
        timeout: 14000,
      },
      (resUp) => {
        let body = "";
        resUp.on("data", (chunk) => (body += chunk));
        resUp.on("end", () => {
          resolve({ statusCode: resUp.statusCode || 500, body });
        });
      }
    );

    reqUp.on("timeout", () => {
      reqUp.destroy(new Error("Gemini STT timeout"));
    });
    reqUp.on("error", reject);
    reqUp.write(postBody);
    reqUp.end();
  });
}

app.post("/api/speech-to-text", async (req, res) => {
  try {
    const { audio, locale = "th-TH", format = "m4a" } = req.body;

    if (!audio || typeof audio !== "string") {
      return res.status(400).json({ error: "Missing audio data" });
    }

    const groqKey = (process.env.GROQ_API_KEY || "").trim();
    const geminiKey = (process.env.GEMINI_API_KEY || "").trim();
    const openaiKey = (process.env.OPENAI_API_KEY || "").trim();

    if (!groqKey && !geminiKey && !openaiKey) {
      return res.status(503).json({
        error: "GROQ_API_KEY or GEMINI_API_KEY not configured",
        code: "STT_NOT_CONFIGURED",
      });
    }

    const rawBuffer = Buffer.from(audio, "base64");
    if (rawBuffer.length < 800) {
      return res.json({ text: null, success: true });
    }

    const rawIsWav = String(format).toLowerCase() === "wav";
    const rawStats = rawIsWav ? analyzeWavPcm(rawBuffer) : null;
    if (rawStats && rawStats.maxAbs < 80) {
      log.info(`STT WAV silence skipped (dur=${rawStats.durationMs}ms, maxAbs=${rawStats.maxAbs})`);
      return res.json({ text: null, success: true });
    }

    // กรองเสียงเครื่องยนต์/แอร์ในรถยนต์และเร่งเสียงพูดให้ชัดก่อนส่งเข้า AI
    const enhanced = await enhanceCarAudioWithFfmpeg(rawBuffer, format);
    const finalBuffer = enhanced.buffer;
    const finalIsWav = enhanced.isWav;
    const cleanStats = finalIsWav ? analyzeWavPcm(finalBuffer) : null;

    if (rawStats) {
      log.info(
        `🎙️ STT Audio: dur=${rawStats.durationMs}ms raw(peak=${rawStats.maxAbs}, rms=${rawStats.rmsDbfs}dB, dc=${rawStats.dcOffset}, clip=${rawStats.clippedPct}%)` +
        (cleanStats ? ` -> clean(peak=${cleanStats.maxAbs}, rms=${cleanStats.rmsDbfs}dB, ff=${enhanced.elapsedMs}ms)` : "")
      );
    }

    const isThai = String(locale).toLowerCase().startsWith("th");
    const lang = isThai ? "th" : "en";
    const prompt = isThai
      ? "ชื่อเพลง ชื่อศิลปิน เพลงไทย เพลงลูกทุ่ง หมอลำ เพลงสากล YouTube"
      : "Song title, artist name, YouTube music search";

    const filename = finalIsWav ? "speech.wav" : "speech.m4a";
    const mimeType = finalIsWav ? "audio/wav" : "audio/mp4";
    const finalBase64 = finalBuffer.toString("base64");

    let providerName = "";
    let text = "";
    let lastErrorStatus = 502;
    let lastErrorBody = { error: "Speech recognition failed", code: "STT_UPSTREAM_ERROR" };
    const tStt = Date.now();

    // 1) Primary: Gemini 2.5 Flash (โมเดลเสียงของ Google แม่นภาษาไทย/ชื่อเพลงและทนเสียงรบกวนในรถมาก)
    if (geminiKey) {
      try {
        const upstream = await postGeminiTranscription({
          apiKey: geminiKey,
          mimeType,
          audioBase64: finalBase64,
          isThai,
        });

        if (upstream.statusCode >= 200 && upstream.statusCode < 300) {
          const parsed = JSON.parse(upstream.body);
          providerName = "gemini";
          const rawText = parsed?.candidates?.[0]?.content?.parts?.[0]?.text || "";
          text = String(rawText).trim();
          if (text.toUpperCase() === "EMPTY") text = "";
        } else {
          log.warn(`STT gemini HTTP ${upstream.statusCode}:`, upstream.body);
          lastErrorStatus = (upstream.statusCode === 401 || upstream.statusCode === 403) ? 503 : 502;
          lastErrorBody = {
            error: "Gemini speech recognition error",
            code: (upstream.statusCode === 401 || upstream.statusCode === 403)
              ? "STT_AUTH_FAILED"
              : "STT_UPSTREAM_ERROR",
          };
        }
      } catch (e) {
        log.warn("STT gemini exception:", e.message);
      }
    }

    // 2) Automatic Backup: Groq Whisper Large v3 (ตัวเต็ม 32-layer)
    // ทำงานถ้า Gemini error หรือ Gemini ตอบ EMPTY ทั้งที่สัญญาณเสียงจริงมีความดังพอสมควร (กันพลาดคำพูดเบาๆ ในรถ)
    const shouldSecondOpinion =
      providerName === "gemini" &&
      !text &&
      rawStats &&
      rawStats.maxAbs >= 700 &&
      cleanStats &&
      cleanStats.rmsDbfs > -34;

    if ((!providerName || shouldSecondOpinion) && (groqKey || openaiKey)) {
      const provider = groqKey
        ? {
          name: "groq-v3",
          hostname: "api.groq.com",
          apiPath: "/openai/v1/audio/transcriptions",
          apiKey: groqKey,
          model: "whisper-large-v3",
        }
        : {
          name: "openai",
          hostname: "api.openai.com",
          apiPath: "/v1/audio/transcriptions",
          apiKey: openaiKey,
          model: "whisper-1",
        };

      try {
        const upstream = await postMultipartTranscription({
          hostname: provider.hostname,
          apiPath: provider.apiPath,
          apiKey: provider.apiKey,
          model: provider.model,
          lang,
          prompt,
          filename,
          mimeType: finalIsWav ? "audio/wav" : "audio/m4a",
          audioBuffer: finalBuffer,
        });

        if (upstream.statusCode >= 200 && upstream.statusCode < 300) {
          const parsed = JSON.parse(upstream.body);
          providerName = provider.name;
          text = typeof parsed.text === "string" ? parsed.text.trim() : "";
        } else {
          log.warn(`STT ${provider.name} HTTP ${upstream.statusCode}:`, upstream.body);
          lastErrorStatus = (upstream.statusCode === 401 || upstream.statusCode === 403) ? 503 : 502;
          lastErrorBody = {
            error: upstream.statusCode === 401 || upstream.statusCode === 403
              ? "STT API key invalid or expired"
              : "Speech recognition upstream error",
            code: upstream.statusCode === 401 || upstream.statusCode === 403
              ? "STT_AUTH_FAILED"
              : "STT_UPSTREAM_ERROR",
          };
        }
      } catch (e) {
        log.warn(`STT ${provider.name} exception:`, e.message);
      }
    }

    if (!providerName) {
      return res.status(lastErrorStatus).json(lastErrorBody);
    }

    if (!text || WHISPER_HALLUCINATION_RE.test(text)) {
      log.info(`STT (${providerName}, ${Date.now() - tStt}ms) empty/hallucination filtered: "${text}"`);
      return res.json({ text: null, success: true });
    }

    // ตัดเครื่องหมายวรรคตอน/คำพูดที่เกินมาเวลาค้นหาเพลง
    text = text.replace(/^["'“”]+|["'“”]+$/g, "").replace(/[.,!?]+$/g, "").trim();
    log.info(`🤖 STT (${providerName}, ${format}, ${Date.now() - tStt}ms) recognized: "${text}"`);
    return res.json({ text: text || null, success: true, provider: providerName });
  } catch (error) {
    log.error("Speech-to-text error:", error.message);
    res.status(500).json({ error: "Speech recognition failed" });
  }
});

// ============================================
// Validate videoId — ป้องกัน path traversal / injection
// ============================================
const VALID_VIDEO_ID = /^[a-zA-Z0-9_-]{6,16}$/;
function isValidVideoId(id) {
  return VALID_VIDEO_ID.test(id);
}

// ============================================
// Start Server
// ============================================
app.listen(PORT, () => {
  console.log(`🚀 M-PLAY Server running on port ${PORT} (LOG=${CONFIG.LOG})`);
  console.log(`⚙️  MAX_CONCURRENT_YTDLP=${CONFIG.MAX_CONCURRENT_YTDLP}, BATCH_MAX=${CONFIG.BATCH_MAX}`);
});
