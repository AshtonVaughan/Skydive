import http from "node:http";
import fs from "node:fs";
import path from "node:path";
import os from "node:os";
import { execFile } from "node:child_process";
import { fileURLToPath } from "node:url";
import { createInitialState } from "./initial-state.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const PORT = Number(process.env.PORT || 4789);
const HOST = process.env.HOST || "127.0.0.1";
const DATA_DIR = path.join(__dirname, "data");
const PUBLIC_DIR = path.join(__dirname, "public");
const STATE_FILE = path.join(DATA_DIR, "state.json");
const EVENTS_FILE = path.join(DATA_DIR, "events.jsonl");
const BENCHMARKS_FILE = path.join(DATA_DIR, "benchmarks.jsonl");

fs.mkdirSync(DATA_DIR, { recursive: true });

function loadState() {
  if (fs.existsSync(STATE_FILE)) {
    try {
      return JSON.parse(fs.readFileSync(STATE_FILE, "utf8"));
    } catch {
      // fall through to fresh state
    }
  }
  const initial = createInitialState();
  saveState(initial);
  return initial;
}

function saveState(s) {
  s.meta.updatedAt = new Date().toISOString();
  const tmp = `${STATE_FILE}.tmp.${process.pid}`;
  fs.writeFileSync(tmp, JSON.stringify(s, null, 2));
  fs.renameSync(tmp, STATE_FILE);
}

function appendJsonl(file, obj) {
  fs.appendFileSync(file, JSON.stringify(obj) + "\n");
}

let state = loadState();
const sseClients = new Set();

function broadcast(event, payload) {
  const data = `event: ${event}\ndata: ${JSON.stringify(payload)}\n\n`;
  for (const res of sseClients) {
    try {
      res.write(data);
    } catch {
      sseClients.delete(res);
    }
  }
}

function pushEvent({ agent = "orchestrator", kind = "info", title = "", message = "", meta = null }) {
  const evt = {
    id: `evt-${Date.now()}-${Math.random().toString(36).slice(2, 7)}`,
    ts: new Date().toISOString(),
    agent,
    kind,
    title,
    message,
    ...(meta ? { meta } : {})
  };
  state.events.unshift(evt);
  if (state.events.length > 300) state.events.length = 300;
  appendJsonl(EVENTS_FILE, evt);
  return evt;
}

function recalcPhase0Progress() {
  const total = state.deliverables.length;
  if (!total) return;
  const done = state.deliverables.filter((d) => d.status === "done" || d.status === "verified").length;
  const inProg = state.deliverables.filter((d) => d.status === "in_progress").length;
  const pct = Math.round(((done + inProg * 0.35) / total) * 100);
  const p0 = state.phase.phases.find((p) => p.id === 0);
  if (p0) p0.progress = Math.min(100, pct);
}

// Live macOS M6 telemetry sampler
function sampleMacTelemetry() {
  const totalBytes = os.totalmem();
  const totalGB = +(totalBytes / 1024 ** 3).toFixed(2);
  const load1m = +os.loadavg()[0].toFixed(2);
  const cpuCount = os.cpus().length || 12;

  execFile("/usr/bin/vm_stat", [], { timeout: 1500 }, (err, stdout) => {
    if (err || !stdout) return;
    const pageMatch = stdout.match(/page size of (\d+) bytes/);
    const pageSize = pageMatch ? Number(pageMatch[1]) : 16384;
    const getPages = (label) => {
      const m = stdout.match(new RegExp(`${label}:\\s+(\\d+)\\.`));
      return m ? Number(m[1]) : 0;
    };
    const active = getPages("Pages active");
    const wired = getPages("Pages wired down");
    const compressed = getPages("Pages occupied by compressor");
    const speculative = getPages("Pages speculative");
    const free = getPages("Pages free");
    const inactive = getPages("Pages inactive");

    const usedBytes = (active + wired + compressed) * pageSize;
    const usedGB = +(usedBytes / 1024 ** 3).toFixed(2);
    const availGB = +Math.max(0, totalGB - usedGB).toFixed(2);
    const usedRatio = usedGB / totalGB;
    const pressure = usedRatio > 0.88 ? "critical" : usedRatio > 0.74 ? "warn" : "normal";

    // Measure combined RSS of mach-agent / holo_server processes
    execFile("/bin/ps", ["-axo", "rss=,comm="], { timeout: 1500 }, (_e2, psOut) => {
      let agentKb = 0;
      if (psOut) {
        for (const line of psOut.split("\n")) {
          const m = line.trim().match(/^(\d+)\s+(.+)$/);
          if (!m) continue;
          const kb = Number(m[1]);
          const cmd = m[2].toLowerCase();
          if (cmd.includes("mach-agent") || cmd.includes("mach-bench")) {
            agentKb += kb;
          }
        }
      }
      state.system = {
        memoryTotalGB: totalGB,
        memoryUsedGB: usedGB,
        memoryFreeGB: availGB,
        memoryPressure: pressure,
        activeGB: +((active * pageSize) / 1024 ** 3).toFixed(2),
        wiredGB: +((wired * pageSize) / 1024 ** 3).toFixed(2),
        compressedGB: +((compressed * pageSize) / 1024 ** 3).toFixed(2),
        cacheGB: +(((inactive + speculative + free) * pageSize) / 1024 ** 3).toFixed(2),
        cpuLoad1m: load1m,
        cpuUsagePct: Math.min(100, Math.round((load1m / cpuCount) * 100)),
        agentMemoryGB: +(agentKb / 1024 / 1024).toFixed(2),
        sampledAt: new Date().toISOString()
      };
      broadcast("telemetry", state.system);
    });
  });
}

