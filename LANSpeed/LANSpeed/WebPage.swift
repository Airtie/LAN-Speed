// The self-contained page served to phones and tablets. No external requests.
enum WebPage {
    static let html = #"""
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>LAN Speed</title>
<style>
  :root { color-scheme: light dark; --card: rgba(127,127,127,.12); --accent: #0a84ff; }
  body { font: 16px -apple-system, system-ui, sans-serif; max-width: 460px; margin: 0 auto; padding: 24px 16px; text-align: center; }
  #live { font-size: 64px; font-weight: 700; font-variant-numeric: tabular-nums; }
  .muted { opacity: .65; font-size: 13px; }
  .grid { display: grid; grid-template-columns: 1fr 1fr; gap: 10px; margin: 20px 0; }
  .card { background: var(--card); border-radius: 12px; padding: 12px; }
  .card b { display: block; font-size: 22px; margin-top: 4px; font-variant-numeric: tabular-nums; }
  button { width: 100%; padding: 14px; font-size: 17px; font-weight: 600; border: 0; border-radius: 12px; background: var(--accent); color: #fff; }
  button:disabled { opacity: .5; }
</style>
</head>
<body>
<h2>LAN Speed</h2>
<div class="muted">This device to your Mac</div>
<div id="live">0</div>
<div class="muted" id="phase">Ready</div>
<div class="grid">
  <div class="card">Download (Mbps)<b id="down">-</b></div>
  <div class="card">Upload (Mbps)<b id="up">-</b></div>
  <div class="card">Idle ping / jitter (ms)<b id="idle">-</b></div>
  <div class="card">Loaded down / up (ms)<b id="loaded">-</b></div>
  <div class="card">Probes with no reply<b id="loss">-</b></div>
  <div class="card">Added latency (ms)<b id="bloat">-</b></div>
</div>
<button id="start">Start Test</button>
<p class="muted">Browsers run over TCP, which hides packet loss by resending. "No reply" counts probes that took over 2 seconds.</p>
<script>
"use strict";
const $ = id => document.getElementById(id);
const sleep = ms => new Promise(r => setTimeout(r, ms));
const WARMUP = 1500, MEASURE = 7000;

function openProbe() {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket("ws://" + location.host + "/ws");
    const pending = new Map();
    let seq = 0;
    ws.onmessage = e => { const f = pending.get(e.data); if (f) f(); };
    ws.onerror = () => reject(new Error("Could not open the probe channel"));
    ws.onopen = () => resolve({
      ping() {
        return new Promise(done => {
          const id = String(++seq), t0 = performance.now();
          const timer = setTimeout(() => { pending.delete(id); done(null); }, 2000);
          pending.set(id, () => { clearTimeout(timer); pending.delete(id); done(performance.now() - t0); });
          if (ws.readyState === 1) ws.send(id);
        });
      },
      close() { ws.close(); }
    });
  });
}

function summarize(samples) {
  const ok = samples.filter(v => v !== null);
  const sorted = [...ok].sort((a, b) => a - b);
  const m = sorted.length >> 1;
  const median = !sorted.length ? null : sorted.length % 2 ? sorted[m] : (sorted[m - 1] + sorted[m]) / 2;
  let jitter = 0;
  for (let i = 1; i < ok.length; i++) jitter += Math.abs(ok[i] - ok[i - 1]);
  return { median, jitter: ok.length > 1 ? jitter / (ok.length - 1) : null, sent: samples.length, lost: samples.length - ok.length };
}

async function probeFor(probe, ms) {
  const results = [], end = performance.now() + ms;
  while (performance.now() < end) { results.push(probe.ping()); await sleep(100); }
  return summarize(await Promise.all(results));
}

async function downloadWorker(counter, signal) {
  while (!signal.aborted) {
    const res = await fetch("/download?bytes=33554432&r=" + Math.random(), { signal, cache: "no-store" });
    if (!res.ok) throw new Error("Download failed");
    const reader = res.body.getReader();
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      counter.bytes += value.length;
    }
  }
}

// Counts only bytes the Mac confirms it received. Blobs upload far faster than typed
// arrays, and the size adapts so each request takes a fraction of a second on any link.
async function uploadWorker(counter, signal) {
  const max = 8 * 1048576, min = 262144;
  const noise = new Uint8Array(max);
  for (let i = 0; i < max; i += 64) noise[i] = Math.random() * 256;
  const blob = new Blob([noise]);
  let size = min;
  while (!signal.aborted) {
    const t0 = performance.now();
    const res = await fetch("/upload", { method: "POST", body: blob.slice(0, size), signal });
    if (!res.ok) throw new Error("Upload failed");
    counter.bytes += (await res.json()).received;
    const took = performance.now() - t0;
    if (took < 250 && size < max) size *= 2;
    else if (took > 800 && size > min) size /= 2;
  }
}

async function loadPhase(worker, probe, streams) {
  const counter = { bytes: 0 }, abort = new AbortController();
  let failure = null;
  const jobs = Array.from({ length: streams }, () =>
    worker(counter, abort.signal).catch(e => { if (!abort.signal.aborted) failure = e; }));
  try {
    await sleep(WARMUP);
    const startBytes = counter.bytes, t0 = performance.now();
    let lastBytes = startBytes, lastTime = t0;
    const ticker = setInterval(() => {
      const now = performance.now();
      $("live").textContent = ((counter.bytes - lastBytes) * 8 / (now - lastTime) / 1000).toFixed(0);
      lastBytes = counter.bytes; lastTime = now;
    }, 250);
    const latency = await probeFor(probe, MEASURE);
    clearInterval(ticker);
    const mbps = (counter.bytes - startBytes) * 8 / (performance.now() - t0) / 1000;
    if (mbps === 0 && failure) throw failure;
    return { mbps, latency };
  } finally {
    abort.abort();
    await Promise.all(jobs);
  }
}

const fmt = v => v === null ? "-" : v.toFixed(v < 10 ? 1 : 0);

$("start").onclick = async () => {
  $("start").disabled = true;
  ["down", "up", "idle", "loaded", "loss", "bloat"].forEach(i => $(i).textContent = "-");
  let probe;
  try {
    probe = await openProbe();
    $("phase").textContent = "Measuring idle ping";
    const idle = await probeFor(probe, 2500);
    $("idle").textContent = fmt(idle.median) + " / " + fmt(idle.jitter);
    $("phase").textContent = "Download";
    const d = await loadPhase(downloadWorker, probe, 4);
    $("down").textContent = fmt(d.mbps);
    $("phase").textContent = "Upload";
    const u = await loadPhase(uploadWorker, probe, 3);
    $("up").textContent = fmt(u.mbps);
    $("loaded").textContent = fmt(d.latency.median) + " / " + fmt(u.latency.median);
    const all = [idle, d.latency, u.latency];
    const lost = all.reduce((n, s) => n + s.lost, 0), sent = all.reduce((n, s) => n + s.sent, 0);
    $("loss").textContent = (lost / sent * 100).toFixed(1) + "%";
    const worst = Math.max(d.latency.median ?? 0, u.latency.median ?? 0);
    $("bloat").textContent = idle.median === null ? "-" : "+" + fmt(Math.max(0, worst - idle.median));
    $("phase").textContent = "Done";
  } catch (e) {
    $("phase").textContent = "Failed: " + e.message + ". Check that hosting is still on.";
  } finally {
    probe?.close();
    $("live").textContent = "0";
    $("start").disabled = false;
  }
};
</script>
</body>
</html>
"""#
}
