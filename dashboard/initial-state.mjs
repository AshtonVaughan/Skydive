export function createInitialState() {
  const now = new Date().toISOString();
  return {
    meta: {
      project: "Slipstream — Native Apple Silicon CUA",
      subtitle: "M6 Mac mini · 24 GB Unified Memory · macOS 27.2.1 · Target: Beat OpenAI Skydive",
      hardware: {
        chip: "Apple M6",
        memoryGB: 24,
        cpuCores: 12,
        gpuCores: 12,
        bandwidthGBs: 170,
        os: "macOS 27.2.1 (26B131)"
      },
      startedAt: now,
      updatedAt: now
    },
    phase: {
      current: 0,
      status: "ready",
      note: "Dashboard online. Apple M6 native perception, Holo-3.1-0.8B local grounding, and DeepSeek V4.1 cloud reasoning ready.",
      phases: [
        { id: 0, name: "Phase 0", title: "Comprehensive Research", status: "in_progress", progress: 0 },
        { id: 1, name: "Phase 1", title: "M6 Hardware Baselines", status: "pending", progress: 0 },
        { id: 2, name: "Phase 2", title: "Ultra-Low-Latency Perception", status: "pending", progress: 0 },
        { id: 3, name: "Phase 3", title: "Local Visual Intelligence", status: "pending", progress: 0 },
        { id: 4, name: "Phase 4", title: "DeepSeek 1214 Integration", status: "pending", progress: 0 },
        { id: 5, name: "Phase 5", title: "Voice & Live Collaboration", status: "pending", progress: 0 },
        { id: 6, name: "Phase 6", title: "Advanced Optimisation", status: "pending", progress: 0 },
        { id: 7, name: "Phase 7", title: "Competitive Evaluation", status: "pending", progress: 0 },
        { id: 8, name: "Phase 8", title: "Production Native App", status: "pending", progress: 0 }
      ]
    },
    agents: {
      perception: {
        id: "perception",
        name: "Metal 4 Perception",
        model: "ScreenCaptureKit + Metal 4",
        config: "60–120 Hz · Zero-Copy IOSurface",
        role: "Continuous GPU change detection, template tracking & sub-ms input",
        color: "#60a5fa",
        status: "online",
        currentTask: "Ready for 60–120 Hz local visual capture & tracking",
        sessionId: null,
        turns: 0,
        tokensUsed: 0,
        estimatedCostUsd: 0,
        lastActive: now,
        metrics: { completedTasks: 0, findingsLogged: 0 }
      },
      local_vlm: {
        id: "local_vlm",
        name: "Holo-3.1-0.8B Local",
        model: "mlx-community/Holo-3.1-0.8B-8bit",
        config: "MLX 8-bit · 1280×720 · 0.93 GB GPU",
        role: "On-device semantic GUI grounding & coordinate localization",
        color: "#10b981",
        status: "standby",
        currentTask: "Warm local grounding server at 127.0.0.1:4790",
        sessionId: null,
        turns: 0,
        tokensUsed: 0,
        estimatedCostUsd: 0,
        lastActive: now,
        metrics: { completedTasks: 0, findingsLogged: 0 }
      },
      cloud_brain: {
        id: "cloud_brain",
        name: "DeepSeek V4.1 Flash",
        model: "deepseek-flash (V4.1-Flash-1214)",
        config: "Fast non-thinking + Thinking escalation",
        role: "Multimodal visual reasoning, cross-app working memory & recovery",
        color: "#f59e0b",
        status: "standby",
        currentTask: "Tiered streaming planner & error recovery ready",
        sessionId: null,
        turns: 0,
        tokensUsed: 0,
        estimatedCostUsd: 0,
        lastActive: now,
        metrics: { completedTasks: 0, findingsLogged: 0 }
      }
    },
    benchmarks: {
      baselines: {
        reactionGrid: [
          {
            id: "prev-chatgpt",
            name: "Previous ChatGPT CUA",
            source: "Official / Observed",
            tag: "published",
            meanMs: 4656,
            observedMeanMs: 4660,
            medianMs: 4492,
            p95Ms: 5715,
            p99Ms: null,
            cpm: 12,
            aps: 0.2,
            accuracyPct: null,
            wrongClicksPerMin: null,
            color: "#64748b"
          },
          {
            id: "skydive-default",
            name: "OpenAI Skydive Default",
            source: "Official / Observed",
            tag: "published",
            meanMs: 276,
            observedMeanMs: 285,
            medianMs: 267,
            p95Ms: 376,
            p99Ms: null,
            cpm: 210,
            aps: 3.5,
            accuracyPct: null,
            wrongClicksPerMin: null,
            color: "#38bdf8"
          },
          {
            id: "skydive-fastest",
            name: "OpenAI Skydive Fastest",
            source: "Official / Observed",
            tag: "published",
            meanMs: 178,
            observedMeanMs: 186,
            medianMs: 183,
            p95Ms: 217,
            p99Ms: null,
            cpm: 322,
            aps: 5.37,
            accuracyPct: null,
            wrongClicksPerMin: null,
            color: "#a855f7"
          }
        ],
        targets: [
          {
            id: "target-min",
            name: "Min Competitive",
            tag: "target",
            meanMs: 100,
            medianMs: 90,
            p95Ms: 150,
            p99Ms: 200,
            cpm: 550,
            aps: 9.2,
            accuracyPct: 99.5,
            wrongClicksPerMin: 3,
            color: "#f59e0b"
          },
          {
            id: "target-primary",
            name: "Primary Goal (3.56x)",
            tag: "target",
            meanMs: 50,
            medianMs: 45,
            p95Ms: 80,
            p99Ms: 120,
            cpm: 1000,
            aps: 16.7,
            accuracyPct: 99.9,
            wrongClicksPerMin: 1,
            color: "#10b981"
          },
          {
            id: "target-stretch",
            name: "Extreme Stretch (7.12x)",
            tag: "target",
            meanMs: 25,
            medianMs: 20,
            p95Ms: 45,
            p99Ms: 70,
            cpm: 1800,
            aps: 30.0,
            accuracyPct: 99.99,
            wrongClicksPerMin: 0,
            color: "#22d3ee"
          }
        ],
        competitors: [
          { name: "Freefall", captureFps: 4, backendFps: 1, note: "4 FPS native capture, ~1 FPS Gemini Live backend" },
          { name: "Opensky (Gemini Live)", latencyMs: 1235, range: "1,160–1,310 ms", note: "End-of-speech to proposed action (colour tests)" },
          { name: "Opensky (Qwen3-VL 2B)", latencyMs: 1142, range: "median on M3 Max", note: "Local pointing across 7 screenshots" },
          { name: "Dexter-1 0.8B (MLX)", latencyMs: 700, range: "700 ms+", note: "Current Apple silicon round-trip latency" }
        ],
        osworld: {
          prevChatgptSec: 660,
          skydiveSec: 120,
          deepseek1214Score: 83.3,
          targetMinScore: 75,
          targetPrimaryScore: 85,
          targetStretchScore: 90,
          targetPrimarySec: 90,
          targetStretchSec: 60,
          currentScore: null,
          currentAvgSec: null,
          localResolutionPct: null,
          targetLocalPrimaryPct: 80,
          targetLocalStretchPct: 95
        }
      },
      runs: [],
      suites: {
        A: { name: "Benchmark A — OpenAI Skydive 16×16 Grid", status: "not_run", runs: 0, bestMeanMs: null, bestCpm: null },
        B: { name: "Benchmark B — Generalised Visual Reaction", status: "not_run", runs: 0, bestMeanMs: null, bestCpm: null },
        C: { name: "Benchmark C — Semantic Grounding", status: "not_run", runs: 0, bestMeanMs: null, accuracyPct: null },
        D: { name: "Benchmark D — Real macOS Workflows", status: "not_run", runs: 0, avgSec: null, successPct: null },
        E: { name: "Benchmark E — Speech & Interruption", status: "not_run", runs: 0, bestMeanMs: null, interruptMs: null },
        F: { name: "Benchmark F — Long-Running Stability", status: "not_run", runs: 0, maxDurationMin: null, memoryDriftMb: null }
      }
    },
    pipeline: [
      { id: "frame-acq", group: "Perception", name: "Frame acquisition", primaryMs: 3, stretchMs: 1, measuredMs: null, status: "unmeasured" },
      { id: "gpu-diff", group: "Perception", name: "GPU visual change detect", primaryMs: 2, stretchMs: 0.5, measuredMs: null, status: "unmeasured" },
      { id: "dirty-roi", group: "Perception", name: "Changed-region ID", primaryMs: 3, stretchMs: 1, measuredMs: null, status: "unmeasured" },
      { id: "obj-track", group: "Perception", name: "Basic object tracking", primaryMs: 5, stretchMs: 2, measuredMs: null, status: "unmeasured" },
      { id: "known-pos", group: "Perception", name: "Known-object update", primaryMs: 8, stretchMs: 3, measuredMs: null, status: "unmeasured" },
      { id: "ctrl-loop", group: "Perception", name: "Local control-loop", primaryMs: 5, stretchMs: 2, measuredMs: null, status: "unmeasured" },
      { id: "input-disp", group: "Perception", name: "Native input dispatch", primaryMs: 2, stretchMs: 1, measuredMs: null, status: "unmeasured" },
      { id: "state-age", group: "Perception", name: "Visual state age", primaryMs: 25, stretchMs: 12, measuredMs: null, status: "unmeasured" },
      { id: "shortcut", group: "Desktop", name: "Keyboard shortcut", primaryMs: 20, stretchMs: 10, measuredMs: null, status: "unmeasured" },
      { id: "known-ui", group: "Desktop", name: "Known UI / tracked object", primaryMs: 50, stretchMs: 25, measuredMs: null, status: "unmeasured" },
      { id: "ax-resolve", group: "Desktop", name: "Native Accessibility target", primaryMs: 75, stretchMs: 30, measuredMs: null, status: "unmeasured" },
      { id: "ocr-assist", group: "Desktop", name: "OCR-assisted interaction", primaryMs: 150, stretchMs: 75, measuredMs: null, status: "unmeasured" },
      { id: "local-ai", group: "Desktop", name: "Local AI visual grounding", primaryMs: 300, stretchMs: 150, measuredMs: null, status: "unmeasured" },
      { id: "complex-local", group: "Desktop", name: "Complex local grounding", primaryMs: 600, stretchMs: 300, measuredMs: null, status: "unmeasured" },
      { id: "cloud-simple", group: "Desktop", name: "Simple cloud → 1st action", primaryMs: 750, stretchMs: 350, measuredMs: null, status: "unmeasured" },
      { id: "cloud-complex", group: "Desktop", name: "Complex cloud → 1st action", primaryMs: 1500, stretchMs: 750, measuredMs: null, status: "unmeasured" },
      { id: "takeover", group: "Safety", name: "User input takeover", primaryMs: 25, stretchMs: 10, measuredMs: null, status: "unmeasured" },
      { id: "cancel-pending", group: "Safety", name: "Cancel pending actions", primaryMs: 20, stretchMs: 5, measuredMs: null, status: "unmeasured" },
      { id: "speech-partial", group: "Speech", name: "Partial transcript delay", primaryMs: 100, stretchMs: 50, measuredMs: null, status: "unmeasured" },
      { id: "speech-interrupt", group: "Speech", name: "Voice interruption detect", primaryMs: 100, stretchMs: 50, measuredMs: null, status: "unmeasured" },
      { id: "speech-simple", group: "Speech", name: "Simple spoken command", primaryMs: 200, stretchMs: 100, measuredMs: null, status: "unmeasured" },
      { id: "speech-familiar", group: "Speech", name: "Familiar voice → 1st action", primaryMs: 350, stretchMs: 175, measuredMs: null, status: "unmeasured" },
      { id: "speech-complex", group: "Speech", name: "Complex voice → 1st action", primaryMs: 1000, stretchMs: 500, measuredMs: null, status: "unmeasured" }
    ],
    deliverables: [
      { id: "P0-01", track: "Core Spec", title: "Source-level Freefall vs. Opensky comparison", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "P0-02", track: "Core Spec", title: "OpenAI Skydive documented architecture technical analysis", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "P0-03", track: "Core Spec", title: "Verified comparison of latest available models", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "P0-04", track: "Core Spec", title: "DeepSeek 1214 interactive computer-use speed analysis", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "P0-05", track: "Core Spec", title: "Alternative inference providers & Thailand/AU network physics", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "P0-06", track: "Core Spec", title: "Local Apple silicon vision models comparison", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "P0-07", track: "Core Spec", title: "MLX, Core ML, Metal & Neural Engine execution assessment", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "P0-08", track: "Core Spec", title: "M6 Mac mini optimised architecture proposal", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "P0-09", track: "Core Spec", title: "Visual streaming & temporal memory design", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "P0-10", track: "Core Spec", title: "Stage-by-stage latency budget", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "P0-11", track: "Core Spec", title: "Realistic 24 GB unified memory budget", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "P0-12", track: "Core Spec", title: "Comparison of ≥6–10 architectural approaches (A–J)", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "P0-13", track: "Core Spec", title: "Feasibility of 25 / 50 / 100 / 150 ms visual reaction targets", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "P0-14", track: "Core Spec", title: "Techniques that could outperform the prompt's architecture", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "P0-15", track: "Core Spec", title: "Complete reproducible benchmarking strategy (A–F)", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "P0-16", track: "Core Spec", title: "Prioritised implementation roadmap", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "P0-17", track: "Core Spec", title: "Estimated operating costs across usage levels", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "P0-18", track: "Core Spec", title: "Top technical risks & unresolved research questions", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "P0-19", track: "Core Spec", title: "Specific reusable open-source components", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "P0-20", track: "Core Spec", title: "Final recommendation to beat OpenAI Skydive, Freefall & Opensky", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "RE-01", track: "Reverse-Eng", title: "D1: OpenAI Skydive technical reconstruction (≥3 hypotheses)", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "RE-02", track: "Reverse-Eng", title: "D2: Video forensic analysis (benchmark, product, Photoshop)", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "RE-03", track: "Reverse-Eng", title: "D3: Latency feasibility model (276/178/100/50/25 ms)", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "RE-04", track: "Reverse-Eng", title: "D4: Continuous vision & visual feature caching report", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "RE-05", track: "Reverse-Eng", title: "D5: Full-duplex & streaming inference architecture report", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "RE-06", track: "Reverse-Eng", title: "D6: DeepSeek 1214 vs. OpenAI Skydive capability gap analysis", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "RE-07", track: "Reverse-Eng", title: "D7: Recommended M6 multi-frequency architecture", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "RE-08", track: "Reverse-Eng", title: "D8: Minimum high-leverage experimental roadmap", owner: "unassigned", status: "pending", confidence: null, summary: "" },
      { id: "RE-09", track: "Reverse-Eng", title: "D9: Independent critical review & assumption stress-test", owner: "unassigned", status: "pending", confidence: null, summary: "" }
    ],
    risks: [],
    findings: [],
    system: {
      memoryTotalGB: 24,
      memoryUsedGB: 0,
      memoryFreeGB: 24,
      memoryPressure: "normal",
      cpuLoad1m: 0,
      cpuUsagePct: 0,
      agentMemoryGB: 0,
      sampledAt: now
    },
    events: [
      {
        id: "evt-init",
        ts: now,
        agent: "orchestrator",
        kind: "system",
        title: "Slipstream Mission Control Dashboard Initialised",
        message: "Live SSE stream active. Hardware verified: Apple M6, 24 GB unified memory, 12 cores, macOS 27.2.1."
      }
    ]
  };
}