setInterval(sampleMacTelemetry, 2500);
sampleMacTelemetry();

// SSE heartbeat
setInterval(() => {
  for (const res of sseClients) {
    try {
      res.write(`: ping ${Date.now()}\n\n`);
    } catch {
      sseClients.delete(res);
    }
  }
}, 15000);

function readBody(req) {
  return new Promise((resolve, reject) => {
    let raw = "";
    req.on("data", (chunk) => {
      raw += chunk;
      if (raw.length > 5_000_000) reject(new Error("Body too large"));
    });
    req.on("end", () => {
      if (!raw) return resolve({});
      try {
        resolve(JSON.parse(raw));
      } catch (err) {
        reject(err);
      }
    });
    req.on("error", reject);
  });
}

function sendJson(res, status, obj) {
  const body = JSON.stringify(obj);
  res.writeHead(status, {
    "Content-Type": "application/json; charset=utf-8",
    "Cache-Control": "no-store",
    "Access-Control-Allow-Origin": "*"
  });
  res.end(body);
}

const MIME = {
  ".html": "text/html; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".js": "application/javascript; charset=utf-8",
  ".mjs": "application/javascript; charset=utf-8",
  ".json": "application/json; charset=utf-8",
  ".svg": "image/svg+xml",
  ".png": "image/png"
};

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, `http://${HOST}:${PORT}`);
  const p = url.pathname;

  if (req.method === "OPTIONS") {
    res.writeHead(204, {
      "Access-Control-Allow-Origin": "*",
      "Access-Control-Allow-Methods": "GET, POST, PUT, PATCH, DELETE, OPTIONS",
      "Access-Control-Allow-Headers": "Content-Type"
    });
    return res.end();
  }

  // SSE stream
  if (req.method === "GET" && p === "/api/stream") {
    res.writeHead(200, {
      "Content-Type": "text/event-stream; charset=utf-8",
      "Cache-Control": "no-cache, no-transform",
      Connection: "keep-alive",
      "X-Accel-Buffering": "no",
      "Access-Control-Allow-Origin": "*"
    });
    res.write(`event: state\ndata: ${JSON.stringify(state)}\n\n`);
    sseClients.add(res);
    req.on("close", () => sseClients.delete(res));
    return;
  }

  // Read full state
  if (req.method === "GET" && p === "/api/state") {
    return sendJson(res, 200, state);
  }

  // Health check
  if (req.method === "GET" && p === "/api/health") {
    return sendJson(res, 200, { ok: true, clients: sseClients.size, updatedAt: state.meta.updatedAt });
  }

  try {
    // Update agent status/task/metrics
    if (req.method === "POST" && p.startsWith("/api/agent/")) {
      const id = decodeURIComponent(p.slice("/api/agent/".length));
      const body = await readBody(req);
      const existing = state.agents[id] || {
        id,
        name: body.name || id,
        model: body.model || "custom",
        config: body.config || "",
        role: body.role || "Sub-agent",
        color: body.color || "#38bdf8",
        status: "online",
        currentTask: "",
        sessionId: null,
        turns: 0,
        tokensUsed: 0,
        estimatedCostUsd: 0,
        lastActive: new Date().toISOString(),
        metrics: { completedTasks: 0, findingsLogged: 0 }
      };
      const updated = {
        ...existing,
        ...body,
        id,
        metrics: { ...(existing.metrics || {}), ...(body.metrics || {}) },
        lastActive: new Date().toISOString()
      };
      if (body.incrementTurns) {
        updated.turns = (existing.turns || 0) + Number(body.incrementTurns);
        delete updated.incrementTurns;
      }
      state.agents[id] = updated;
      if (body.logMessage) {
        pushEvent({
          agent: id,
          kind: body.logKind || "status",
          title: body.logTitle || `${updated.name} → ${updated.status}`,
          message: body.logMessage
        });
        delete updated.logMessage;
        delete updated.logKind;
        delete updated.logTitle;
      }
      saveState(state);
      broadcast("state", state);
      return sendJson(res, 200, { ok: true, agent: updated });
    }

    // Log event / finding / agent comm
    if (req.method === "POST" && p === "/api/log") {
      const body = await readBody(req);
      const evt = pushEvent({
        agent: body.agent || "orchestrator",
        kind: body.kind || "info",
        title: body.title || "",
        message: body.message || "",
        meta: body.meta || null
      });
      if (state.agents[evt.agent]) {
        state.agents[evt.agent].lastActive = evt.ts;
        if (evt.kind === "finding") {
          state.agents[evt.agent].metrics.findingsLogged =
            (state.agents[evt.agent].metrics.findingsLogged || 0) + 1;
        }
      }
      saveState(state);
      broadcast("event", evt);
      broadcast("state", state);
      return sendJson(res, 200, { ok: true, event: evt });
    }

    // Update deliverable
    if (req.method === "POST" && p.startsWith("/api/deliverable/")) {
      const id = decodeURIComponent(p.slice("/api/deliverable/".length));
      const body = await readBody(req);
      let item = state.deliverables.find((d) => d.id.toLowerCase() === id.toLowerCase());
      if (!item) {
        item = {
          id,
          track: body.track || "Custom",
          title: body.title || id,
          owner: body.owner || "orchestrator",
          status: body.status || "in_progress",
          confidence: body.confidence || null,
          summary: body.summary || "",
          updatedAt: new Date().toISOString()
        };
        state.deliverables.push(item);
      } else {
        Object.assign(item, body, { updatedAt: new Date().toISOString() });
      }
      recalcPhase0Progress();
      pushEvent({
        agent: item.owner === "unassigned" ? "orchestrator" : item.owner,
        kind: item.status === "done" || item.status === "verified" ? "milestone" : "status",
        title: `Deliverable ${item.id} (${item.status})`,
        message: item.summary || item.title
      });
      saveState(state);
      broadcast("state", state);
      return sendJson(res, 200, { ok: true, deliverable: item });
    }

    // Record benchmark run
    if (req.method === "POST" && p === "/api/benchmark") {
      const body = await readBody(req);
      const run = {
        id: `run-${Date.now()}-${Math.random().toString(36).slice(2, 6)}`,
        ts: new Date().toISOString(),
        suite: (body.suite || "A").toUpperCase(),
        name: body.name || `Run ${state.benchmarks.runs.length + 1}`,
        tag: body.tag || "measured", // measured | hypothesis | published
        agent: body.agent || "orchestrator",
        meanMs: body.meanMs != null ? Number(body.meanMs) : null,
        medianMs: body.medianMs != null ? Number(body.medianMs) : null,
        p95Ms: body.p95Ms != null ? Number(body.p95Ms) : null,
        p99Ms: body.p99Ms != null ? Number(body.p99Ms) : null,
        cpm: body.cpm != null ? Number(body.cpm) : null,
        aps: body.aps != null ? Number(body.aps) : body.cpm != null ? +(Number(body.cpm) / 60).toFixed(2) : null,
        accuracyPct: body.accuracyPct != null ? Number(body.accuracyPct) : null,
        wrongClicksPerMin: body.wrongClicksPerMin != null ? Number(body.wrongClicksPerMin) : null,
        notes: body.notes || "",
        config: body.config || ""
      };
      state.benchmarks.runs.unshift(run);
      appendJsonl(BENCHMARKS_FILE, run);

      const suiteObj = state.benchmarks.suites[run.suite];
      if (suiteObj) {
        suiteObj.runs += 1;
        suiteObj.status = "measured";
        if (run.meanMs != null && (suiteObj.bestMeanMs == null || run.meanMs < suiteObj.bestMeanMs)) {
          suiteObj.bestMeanMs = run.meanMs;
        }
        if (run.cpm != null && (suiteObj.bestCpm == null || run.cpm > suiteObj.bestCpm)) {
          suiteObj.bestCpm = run.cpm;
        }
        if (run.accuracyPct != null && (suiteObj.accuracyPct == null || run.accuracyPct > suiteObj.accuracyPct)) {
          suiteObj.accuracyPct = run.accuracyPct;
        }
      }

      pushEvent({
        agent: run.agent,
        kind: "benchmark",
        title: `Benchmark ${run.suite}: ${run.name} [${run.tag}]`,
        message: [
          run.meanMs != null ? `Mean ${run.meanMs} ms` : null,
          run.medianMs != null ? `P50 ${run.medianMs} ms` : null,
          run.p95Ms != null ? `P95 ${run.p95Ms} ms` : null,
          run.cpm != null ? `${run.cpm} clicks/min` : null,
          run.accuracyPct != null ? `${run.accuracyPct}% acc` : null
        ]
          .filter(Boolean)
          .join(" · ")
      });

      saveState(state);
      broadcast("state", state);
      return sendJson(res, 200, { ok: true, run });
    }

    // Update pipeline stage measurement
    if (req.method === "POST" && p.startsWith("/api/pipeline/")) {
      const id = decodeURIComponent(p.slice("/api/pipeline/".length));
      const body = await readBody(req);
      const stage = state.pipeline.find((s) => s.id === id);
      if (!stage) return sendJson(res, 404, { ok: false, error: `Unknown pipeline stage: ${id}` });
      if (body.measuredMs !== undefined) stage.measuredMs = Number(body.measuredMs);
      if (body.status) {
        stage.status = body.status;
      } else if (stage.measuredMs != null) {
        stage.status =
          stage.measuredMs <= stage.stretchMs
            ? "stretch"
            : stage.measuredMs <= stage.primaryMs
              ? "primary"
              : "over_budget";
      }
      if (body.note) stage.note = body.note;
      saveState(state);
      broadcast("state", state);
      return sendJson(res, 200, { ok: true, stage });
    }

    // Update OSWorld / local resolution metrics
    if (req.method === "POST" && p === "/api/osworld") {
      const body = await readBody(req);
      Object.assign(state.benchmarks.baselines.osworld, body);
      saveState(state);
      broadcast("state", state);
      return sendJson(res, 200, { ok: true, osworld: state.benchmarks.baselines.osworld });
    }

    // Update phase
    if (req.method === "POST" && p === "/api/phase") {
      const body = await readBody(req);
      if (body.current !== undefined) state.phase.current = Number(body.current);
      if (body.status) state.phase.status = body.status;
      if (body.note !== undefined) state.phase.note = body.note;
      if (body.phaseId !== undefined) {
        const ph = state.phase.phases.find((x) => x.id === Number(body.phaseId));
        if (ph) {
          if (body.phaseStatus) ph.status = body.phaseStatus;
          if (body.progress !== undefined) ph.progress = Number(body.progress);
        }
      }
      saveState(state);
      broadcast("state", state);
      return sendJson(res, 200, { ok: true, phase: state.phase });
    }

    // Add or update risk / finding
    if (req.method === "POST" && p === "/api/finding") {
      const body = await readBody(req);
      const item = {
        id: body.id || `f-${Date.now()}`,
        ts: new Date().toISOString(),
        agent: body.agent || "orchestrator",
        confidence: body.confidence || "verified", // confirmed | measured | strong | hypothesis | speculative
        category: body.category || "architecture",
        title: body.title || "Finding",
        detail: body.detail || "",
        source: body.source || ""
      };
      state.findings.unshift(item);
      if (state.findings.length > 100) state.findings.length = 100;
      pushEvent({
        agent: item.agent,
        kind: "finding",
        title: `[${item.confidence}] ${item.title}`,
        message: item.detail
      });
      saveState(state);
      broadcast("state", state);
      return sendJson(res, 200, { ok: true, finding: item });
    }

    if (req.method === "POST" && p === "/api/risk") {
      const body = await readBody(req);
      const item = {
        id: body.id || `r-${Date.now()}`,
        ts: new Date().toISOString(),
        agent: body.agent || "system",
        severity: body.severity || "high", // critical | high | medium | low
        title: body.title || "Risk",
        detail: body.detail || "",
        mitigation: body.mitigation || "",
        status: body.status || "open"
      };
      state.risks.unshift(item);
      pushEvent({
        agent: item.agent,
        kind: "risk",
        title: `[${item.severity.toUpperCase()} RISK] ${item.title}`,
        message: item.detail
      });
      saveState(state);
      broadcast("state", state);
      return sendJson(res, 200, { ok: true, risk: item });
    }

    // Reset state
    if (req.method === "POST" && p === "/api/reset") {
      state = createInitialState();
      saveState(state);
      broadcast("state", state);
      return sendJson(res, 200, { ok: true });
    }
  } catch (err) {
    return sendJson(res, 400, { ok: false, error: err.message });
  }

  // Static files
  if (req.method === "GET") {
    let rel = p === "/" ? "index.html" : p.replace(/^\/+/, "");
    rel = path.normalize(rel).replace(/^(\.\.[/\\])+/, "");
    const filePath = path.join(PUBLIC_DIR, rel);
    if (filePath.startsWith(PUBLIC_DIR) && fs.existsSync(filePath) && fs.statSync(filePath).isFile()) {
      const ext = path.extname(filePath);
      res.writeHead(200, {
        "Content-Type": MIME[ext] || "application/octet-stream",
        "Cache-Control": "no-store"
      });
      return fs.createReadStream(filePath).pipe(res);
    }
  }

  res.writeHead(404, { "Content-Type": "text/plain" });
  res.end("Not found");
});

server.listen(PORT, HOST, () => {
  console.log(`Mission Control Dashboard listening at http://${HOST}:${PORT}`);
});
