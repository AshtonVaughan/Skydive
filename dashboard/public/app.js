const stateRef = { data: null, feedFilter: "all", delivFilter: "all" };

// Published OpenAI Skydive Fastest interval distribution (external baseline)
const SKYDIVE_HIST = [
  { frames: "8f", ms: "133ms", count: 6 },
  { frames: "9f", ms: "150ms", count: 38 },
  { frames: "10f", ms: "167ms", count: 66 },
  { frames: "11f", ms: "183ms", count: 84 },
  { frames: "12f", ms: "200ms", count: 80 },
  { frames: "13f", ms: "217ms", count: 32 },
  { frames: "14f", ms: "233ms", count: 12 },
  { frames: "17-22f", ms: "283-367", count: 4 }
];

const AGENT_COLORS = {
  perception: "#60a5fa",
  local_vlm: "#10b981",
  cloud_brain: "#f59e0b",
  system: "#94a3b8"
};

function esc(str) {
  return String(str ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;");
}

function fmtClock(iso) {
  if (!iso) return "--:--:--";
  const d = new Date(iso);
  return d.toLocaleTimeString([], { hour12: false, hour: "2-digit", minute: "2-digit", second: "2-digit" });
}

function relTime(iso) {
  if (!iso) return "—";
  const sec = Math.max(0, Math.floor((Date.now() - new Date(iso).getTime()) / 1000));
  if (sec < 5) return "just now";
  if (sec < 60) return `${sec}s ago`;
  const min = Math.floor(sec / 60);
  if (min < 60) return `${min}m ago`;
  return `${Math.floor(min / 60)}h ${min % 60}m ago`;
}

function fmtNum(v, suffix = "") {
  if (v === null || v === undefined || Number.isNaN(v)) return "—";
  return `${Number(v).toLocaleString()}${suffix}`;
}

// Tabs
document.querySelectorAll(".nav-tab").forEach((btn) => {
  btn.addEventListener("click", () => switchTab(btn.dataset.tab));
});

document.querySelectorAll("[data-jump]").forEach((btn) => {
  btn.addEventListener("click", () => switchTab(btn.dataset.jump));
});

function switchTab(tabId) {
  document.querySelectorAll(".nav-tab").forEach((b) => b.classList.toggle("active", b.dataset.tab === tabId));
  document.querySelectorAll(".tab-panel").forEach((p) => p.classList.toggle("active", p.id === `tab-${tabId}`));
}

// Feed & deliverable filters
document.getElementById("feed-filters").addEventListener("click", (e) => {
  const pill = e.target.closest(".pill");
  if (!pill) return;
  stateRef.feedFilter = pill.dataset.filter;
  document.querySelectorAll("#feed-filters .pill").forEach((p) => p.classList.toggle("active", p === pill));
  if (stateRef.data) renderFeed(stateRef.data);
});

document.getElementById("deliv-filters").addEventListener("click", (e) => {
  const pill = e.target.closest(".pill");
  if (!pill) return;
  stateRef.delivFilter = pill.dataset.dfilter;
  document.querySelectorAll("#deliv-filters .pill").forEach((p) => p.classList.toggle("active", p === pill));
  if (stateRef.data) renderDeliverables(stateRef.data);
});

// Rendering
function renderAll(s) {
  stateRef.data = s;
  document.getElementById("project-title").textContent = s.meta.project.split("—")[0].trim();
  document.getElementById("phase-banner-note").textContent = s.phase.note || s.meta.subtitle;

  renderPhases(s);
  renderAgents(s);
  renderArena(s);
  renderOSWorld(s);
  renderTelemetry(s.system);
  renderFeed(s);
  renderDelivSummaryAndCompetitors(s);
  renderBenchmarksTab(s);
  renderDeliverables(s);
  renderPipeline(s);
  renderFindingsAndRisks(s);
}

function renderPhases(s) {
  const el = document.getElementById("phase-rail");
  el.innerHTML = s.phase.phases
    .map((p) => {
      const cls = p.id === s.phase.current ? "current" : p.status === "done" ? "done" : "";
      return `
        <div class="phase-step ${cls}">
          <div class="phase-step-top">
            <span>${esc(p.name)}</span>
            <span>${p.progress}%</span>
          </div>
          <div class="phase-step-title" title="${esc(p.title)}">${esc(p.title)}</div>
          <div class="phase-bar"><div class="phase-bar-fill" style="width:${p.progress}%"></div></div>
        </div>
      `;
    })
    .join("");
}

function renderAgents(s) {
  const agents = Object.values(s.agents);
  const activeCount = agents.filter((a) => a.status === "working" || a.status === "thinking").length;
  document.getElementById("fleet-meta").textContent =
    activeCount > 0 ? `${activeCount} active · ${agents.length} orchestrated` : `${agents.length} agents verified & ready`;

  document.getElementById("agent-grid").innerHTML = agents
    .map((a) => {
      const st = (a.status || "standby").toLowerCase();
      return `
        <article class="agent-card ${st}" style="--agent-color:${esc(a.color || "#38bdf8")}">
          <div class="agent-top">
            <div>
              <div class="agent-name">
                <span>${esc(a.name)}</span>
              </div>
              <div class="agent-model">${esc(a.model)} · ${esc(a.config)}</div>
            </div>
            <span class="status-badge ${st}">
              <span class="status-dot"></span>${esc(st)}
            </span>
          </div>
          <div class="agent-task">${esc(a.currentTask || a.role)}</div>
          <div class="agent-foot">
            <span>Turns: <strong>${a.turns || 0}</strong> · Findings: <strong>${a.metrics?.findingsLogged || 0}</strong></span>
            <span data-rel="${esc(a.lastActive)}">${relTime(a.lastActive)}</span>
          </div>
        </article>
      `;
    })
    .join("");
}

function renderArena(s) {
  const skydiveFastest = 178; // OpenAI Skydive Fastest published baseline (ms)
  const maxBarMs = 300; // Clean visual scale for 0..300 ms (276 ms OpenAI Skydive Default sits near full width)

  const measuredA = s.benchmarks.runs.filter((r) => r.suite === "A" && r.meanMs != null).slice(0, 3);
  const rows = [
    ...s.benchmarks.baselines.reactionGrid.filter((r) => r.id !== "prev-chatgpt"),
    ...s.benchmarks.baselines.targets,
    ...measuredA.map((r) => ({
      id: r.id,
      name: r.name,
      tag: r.tag,
      meanMs: r.meanMs,
      medianMs: r.medianMs,
      p95Ms: r.p95Ms,
      cpm: r.cpm,
      accuracyPct: r.accuracyPct,
      color: "#22d3ee"
    }))
  ];

  const refPct = Math.min(100, (skydiveFastest / maxBarMs) * 100);

  document.getElementById("arena-bars").innerHTML = rows
    .map((row) => {
      const pct = Math.max(3.5, Math.min(100, (row.meanMs / maxBarMs) * 100));
      const mult = row.meanMs > 0 ? (skydiveFastest / row.meanMs).toFixed(2) : null;
      const multStr =
        row.id === "skydive-fastest"
          ? "MARK TO BEAT"
          : row.meanMs < skydiveFastest
            ? `${mult}× faster`
            : `${(row.meanMs / skydiveFastest).toFixed(2)}× slower`;

      return `
        <div class="arena-row">
          <div class="arena-label" title="${esc(row.name)}">
            <span>${esc(row.name)}</span>
            <span class="arena-tag ${esc(row.tag)}">${esc(row.tag)}</span>
          </div>
          <div class="arena-track">
            <div class="arena-ref-line" style="left:${refPct}%" title="OpenAI Skydive Fastest: 178 ms"></div>
            <div class="arena-fill" style="width:${pct}%;background:${esc(row.color)}">
              ${pct > 18 ? `${row.meanMs} ms` : ""}
            </div>
          </div>
          <div class="arena-stats">
            <strong>${row.meanMs} ms</strong> · ${fmtNum(row.cpm)} cpm
            <span>${multStr}</span>
          </div>
        </div>
      `;
    })
    .join("");

  const bestMeasured = measuredA.length
    ? measuredA.reduce((best, cur) => (cur.meanMs < best.meanMs ? cur : best), measuredA[0])
    : null;

  document.getElementById("arena-footer").innerHTML = bestMeasured
    ? `<span>Best Measured Run: <strong class="accent-cyan">${esc(bestMeasured.name)} — ${bestMeasured.meanMs} ms (${fmtNum(bestMeasured.cpm)} cpm)</strong></span>
       <span>vs. OpenAI Skydive Fastest (178 ms): <strong class="accent-emerald">${(skydiveFastest / bestMeasured.meanMs).toFixed(2)}× faster</strong></span>`
    : `<span>Legacy ChatGPT CUA baseline: <strong>4,656 ms</strong> (12 cpm) — off-scale</span>
       <span>Status: <strong>Phase 0 Research</strong> · No measured runs recorded yet</span>`;
}

function renderOSWorld(s) {
  const o = s.benchmarks.baselines.osworld;
  document.getElementById("osworld-metrics").innerHTML = `
    <div class="kpi-box">
      <div class="kpi-label">OSWorld 2.1 Score</div>
      <div class="kpi-val ${o.currentScore != null ? "accent-emerald" : ""}">${o.currentScore != null ? o.currentScore + "%" : "—"}</div>
      <div class="kpi-sub">Goal: ${o.targetPrimaryScore}% (stretch ${o.targetStretchScore}%)</div>
    </div>
    <div class="kpi-box">
      <div class="kpi-label">Avg Task Time</div>
      <div class="kpi-val">${o.currentAvgSec != null ? o.currentAvgSec + "s" : "—"}</div>
      <div class="kpi-sub">OpenAI Skydive ~${o.skydiveSec}s · Goal &lt;${o.targetPrimarySec}s</div>
    </div>
    <div class="kpi-box">
      <div class="kpi-label">Local Action Ratio</div>
      <div class="kpi-val">${o.localResolutionPct != null ? o.localResolutionPct + "%" : "—"}</div>
      <div class="kpi-sub">Goal ≥${o.targetLocalPrimaryPct}% (stretch ${o.targetLocalStretchPct}%)</div>
    </div>
  `;
}

function renderTelemetry(sys) {
  if (!sys) return;
  const total = sys.memoryTotalGB || 24;
  const activePct = Math.min(100, ((sys.activeGB || 0) / total) * 100);
  const wiredPct = Math.min(100, ((sys.wiredGB || 0) / total) * 100);
  const compPct = Math.min(100, ((sys.compressedGB || 0) / total) * 100);

  const badge = document.getElementById("mem-pressure");
  badge.textContent = (sys.memoryPressure || "normal").toUpperCase();
  badge.className = `pressure-badge ${sys.memoryPressure || "normal"}`;

  document.getElementById("m6-telemetry").innerHTML = `
    <div class="mem-bar" title="Active + Wired + Compressed out of ${total} GB">
      <div class="mem-seg" style="width:${activePct}%;background:#38bdf8" title="Active ${sys.activeGB || 0} GB"></div>
      <div class="mem-seg" style="width:${wiredPct}%;background:#a855f7" title="Wired ${sys.wiredGB || 0} GB"></div>
      <div class="mem-seg" style="width:${compPct}%;background:#f59e0b" title="Compressed ${sys.compressedGB || 0} GB"></div>
    </div>
    <div class="mem-grid">
      <div class="mem-cell"><span>System Used</span><strong>${sys.memoryUsedGB ?? "—"} / ${total} GB</strong></div>
      <div class="mem-cell"><span>Available</span><strong>${sys.memoryFreeGB ?? "—"} GB</strong></div>
      <div class="mem-cell"><span>Agent RSS</span><strong>${sys.agentMemoryGB ?? 0} GB</strong></div>
      <div class="mem-cell"><span>CPU Load (1m)</span><strong>${sys.cpuLoad1m ?? 0} (${sys.cpuUsagePct ?? 0}%)</strong></div>
    </div>
  `;
}

function renderFeed(s) {
  const f = stateRef.feedFilter;
  const list = s.events.filter((e) => {
    if (f === "all") return true;
    if (f === "benchmark" || f === "finding") return e.kind === f;
    return e.agent === f;
  });

  const el = document.getElementById("event-feed");
  if (!list.length) {
    el.innerHTML = `<div class="empty-state">No events matching filter "${esc(f)}" yet.</div>`;
    return;
  }

  el.innerHTML = list
    .slice(0, 60)
    .map((e) => {
      const color = AGENT_COLORS[e.agent] || "#94a3b8";
      return `
        <div class="event-item">
          <div class="event-time">${fmtClock(e.ts)}</div>
          <div>
            <div class="event-head">
              <span class="agent-chip" style="background:${color}22;color:${color};border:1px solid ${color}44">${esc(e.agent)}</span>
              <span class="event-title">${esc(e.title || e.kind)}</span>
            </div>
            ${e.message ? `<div class="event-msg">${esc(e.message)}</div>` : ""}
          </div>
        </div>
      `;
    })
    .join("");
}

function renderDelivSummaryAndCompetitors(s) {
  const total = s.deliverables.length;
  const done = s.deliverables.filter((d) => d.status === "done" || d.status === "verified").length;
  const inProg = s.deliverables.filter((d) => d.status === "in_progress").length;
  const pending = total - done - inProg;

  document.getElementById("deliv-pill").textContent = `${done}/${total}`;
  document.getElementById("deliv-summary").innerHTML = `
    <div class="kpi-box"><div class="kpi-label">Verified / Done</div><div class="kpi-val accent-emerald">${done}</div><div class="kpi-sub">of ${total} deliverables</div></div>
    <div class="kpi-box"><div class="kpi-label">In Progress</div><div class="kpi-val" style="color:var(--blue)">${inProg}</div><div class="kpi-sub">active research</div></div>
    <div class="kpi-box"><div class="kpi-label">Pending</div><div class="kpi-val" style="color:var(--text-muted)">${pending}</div><div class="kpi-sub">queued in Phase 0</div></div>
  `;

  document.getElementById("comp-list").innerHTML = s.benchmarks.baselines.competitors
    .map((c) => {
      const val = c.latencyMs ? `${c.latencyMs.toLocaleString()} ms` : `${c.captureFps} FPS / ${c.backendFps} FPS`;
      return `
        <div class="comp-row">
          <div>
            <div class="comp-name">${esc(c.name)}</div>
            <div class="comp-note">${esc(c.note)}</div>
          </div>
          <div class="comp-val">${esc(val)}</div>
        </div>
      `;
    })
    .join("");
}

function renderBenchmarksTab(s) {
  const suites = Object.entries(s.benchmarks.suites);
  document.getElementById("suite-grid").innerHTML = suites
    .map(([code, st]) => {
      return `
        <div class="suite-card">
          <div class="suite-top">
            <span class="suite-title">${esc(st.name)}</span>
            <span class="status-badge ${st.status === "measured" ? "working" : ""}">${esc(st.status.replace("_", " "))}</span>
          </div>
          <div class="suite-stats">
            Runs: <strong>${st.runs}</strong>
            ${st.bestMeanMs != null ? ` · Best Mean: <strong class="accent-cyan">${st.bestMeanMs} ms</strong>` : ""}
            ${st.bestCpm != null ? ` · Best: <strong class="accent-emerald">${fmtNum(st.bestCpm)} cpm</strong>` : ""}
          </div>
        </div>
      `;
    })
    .join("");

  // Reaction table
  const allRows = [
    ...s.benchmarks.baselines.reactionGrid,
    ...s.benchmarks.baselines.targets,
    ...s.benchmarks.runs.filter((r) => r.suite === "A")
  ];
  document.getElementById("reaction-table").innerHTML = `
    <thead>
      <tr>
        <th>System / Run</th>
        <th>Tag</th>
        <th class="num">Mean</th>
        <th class="num">Median</th>
        <th class="num">P95</th>
        <th class="num">P99</th>
        <th class="num">Clicks/m</th>
        <th class="num">Acc</th>
      </tr>
    </thead>
    <tbody>
      ${allRows
        .map(
          (r) => `
        <tr>
          <td><strong>${esc(r.name)}</strong></td>
          <td><span class="arena-tag ${esc(r.tag)}">${esc(r.tag)}</span></td>
          <td class="num">${fmtNum(r.meanMs, " ms")}</td>
          <td class="num">${fmtNum(r.medianMs, " ms")}</td>
          <td class="num">${fmtNum(r.p95Ms, " ms")}</td>
          <td class="num">${fmtNum(r.p99Ms, " ms")}</td>
          <td class="num">${fmtNum(r.cpm)}</td>
          <td class="num">${r.accuracyPct != null ? r.accuracyPct + "%" : "—"}</td>
        </tr>
      `
        )
        .join("")}
    </tbody>
  `;

  // OpenAI Skydive Fastest histogram (external baseline)
  const maxC = Math.max(...SKYDIVE_HIST.map((x) => x.count));
  document.getElementById("skydive-hist").innerHTML = SKYDIVE_HIST.map((b) => {
    const h = Math.max(8, Math.round((b.count / maxC) * 115));
    return `
      <div class="hist-col" title="${b.frames} (${b.ms}): ${b.count} transitions">
        <span class="hist-count">${b.count}</span>
        <div class="hist-bar" style="height:${h}px"></div>
        <span class="hist-lbl">${b.ms}</span>
      </div>
    `;
  }).join("");

  // Recorded runs table
  document.getElementById("runs-count").textContent = `${s.benchmarks.runs.length} runs recorded`;
  const runsEl = document.getElementById("runs-table");
  if (!s.benchmarks.runs.length) {
    runsEl.innerHTML = `<tbody><tr><td colspan="9" style="text-align:center;color:var(--text-dim);padding:24px">No local benchmark runs recorded yet. Agents push live runs via <code>dashctl benchmark</code> or <code>POST /api/benchmark</code>.</td></tr></tbody>`;
  } else {
    runsEl.innerHTML = `
      <thead>
        <tr>
          <th>Time</th><th>Suite</th><th>Name</th><th>Tag</th><th>Agent</th>
          <th class="num">Mean</th><th class="num">P50</th><th class="num">P95</th><th class="num">Clicks/m</th>
        </tr>
      </thead>
      <tbody>
        ${s.benchmarks.runs
          .map(
            (r) => `
          <tr>
            <td>${fmtClock(r.ts)}</td>
            <td><strong>${esc(r.suite)}</strong></td>
            <td>${esc(r.name)}</td>
            <td><span class="arena-tag ${esc(r.tag)}">${esc(r.tag)}</span></td>
            <td>${esc(r.agent)}</td>
            <td class="num">${fmtNum(r.meanMs, " ms")}</td>
            <td class="num">${fmtNum(r.medianMs, " ms")}</td>
            <td class="num">${fmtNum(r.p95Ms, " ms")}</td>
            <td class="num">${fmtNum(r.cpm)}</td>
          </tr>
        `
          )
          .join("")}
      </tbody>
    `;
  }
}

function renderDeliverables(s) {
  const f = stateRef.delivFilter;
  const list = s.deliverables.filter((d) => {
    if (f === "all") return true;
    if (f === "done") return d.status === "done" || d.status === "verified";
    if (f === "in_progress") return d.status === "in_progress";
    return d.track === f;
  });

  document.getElementById("deliv-grid").innerHTML = list
    .map((d) => {
      const ownerColor = AGENT_COLORS[d.owner] || "#64748b";
      return `
        <div class="deliv-item ${esc(d.status)}">
          <div class="deliv-top">
            <div>
              <span class="deliv-id">${esc(d.id)}</span>
              <span class="arena-tag" style="margin-left:6px">${esc(d.track)}</span>
            </div>
            <div style="display:flex;gap:6px;align-items:center">
              <span class="agent-chip" style="background:${ownerColor}22;color:${ownerColor};border:1px solid ${ownerColor}44">${esc(d.owner)}</span>
              <span class="status-badge ${d.status === "done" || d.status === "verified" ? "working" : d.status === "in_progress" ? "online" : ""}">${esc(d.status)}</span>
            </div>
          </div>
          <div class="deliv-title">${esc(d.title)}</div>
          ${d.summary ? `<div class="deliv-summary-txt">${esc(d.summary)}</div>` : ""}
        </div>
      `;
    })
    .join("");
}

function renderPipeline(s) {
  const groups = {};
  for (const st of s.pipeline) {
    (groups[st.group] ||= []).push(st);
  }
  document.getElementById("pipeline-groups").innerHTML = Object.entries(groups)
    .map(([gName, items]) => {
      const maxVal = Math.max(...items.map((x) => Math.max(x.primaryMs, x.measuredMs || 0)));
      return `
        <article class="card">
          <div class="card-head">
            <div>
              <div class="eyebrow">LATENCY BUDGET GROUP</div>
              <h3>${esc(gName)}</h3>
            </div>
            <span class="mini-tag">${items.length} stages</span>
          </div>
          ${items
            .map((it) => {
              const pct = it.measuredMs != null ? Math.min(100, (it.measuredMs / maxVal) * 100) : Math.min(100, (it.primaryMs / maxVal) * 100);
              const color =
                it.measuredMs == null
                  ? "rgba(148,163,184,0.35)"
                  : it.measuredMs <= it.stretchMs
                    ? "#22d3ee"
                    : it.measuredMs <= it.primaryMs
                      ? "#10b981"
                      : "#f43f5e";
              return `
                <div class="pipe-row">
                  <div class="pipe-name">${esc(it.name)}</div>
                  <div class="pipe-bar-wrap">
                    <div class="pipe-bar-fill" style="width:${pct}%;background:${color}"></div>
                  </div>
                  <div class="pipe-val">
                    ${it.measuredMs != null ? `<strong style="color:${color}">${it.measuredMs}ms</strong> / ` : ""}${it.primaryMs}ms <span style="opacity:.6">(${it.stretchMs})</span>
                  </div>
                </div>
              `;
            })
            .join("")}
        </article>
      `;
    })
    .join("");
}

function renderFindingsAndRisks(s) {
  document.getElementById("findings-count").textContent = `${s.findings.length} findings`;
  document.getElementById("risks-count").textContent = `${s.risks.length} risks`;

  const fEl = document.getElementById("findings-list");
  fEl.innerHTML = s.findings.length
    ? s.findings
        .map((f) => {
          const c = AGENT_COLORS[f.agent] || "#38bdf8";
          return `
            <div class="finding-card">
              <div class="event-head">
                <span class="agent-chip" style="background:${c}22;color:${c};border:1px solid ${c}44">${esc(f.agent)}</span>
                <span class="arena-tag measured">${esc(f.confidence)}</span>
                <span class="arena-tag">${esc(f.category)}</span>
              </div>
              <h4>${esc(f.title)}</h4>
              <p>${esc(f.detail)}</p>
            </div>
          `;
        })
        .join("")
    : `<div class="empty-state">Verified research and measurement findings will stream here live.</div>`;

  const rEl = document.getElementById("risks-list");
  rEl.innerHTML = s.risks.length
    ? s.risks
        .map(
          (r) => `
          <div class="finding-card">
            <div class="event-head">
              <span class="arena-tag" style="color:var(--rose);border-color:rgba(244,63,94,.4)">${esc(r.severity)}</span>
              <span class="arena-tag">${esc(r.agent)}</span>
              <span class="arena-tag">${esc(r.status)}</span>
            </div>
            <h4>${esc(r.title)}</h4>
            <p>${esc(r.detail)}</p>
            ${r.mitigation ? `<p style="margin-top:5px;color:#cbd5e1"><strong>Mitigation:</strong> ${esc(r.mitigation)}</p>` : ""}
          </div>
        `
        )
        .join("")
    : `<div class="empty-state">Engineering risks and failure-mode analyses will appear here.</div>`;
}

// Live clock + relative timestamps
setInterval(() => {
  document.getElementById("live-clock").textContent = new Date().toLocaleTimeString([], {
    hour12: false,
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit"
  });
  document.querySelectorAll("[data-rel]").forEach((el) => {
    el.textContent = relTime(el.dataset.rel);
  });
}, 1000);

// SSE connection with auto-reconnect
function connectSSE() {
  const chip = document.getElementById("sse-status");
  const label = document.getElementById("sse-label");
  const es = new EventSource("/api/stream");

  es.addEventListener("open", () => {
    chip.classList.remove("disconnected");
    label.textContent = "LIVE SSE";
  });

  es.addEventListener("state", (ev) => {
    try {
      renderAll(JSON.parse(ev.data));
    } catch (err) {
      console.error("Failed to parse state:", err);
    }
  });

  es.addEventListener("telemetry", (ev) => {
    try {
      const sys = JSON.parse(ev.data);
      if (stateRef.data) stateRef.data.system = sys;
      renderTelemetry(sys);
    } catch {}
  });

  es.addEventListener("error", () => {
    chip.classList.add("disconnected");
    label.textContent = "RECONNECTING";
    es.close();
    setTimeout(connectSSE, 2000);
  });
}

connectSSE();
