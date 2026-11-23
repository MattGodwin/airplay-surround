(() => {
  const CHANNELS = ["FL", "FR", "FC", "RL", "RR"];
  const CHANNEL_LABELS = {
    FL: "Front Left",
    FR: "Front Right",
    FC: "Center / Sub",
    RL: "Rear Left",
    RR: "Rear Right",
  };
  const SPEAKER_COORDS = {
    FL: { x: 68, y: 78, group: "front" },
    FR: { x: 292, y: 78, group: "front" },
    FC: { x: 180, y: 68, group: "center" },
    RL: { x: 68, y: 222, group: "rear" },
    RR: { x: 292, y: 222, group: "rear" },
  };
  const REAR_PRESET_DB = { quiet: -6.0, medium: 0.0, loud: 4.0 };
  const SAMPLE_RATE = 48000;

  let state = null;
  let toastTimer = null;
  let debounceTimers = {};
  let selectedSpeaker = "FL";
  let selectedPairSlot = "FL";
  let lastScanDevices = [];
  let eqDraft = null;
  let eqDirty = false;
  let tuningInitialized = false;
  let eqBandsInitialized = false;
  let demoState = { running: false, elapsed_s: 0, duration_s: 85, segment: "" };
  let demoTickTimer = null;
  let powerState = { state: "on", phase: "ready", progress: 100, detail: "" };
  let powerPollTimer = null;
  let refreshInFlight = false;
  let confirmTimers = {};
  const activeInputs = new Set();

  // Zero-rubber-banding coalesced live settings queue & version epoch
  let settingsEpoch = 0;
  let lastLocalEditTs = 0;
  let liveQueuePayload = null;
  let liveFlushTimer = null;
  let liveSaveInFlight = false;

  function markLocalEdit() {
    settingsEpoch += 1;
    lastLocalEditTs = Date.now();
  }

  function mergeDeep(target, src) {
    const out = { ...target };
    for (const [k, v] of Object.entries(src || {})) {
      if (v && typeof v === "object" && !Array.isArray(v) && out[k] && typeof out[k] === "object" && !Array.isArray(out[k])) {
        out[k] = mergeDeep(out[k], v);
      } else {
        out[k] = v;
      }
    }
    return out;
  }

  async function flushLiveSettings() {
    if (liveSaveInFlight || !liveQueuePayload) return;
    const payload = liveQueuePayload;
    liveQueuePayload = null;
    liveSaveInFlight = true;
    try {
      const res = await api("/api/settings", { method: "POST", body: JSON.stringify(payload) });
      if (res.apply_warning) showToast(`Saved (${res.apply_warning})`);
    } catch (err) {
      showToast(`Error: ${err.message}`);
    } finally {
      liveSaveInFlight = false;
      if (liveQueuePayload) {
        flushLiveSettings();
      }
    }
  }

  function queueLiveSettings(patch, delayMs = 50) {
    markLocalEdit();
    liveQueuePayload = mergeDeep(liveQueuePayload || {}, patch);
    clearTimeout(liveFlushTimer);
    liveFlushTimer = setTimeout(flushLiveSettings, delayMs);
  }

  function escapeHtml(s) {
    return String(s ?? "")
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;")
      .replace(/'/g, "&#39;");
  }

  function isControlBusy(el) {
    return Boolean(el && (document.activeElement === el || activeInputs.has(el.id)));
  }

  function trackControlDrag(el) {
    if (!el || !el.id) return;
    const markStart = () => activeInputs.add(el.id);
    const markEnd = () => setTimeout(() => activeInputs.delete(el.id), 350);
    el.addEventListener("pointerdown", markStart);
    el.addEventListener("touchstart", markStart, { passive: true });
    el.addEventListener("pointerup", markEnd);
    el.addEventListener("pointercancel", markEnd);
    el.addEventListener("touchend", markEnd);
    el.addEventListener("change", markEnd);
  }

  const DEMO_SEGMENTS = [
    [0, 10, "Corner chimes"],
    [10, 26, "Front vs Quad"],
    [26, 46, "360° panner"],
    [46, 53, "Sync clicks"],
    [53, 85, "Stereo upmix"],
  ];

  function fmtMmSs(sec) {
    const s = Math.max(0, Math.floor(sec));
    const m = Math.floor(s / 60);
    const r = s % 60;
    return `${m}:${r < 10 ? "0" : ""}${r}`;
  }

  function renderDemo() {
    const btn = $("demo-toggle-btn");
    const timeEl = $("demo-time");
    const segEl = $("demo-segment");
    const fillEl = $("demo-progress-fill");
    if (!btn || !timeEl || !segEl || !fillEl) return;

    const dur = demoState.duration_s || 85;
    if (demoState.running) {
      const el = Math.min(dur, Math.max(0, demoState.elapsed_s || 0));
      let seg = demoState.segment || "Playing";
      for (const [s0, s1, label] of DEMO_SEGMENTS) {
        if (el >= s0 && el < s1) { seg = label; break; }
      }
      timeEl.textContent = `${fmtMmSs(el)} / ${fmtMmSs(dur)}`;
      timeEl.classList.add("accent-text");
      segEl.textContent = `Playing: ${seg}`;
      fillEl.style.width = `${((el / dur) * 100).toFixed(1)}%`;
      btn.textContent = "Stop Sequence";
      btn.classList.remove("primary");
      btn.classList.add("danger");
    } else {
      timeEl.textContent = fmtMmSs(dur);
      timeEl.classList.remove("accent-text");
      segEl.textContent = "Corner chimes · Front vs Quad · 360° panner · Sync clicks · Stereo upmix";
      fillEl.style.width = "0%";
      btn.textContent = "Play Sequence";
      btn.classList.remove("danger");
      btn.classList.add("primary");
    }
  }

  function syncDemoTicker() {
    clearInterval(demoTickTimer);
    if (!demoState.running) return;
    demoTickTimer = setInterval(() => {
      if (!demoState.running) { clearInterval(demoTickTimer); return; }
      demoState.elapsed_s = Math.min(demoState.duration_s || 85, (demoState.elapsed_s || 0) + 1);
      if (demoState.elapsed_s >= (demoState.duration_s || 85)) {
        demoState.running = false;
        clearInterval(demoTickTimer);
      }
      renderDemo();
    }, 1000);
  }

  const $ = (id) => document.getElementById(id);
  const SVG_NS = "http://www.w3.org/2000/svg";

  function elSvg(tag, attrs = {}, text = "") {
    const node = document.createElementNS(SVG_NS, tag);
    Object.entries(attrs).forEach(([k, v]) => node.setAttribute(k, String(v)));
    if (text) node.textContent = text;
    return node;
  }

  function showToast(msg) {
    const el = $("toast");
    el.textContent = msg;
    el.classList.remove("hidden");
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => el.classList.add("hidden"), 2400);
  }

  function debounce(key, fn, ms) {
    clearTimeout(debounceTimers[key]);
    debounceTimers[key] = setTimeout(fn, ms);
  }

  async function api(path, opts = {}) {
    const res = await fetch(path, {
      headers: { "Content-Type": "application/json" },
      credentials: "same-origin",
      ...opts,
    });
    const data = await res.json().catch(() => ({ ok: false, error: "Bad response" }));
    if (res.status === 401 && data.pin_required) {
      showPinGate(true);
      throw new Error("PIN required");
    }
    if (!res.ok || data.ok === false) {
      throw new Error(data.error || `HTTP ${res.status}`);
    }
    return data;
  }

  function showPinGate(show) {
    $("pin-gate").classList.toggle("hidden", !show);
    $("controls-root").classList.toggle("hidden", show);
    $("bottom-nav").classList.toggle("hidden", show);
  }

  function switchTab(tabName) {
    document.querySelectorAll(".tab-panel").forEach((p) => {
      p.classList.toggle("active", p.dataset.tab === tabName);
    });
    document.querySelectorAll(".nav-btn").forEach((b) => {
      b.classList.toggle("active", b.dataset.goTab === tabName);
    });
  }

  /* ==================== ROOM GEOMETRY & SVG FLOORPLAN ==================== */
  function computeSpeakerDistance(ch, room) {
    const w = room?.width_m || 3.6;
    const l = room?.length_m || 4.2;
    const seatY = ((room?.seat_depth_pct || 58) / 100) * l;
    const seatX = w / 2;
    const pos = {
      FL: [0.35, 0.45],
      FR: [w - 0.35, 0.45],
      FC: [w / 2, 0.40],
      RL: [0.35, l - 0.45],
      RR: [w - 0.35, l - 0.45],
    }[ch];
    const distM = Math.hypot(pos[0] - seatX, pos[1] - seatY);
    return { distM, tofMs: distM / 0.343 };
  }

  function renderRoomViz() {
    if (!state) return;
    const s = state.settings;
    const speakers = state.speakers || {};
    const room = s.room || { width_m: 3.6, length_m: 4.2, seat_depth_pct: 58 };

    const seatSvgY = 90 + ((room.seat_depth_pct - 25) / 60) * 120;
    const sofaOffset = seatSvgY - 166;
    $("svg-sweetspot").setAttribute("transform", `translate(0, ${sofaOffset.toFixed(1)})`);

    const rearDb = Number(s.rear_gain_db || 0);
    const haloShiftY = Math.max(-18, Math.min(18, rearDb * 1.8));
    $("svg-balance-halo").setAttribute("cy", (166 + haloShiftY).toFixed(1));
    $("svg-balance-halo").setAttribute("r", (s.master_muted ? 18 : 26 + (s.master_volume / 100) * 18).toFixed(1));

    $("svg-dim-w").textContent = `${room.width_m.toFixed(1)} m`;
    $("svg-dim-l").textContent = `${room.length_m.toFixed(1)} m`;
    $("room-dim-summary").textContent = `${room.width_m.toFixed(1)} × ${room.length_m.toFixed(1)} m`;

    const conesG = $("svg-cones");
    const raysG = $("svg-rays");
    const spkG = $("svg-speakers");
    conesG.innerHTML = "";
    raysG.innerHTML = "";
    spkG.innerHTML = "";

    const masterFactor = s.master_muted ? 0 : Math.max(0.2, s.master_volume / 100);

    const hasFc = Boolean(speakers.FC && speakers.FC.configured);
    if (!hasFc && selectedSpeaker === "FC") selectedSpeaker = "FL";
    const visibleChannels = hasFc ? CHANNELS : ["FL", "FR", "RL", "RR"];

    visibleChannels.forEach((ch) => {
      const c = SPEAKER_COORDS[ch];
      const sp = speakers[ch] || {};
      const trim = Number(sp.trim_db || 0);
      const delay = Number(sp.delay_ms || 0);
      const isRear = c.group === "rear";
      const effDb = trim + (isRear ? rearDb : 0);
      const gainScale = Math.max(0.4, Math.min(1.3, Math.pow(10, effDb / 28)));

      raysG.appendChild(elSvg("line", {
        x1: c.x,
        y1: c.y,
        x2: 180,
        y2: seatSvgY.toFixed(1),
        class: ch === selectedSpeaker ? "selected" : "",
      }));

      // Clean geometric acoustic wavefront rings (no blurry glow filters)
      if (sp.connected && !s.master_muted) {
        const baseR = 26 + 18 * masterFactor * gainScale;
        [0.72, 1.0].forEach((mult, idx) => {
          conesG.appendChild(elSvg("circle", {
            cx: c.x,
            cy: c.y,
            r: (baseR * mult).toFixed(1),
            class: "svg-wave",
            opacity: idx === 0 ? "0.26" : "0.12",
          }));
        });
      }

      const grp = elSvg("g", {
        class: `svg-spk-group ${sp.connected ? "connected" : ""} ${ch === selectedSpeaker ? "selected" : ""}`,
        transform: `translate(${c.x}, ${c.y})`,
      });

      const isCenter = c.group === "center";
      const boxW = isCenter ? 52 : 40;
      const boxH = isCenter ? 28 : 36;
      grp.appendChild(elSvg("rect", {
        x: (-boxW / 2).toFixed(0),
        y: (-boxH / 2).toFixed(0),
        width: boxW,
        height: boxH,
        rx: 8,
        class: "svg-spk-cube",
      }));
      grp.appendChild(elSvg("text", { x: 0, y: isCenter ? -1 : -2, "text-anchor": "middle", class: "svg-spk-label" }, ch));
      grp.appendChild(elSvg("text", { x: 0, y: isCenter ? 9 : 11, "text-anchor": "middle", class: "svg-spk-val" }, `${trim >= 0 ? "+" : ""}${trim.toFixed(1)}`));

      // Subtle corner connection dot
      const dotColor = sp.connected ? "#4ade80" : (sp.configured ? "#f87171" : "#5c6678");
      grp.appendChild(elSvg("circle", { cx: isCenter ? 20 : 14, cy: isCenter ? -8 : -12, r: 2.8, fill: dotColor }));

      // Clean uniform pill label outside cube
      const badgeY = isRear ? 32 : (isCenter ? 25 : -26);
      const parts = [];
      if (delay > 0) parts.push(`${delay}ms`);
      if (sp.battery != null) parts.push(`${sp.battery}%`);
      if (parts.length === 0) parts.push(sp.connected ? "OK" : (sp.configured ? "OFF" : "PAIR"));
      const txt = parts.join(" · ");
      const pillW = Math.max(38, txt.length * 5.6 + 10);

      grp.appendChild(elSvg("rect", {
        x: (-pillW / 2).toFixed(1),
        y: (badgeY - 9.5).toFixed(1),
        width: pillW.toFixed(1),
        height: 13,
        rx: 6.5,
        class: "svg-badge-bg",
      }));
      grp.appendChild(elSvg("text", { x: 0, y: badgeY, "text-anchor": "middle", class: "svg-badge-txt" }, txt));

      grp.addEventListener("click", () => {
        selectedSpeaker = ch;
        renderRoomViz();
        renderInspector();
      });

      spkG.appendChild(grp);
    });
  }

  function renderInspector() {
    if (!state) return;
    const ch = selectedSpeaker;
    const sp = (state.speakers && state.speakers[ch]) || { trim_db: 0, delay_ms: 0, connected: false, configured: false };
    const { distM, tofMs } = computeSpeakerDistance(ch, state.settings.room);

    $("insp-ch").textContent = ch;
    $("insp-name").textContent = CHANNEL_LABELS[ch];
    $("insp-dist").textContent = `${distM.toFixed(2)} m · ${tofMs.toFixed(1)} ms`;
    $("insp-beep-btn").disabled = !sp.connected;
    $("insp-pair-btn").textContent = sp.configured ? "Replace" : "Pair";

    if (!isControlBusy($("insp-trim"))) {
      $("insp-trim").value = sp.trim_db;
      $("insp-trim-val").textContent = `${sp.trim_db >= 0 ? "+" : ""}${Number(sp.trim_db).toFixed(1)} dB`;
    }
    if (!isControlBusy($("insp-delay"))) {
      $("insp-delay").value = sp.delay_ms;
      $("insp-delay-val").textContent = `${sp.delay_ms} ms`;
    }
  }

  /* ==================== BIQUAD EQ CURVE ==================== */
  function biquadMagDb(type, freq, q, gainDb, fEval) {
    const w0 = (2 * Math.PI * freq) / SAMPLE_RATE;
    const cosW0 = Math.cos(w0);
    const sinW0 = Math.sin(w0);
    const alpha = sinW0 / (2 * q);
    const A = Math.pow(10, gainDb / 40);

    let b0 = 1, b1 = 0, b2 = 0, a0 = 1, a1 = 0, a2 = 0;
    if (type === "highpass") {
      b0 = (1 + cosW0) / 2;
      b1 = -(1 + cosW0);
      b2 = (1 + cosW0) / 2;
      a0 = 1 + alpha;
      a1 = -2 * cosW0;
      a2 = 1 - alpha;
    } else if (type === "lowpass") {
      b0 = (1 - cosW0) / 2;
      b1 = 1 - cosW0;
      b2 = (1 - cosW0) / 2;
      a0 = 1 + alpha;
      a1 = -2 * cosW0;
      a2 = 1 - alpha;
    } else if (type === "peaking") {
      b0 = 1 + alpha * A;
      b1 = -2 * cosW0;
      b2 = 1 - alpha * A;
      a0 = 1 + alpha / A;
      a1 = -2 * cosW0;
      a2 = 1 - alpha / A;
    } else if (type === "highshelf") {
      const twoSqrtAAlpha = 2 * Math.sqrt(A) * alpha;
      b0 = A * ((A + 1) + (A - 1) * cosW0 + twoSqrtAAlpha);
      b1 = -2 * A * ((A - 1) + (A + 1) * cosW0);
      b2 = A * ((A + 1) + (A - 1) * cosW0 - twoSqrtAAlpha);
      a0 = (A + 1) - (A - 1) * cosW0 + twoSqrtAAlpha;
      a1 = 2 * ((A - 1) - (A + 1) * cosW0);
      a2 = (A + 1) - (A - 1) * cosW0 - twoSqrtAAlpha;
    }

    const w = (2 * Math.PI * fEval) / SAMPLE_RATE;
    const cosW = Math.cos(w), cos2W = Math.cos(2 * w);
    const sinW = Math.sin(w), sin2W = Math.sin(2 * w);
    const numRe = b0 + b1 * cosW + b2 * cos2W;
    const numIm = -(b1 * sinW + b2 * sin2W);
    const denRe = a0 + a1 * cosW + a2 * cos2W;
    const denIm = -(a1 * sinW + a2 * sin2W);
    const magSq = (numRe * numRe + numIm * numIm) / Math.max(1e-18, denRe * denRe + denIm * denIm);
    return 10 * Math.log10(Math.max(1e-12, magSq));
  }

  function kallsupRawAcousticsDb(f) {
    const bassRoll = biquadMagDb("highpass", 155, 0.65, 0, f);
    const brightPeak = biquadMagDb("peaking", 3100, 1.3, 3.6, f);
    const topRoll = f > 12000 ? -6 * Math.log2(f / 12000) : 0;
    return Math.max(-18, bassRoll + brightPeak + topRoll);
  }

  function renderEqGraph() {
    if (!eqDraft || !state) return;
    const bands = state.eq_bands || [];
    const W = 360, H = 160;
    const padL = 28, padR = 12, padT = 12, padB = 22;
    const plotW = W - padL - padR;
    const plotH = H - padT - padB;
    const fMin = 20, fMax = 20000, dbMin = -15, dbMax = 15;

    const xForFreq = (f) => padL + (Math.log10(f / fMin) / Math.log10(fMax / fMin)) * plotW;
    const yForDb = (db) => padT + ((dbMax - Math.max(dbMin, Math.min(dbMax, db))) / (dbMax - dbMin)) * plotH;

    const gridG = $("eq-grid");
    gridG.innerHTML = "";
    [50, 100, 200, 500, 1000, 2000, 5000, 10000].forEach((f) => {
      const x = xForFreq(f);
      gridG.appendChild(elSvg("line", { x1: x, y1: padT, x2: x, y2: padT + plotH, class: "eq-grid-line" }));
      gridG.appendChild(elSvg("text", { x, y: H - 6, "text-anchor": "middle", class: "eq-grid-text" }, f >= 1000 ? `${f / 1000}k` : `${f}`));
    });
    [-12, -6, 0, 6, 12].forEach((db) => {
      const y = yForDb(db);
      gridG.appendChild(elSvg("line", { x1: padL, y1: y, x2: padL + plotW, y2: y, class: db === 0 ? "eq-grid-zero" : "eq-grid-line" }));
      gridG.appendChild(elSvg("text", { x: padL - 5, y: y + 3, "text-anchor": "end", class: "eq-grid-text" }, `${db > 0 ? "+" : ""}${db}`));
    });

    const pts = [];
    const boomPts = [];
    const ghostPts = [];
    const steps = 120;
    const fcMode = state.settings?.fc_mode || "center_sub";
    const fcXover = Number(state.settings?.fc_crossover_hz || 130);
    const fcSubDb = Number(state.settings?.fc_sub_db ?? 2.0);
    const fcCtrDb = Number(state.settings?.fc_center_db ?? -5.0);
    const fcPeak = Math.max(fcSubDb, fcCtrDb, 0);
    const subLin = fcMode === "center_only" ? 0 : (fcMode === "sub_only" ? 1 : Math.pow(10, (fcSubDb - fcPeak) / 20));
    const ctrLin = fcMode === "sub_only" ? 0 : (fcMode === "center_only" ? 1 : Math.pow(10, (fcCtrDb - fcPeak) / 20));

    for (let i = 0; i <= steps; i++) {
      const f = fMin * Math.pow(fMax / fMin, i / steps);
      let db = 0;
      if (eqDraft.enabled) {
        db += Number(eqDraft.preamp_db || 0);
        // True 24 dB/oct LR4 high-pass (2x cascaded 12 dB/oct Butterworth)
        if (eqDraft.hpf_enabled) db += 2 * biquadMagDb("highpass", eqDraft.hpf_hz, 0.707, 0, f);
        bands.forEach((b) => {
          const g = Number(eqDraft.bands[b.key] || 0);
          if (Math.abs(g) > 0.01) db += biquadMagDb(b.type, b.freq, b.q, g, f);
        });
      }
      pts.push([xForFreq(f), yForDb(db)]);
      ghostPts.push([xForFreq(f), yForDb(kallsupRawAcousticsDb(f))]);

      // Boom 2 parallel 2-way LR4 response curve
      const subMagDb = biquadMagDb("highpass", 32, 0.707, 0, f) + 2 * biquadMagDb("lowpass", fcXover, 0.707, 0, f);
      const ctrMagDb = 2 * biquadMagDb("highpass", fcXover, 0.707, 0, f)
        + biquadMagDb("peaking", 2500, 1.1, 1.5, f)
        + biquadMagDb("lowpass", 5500, 0.707, 0, f);
      const boomAmp = subLin * Math.pow(10, subMagDb / 20) + ctrLin * Math.pow(10, ctrMagDb / 20);
      const boomDb = 20 * Math.log10(Math.max(1e-4, boomAmp));
      boomPts.push([xForFreq(f), yForDb(boomDb)]);
    }

    const dCurve = pts.map(([x, y], idx) => `${idx === 0 ? "M" : "L"}${x.toFixed(1)},${y.toFixed(1)}`).join(" ");
    const zeroY = yForDb(0).toFixed(1);
    $("eq-curve-path").setAttribute("d", dCurve);
    $("eq-area-path").setAttribute("d", `${dCurve} L${pts[pts.length - 1][0].toFixed(1)},${zeroY} L${pts[0][0].toFixed(1)},${zeroY} Z`);
    if ($("eq-boom-path")) {
      const showBoom = Boolean(state.speakers?.FC?.configured);
      $("eq-boom-path").setAttribute("d", showBoom ? boomPts.map(([x, y], idx) => `${idx === 0 ? "M" : "L"}${x.toFixed(1)},${y.toFixed(1)}`).join(" ") : "");
    }

    const showGhost = $("eq-show-ghost").checked;
    $("eq-kallsup-ghost").setAttribute("d", showGhost ? ghostPts.map(([x, y], idx) => `${idx === 0 ? "M" : "L"}${x.toFixed(1)},${y.toFixed(1)}`).join(" ") : "");

    const hpfLine = $("eq-hpf-line");
    if (eqDraft.enabled && eqDraft.hpf_enabled) {
      const hx = xForFreq(eqDraft.hpf_hz).toFixed(1);
      hpfLine.setAttribute("x1", hx);
      hpfLine.setAttribute("x2", hx);
      hpfLine.setAttribute("y1", padT);
      hpfLine.setAttribute("y2", padT + plotH);
      hpfLine.style.opacity = "0.75";
    } else {
      hpfLine.style.opacity = "0";
    }

    const handlesG = $("eq-handles");
    handlesG.innerHTML = "";
    if (eqDraft.enabled) {
      bands.forEach((b) => {
        const g = Number(eqDraft.bands[b.key] || 0) + Number(eqDraft.preamp_db || 0);
        handlesG.appendChild(elSvg("circle", { cx: xForFreq(b.freq).toFixed(1), cy: yForDb(g).toFixed(1), r: 3.5, class: "eq-handle" }));
      });
    }
  }

  function renderEqControls() {
    if (!eqDraft || !state) return;
    $("eq-enabled").checked = Boolean(eqDraft.enabled);
    $("eq-hpf-enabled").checked = Boolean(eqDraft.hpf_enabled);
    if (!isControlBusy($("eq-hpf-hz"))) {
      $("eq-hpf-hz").value = eqDraft.hpf_hz;
      $("eq-hpf-hz-val").textContent = `${eqDraft.hpf_hz} Hz`;
    }
    if (!isControlBusy($("eq-preamp"))) {
      $("eq-preamp").value = eqDraft.preamp_db;
      $("eq-preamp-val").textContent = `${Number(eqDraft.preamp_db).toFixed(1)} dB`;
    }
    $("eq-dirty-badge").textContent = "Live · Zero-Drop";
    $("eq-dirty-badge").classList.remove("accent-text");

    const presets = state.eq_presets || {};
    const customProfiles = Array.isArray(state.custom_eq_profiles) ? state.custom_eq_profiles : [];
    const grid = $("eq-presets-grid");
    grid.innerHTML = "";

    const hasFc = Boolean(state.speakers && state.speakers.FC && state.speakers.FC.configured);
    Object.entries(presets).forEach(([key, p]) => {
      if (!hasFc && key === "kallsup_sub_ready") return;
      const card = document.createElement("button");
      card.type = "button";
      card.className = `preset-card ${eqDraft.preset === key ? "active" : ""}`;
      card.innerHTML = `<div class="preset-card-title">${escapeHtml(p.name)}</div><div class="preset-card-tag">${escapeHtml(p.tag)}</div>`;
      card.addEventListener("click", () => {
        clearTimeout(liveFlushTimer);
        liveQueuePayload = null;
        markLocalEdit();
        eqDraft = {
          ...eqDraft,
          enabled: true,
          preset: key,
          hpf_enabled: p.hpf_enabled,
          hpf_hz: p.hpf_hz,
          preamp_db: p.preamp_db,
          bands: { ...p.bands },
        };
        if (state?.settings?.eq) {
          state.settings.eq = { ...state.settings.eq, ...eqDraft, bands: { ...eqDraft.bands } };
        }
        renderEqControls();
        saveSettings({ eq: { preset: key, enabled: true } }, `Profile: ${p.name}`);
      });
      grid.appendChild(card);
    });

    customProfiles.forEach((cp) => {
      const key = `user:${cp.id}`;
      const wrap = document.createElement("div");
      wrap.className = "preset-card-wrap";
      const tagTxt = hasFc
        ? `Custom · ${cp.fc_sub_db >= 0 ? "+" : ""}${Number(cp.fc_sub_db ?? 2).toFixed(0)} Sub · ${Number(cp.fc_crossover_hz || 130)} Hz`
        : `Custom · ${cp.hpf_enabled ? `${Number(cp.hpf_hz || 90)} Hz HPF` : "Full Range"}`;
      wrap.innerHTML = `
        <button type="button" class="preset-card ${eqDraft.preset === key ? "active" : ""}">
          <div class="preset-card-title">${escapeHtml(cp.name)}</div>
          <div class="preset-card-tag">${escapeHtml(tagTxt)}</div>
        </button>
        <button type="button" class="preset-del-btn" title="Delete profile" aria-label="Delete ${escapeHtml(cp.name)}">×</button>
      `;
      wrap.querySelector(".preset-card").addEventListener("click", () => {
        clearTimeout(liveFlushTimer);
        liveQueuePayload = null;
        markLocalEdit();
        eqDraft = {
          ...eqDraft,
          enabled: true,
          preset: key,
          hpf_enabled: Boolean(cp.hpf_enabled),
          hpf_hz: Number(cp.hpf_hz || 105),
          preamp_db: Number(cp.preamp_db ?? -2.0),
          bands: { ...(cp.bands || {}) },
        };
        if (state?.settings) {
          state.settings.eq = { ...state.settings.eq, ...eqDraft, bands: { ...eqDraft.bands } };
          if (cp.fc_mode) state.settings.fc_mode = cp.fc_mode;
          if (cp.fc_crossover_hz != null) state.settings.fc_crossover_hz = Number(cp.fc_crossover_hz);
          if (cp.fc_sub_db != null) state.settings.fc_sub_db = Number(cp.fc_sub_db);
          if (cp.fc_center_db != null) state.settings.fc_center_db = Number(cp.fc_center_db);
          syncBoomEqSlidersFromSettings(state.settings);
        }
        renderEqControls();
        saveSettings({ eq: { preset: key, enabled: true } }, `Profile: ${cp.name}`);
      });
      wrap.querySelector(".preset-del-btn").addEventListener("click", async (ev) => {
        ev.stopPropagation();
        try {
          const res = await api("/api/eq/profiles/delete", { method: "POST", body: JSON.stringify({ id: cp.id }) });
          if (state) {
            state.custom_eq_profiles = res.custom_eq_profiles || [];
            if (eqDraft.preset === key) eqDraft.preset = "custom";
          }
          renderEqControls();
          showToast(`Deleted "${cp.name}"`);
        } catch (err) {
          showToast(`Delete failed: ${err.message}`);
        }
      });
      grid.appendChild(wrap);
    });

    const curPreset = presets[eqDraft.preset];
    const curCustom = customProfiles.find((cp) => `user:${cp.id}` === eqDraft.preset);
    const boomAutoActive = Boolean(state.settings?.eq?.active_mode === "boom");
    if ($("eq-auto-boom")) $("eq-auto-boom").checked = Boolean(eqDraft.auto_boom !== false);
    $("eq-preset-name").textContent = curCustom ? curCustom.name : (curPreset ? curPreset.name : "Custom");
    $("eq-preset-desc").textContent = curCustom
      ? `Custom profile "${curCustom.name}" — saves both KALLSUP 5-band EQ and Boom 2 Sub/Center/Crossover.`
      : ((curPreset ? curPreset.description : "Custom KALLSUP + Boom 2 curve — type a name below to save it as a 1-tap profile.")
        + (boomAutoActive ? ` · Boom 2 LR4 crossover active at ${state.settings.fc_crossover_hz || 130} Hz.` : ""));

    const bands = state.eq_bands || [];
    if (!eqBandsInitialized) {
      const root = $("eq-bands-list");
      root.innerHTML = "";
      bands.forEach((b) => {
        const row = document.createElement("div");
        row.className = "eq-band-row slider-field";
        row.innerHTML = `
          <div class="field-head">
            <span>${b.short} · ${b.label}</span>
            <output id="eq-bval-${b.key}" class="meta-mono">0.0 dB</output>
          </div>
          <input id="eq-band-${b.key}" type="range" min="-12" max="12" step="0.5" value="0" />
        `;
        root.appendChild(row);
        const inp = $(`eq-band-${b.key}`);
        trackControlDrag(inp);
        inp.addEventListener("input", () => {
          const v = Number(inp.value);
          eqDraft.bands[b.key] = v;
          eqDraft.preset = "custom";
          if (state?.settings?.eq) {
            state.settings.eq.bands = { ...eqDraft.bands };
            state.settings.eq.preset = "custom";
          }
          $(`eq-bval-${b.key}`).textContent = `${v >= 0 ? "+" : ""}${v.toFixed(1)} dB`;
          $("eq-preset-name").textContent = "Custom";
          document.querySelectorAll("#eq-presets-grid .preset-card.active").forEach((el) => el.classList.remove("active"));
          renderEqGraph();
          queueLiveSettings({ eq: { preset: "custom", bands: { [b.key]: v } } }, 50);
        });
      });
      eqBandsInitialized = true;
    }

    bands.forEach((b) => {
      const v = Number(eqDraft.bands[b.key] || 0);
      const inp = $(`eq-band-${b.key}`);
      if (inp && !isControlBusy(inp)) inp.value = v;
      const out = $(`eq-bval-${b.key}`);
      if (out) out.textContent = `${v >= 0 ? "+" : ""}${v.toFixed(1)} dB`;
    });

    renderEqGraph();
  }

  function syncBoomEqSlidersFromSettings(s) {
    if (!s) return;
    if ($("fc-crossover") && !isControlBusy($("fc-crossover"))) {
      const fchz = s.fc_crossover_hz || 130;
      $("fc-crossover").value = fchz;
      $("fc-crossover-val").textContent = `${fchz} Hz`;
    }
    if ($("eq-fc-xover") && !isControlBusy($("eq-fc-xover"))) {
      const fchz = s.fc_crossover_hz || 130;
      $("eq-fc-xover").value = fchz;
      $("eq-fc-xover-val").textContent = `${fchz} Hz`;
      if ($("eq-boom-badge")) $("eq-boom-badge").textContent = `LR4 · ${fchz} Hz`;
    }
    if ($("eq-fc-sub") && !isControlBusy($("eq-fc-sub"))) {
      const sdb = Number(s.fc_sub_db ?? 2.0);
      $("eq-fc-sub").value = sdb;
      $("eq-fc-sub-val").textContent = `${sdb >= 0 ? "+" : ""}${sdb.toFixed(1)} dB`;
    }
    if ($("eq-fc-center") && !isControlBusy($("eq-fc-center"))) {
      const cdb = Number(s.fc_center_db ?? -5.0);
      $("eq-fc-center").value = cdb;
      $("eq-fc-center-val").textContent = `${cdb >= 0 ? "+" : ""}${cdb.toFixed(1)} dB`;
    }
  }

  /* ==================== SPEAKERS, SYNC & PAIRING ==================== */
  function renderSpeakersGrid(speakers) {
    const grid = $("speaker-grid");
    let connectedCount = 0;
    let totalSlots = 4;
    if (speakers.FC && speakers.FC.configured) totalSlots = 5;
    grid.innerHTML = "";

    const hasFc = Boolean(speakers.FC && speakers.FC.configured);
    if (!hasFc && selectedSpeaker === "FC") selectedSpeaker = "FL";
    const visibleChannels = hasFc ? CHANNELS : ["FL", "FR", "RL", "RR"];

    visibleChannels.forEach((ch) => {
      const sp = speakers[ch] || {};
      if (sp.connected) connectedCount++;
      const tile = document.createElement("div");
      tile.className = `spk-tile ${sp.connected ? "connected" : ""} ${ch === "FC" ? "span-full" : ""}`;
      const label = !sp.configured ? (ch === "FC" ? "Optional" : "Unpaired") : sp.connected ? (sp.battery != null ? `${sp.battery}%` : "Connected") : "Offline";
      const displayName = ch === "FC" ? "FC · Center / Sub" : ch;
      tile.innerHTML = `
        <div class="spk-top">
          <span class="spk-name">${displayName}</span>
          <span class="spk-state"><i></i>${label}</span>
        </div>
        <div class="spk-actions">
          <button type="button" class="btn sm" data-identify="${ch}" ${sp.connected ? "" : "disabled"}>Beep</button>
          <button type="button" class="btn sm" data-open-pair="${ch}">${sp.configured ? "Replace" : "Pair"}</button>
        </div>
      `;
      grid.appendChild(tile);
    });

    grid.querySelectorAll("[data-identify]").forEach((btn) => {
      btn.addEventListener("click", () => beepChannel(btn.dataset.identify, btn));
    });
    grid.querySelectorAll("[data-open-pair]").forEach((btn) => {
      btn.addEventListener("click", () => {
        setPairSlot(btn.dataset.openPair);
        switchTab("system");
      });
    });

    $("speaker-count").textContent = `${connectedCount}/${totalSlots} connected`;
  }

  async function beepChannel(ch, btn) {
    if (btn) btn.disabled = true;
    try {
      await api("/api/bluetooth/identify", { method: "POST", body: JSON.stringify({ channel: ch }) });
      showToast(`Beeping ${ch}`);
    } catch (err) {
      showToast(`Beep failed: ${err.message}`);
    } finally {
      if (btn) btn.disabled = false;
    }
  }

  function updateSyncViz(ms) {
    $("lipsync-val").textContent = `${ms > 0 ? "+" : ""}${ms} ms`;
    const pct = (ms / 300) * 50;
    const marker = $("sync-marker");
    if (pct < 0) {
      marker.style.left = `${50 + pct}%`;
      marker.style.width = `${Math.abs(pct)}%`;
    } else {
      marker.style.left = "50%";
      marker.style.width = `${Math.max(1.5, pct)}%`;
    }
  }

  function initTuningRows(speakers) {
    const root = $("speaker-tuning");
    root.innerHTML = "";
    CHANNELS.forEach((ch) => {
      const sp = speakers[ch] || { delay_ms: 0, trim_db: 0 };
      const row = document.createElement("div");
      row.id = `tune-row-${ch}`;
      row.className = "tune-row";
      row.innerHTML = `
        <div class="tune-head">${ch} · ${CHANNEL_LABELS[ch]}</div>
        <div class="two-col">
          <div class="slider-field">
            <div class="field-head">
              <label for="trim-${ch}">Trim</label>
              <output id="trim-val-${ch}" class="meta-mono">${Number(sp.trim_db).toFixed(1)} dB</output>
            </div>
            <input id="trim-${ch}" type="range" min="-12" max="6" step="0.5" value="${sp.trim_db}" />
          </div>
          <div class="slider-field">
            <div class="field-head">
              <label for="delay-${ch}">Delay</label>
              <output id="delay-val-${ch}" class="meta-mono">${sp.delay_ms} ms</output>
            </div>
            <input id="delay-${ch}" type="range" min="0" max="250" step="1" value="${sp.delay_ms}" />
          </div>
        </div>
      `;
      root.appendChild(row);

      const trimInput = $(`trim-${ch}`);
      trackControlDrag(trimInput);
      trimInput.addEventListener("input", () => {
        const val = Number(trimInput.value);
        $(`trim-val-${ch}`).textContent = `${val >= 0 ? "+" : ""}${val.toFixed(1)} dB`;
        if (state?.speakers?.[ch]) state.speakers[ch].trim_db = val;
        if (state?.settings?.speakers?.[ch]) state.settings.speakers[ch].trim_db = val;
        renderRoomViz();
        queueLiveSettings({ speakers: { [ch]: { trim_db: val } } }, 50);
      });

      const delayInput = $(`delay-${ch}`);
      trackControlDrag(delayInput);
      delayInput.addEventListener("input", () => {
        const ms = Number(delayInput.value);
        $(`delay-val-${ch}`).textContent = `${ms} ms`;
        if (state?.speakers?.[ch]) state.speakers[ch].delay_ms = ms;
        if (state?.settings?.speakers?.[ch]) state.settings.speakers[ch].delay_ms = ms;
        renderRoomViz();
        queueLiveSettings({ speakers: { [ch]: { delay_ms: ms } } }, 50);
      });
    });
    tuningInitialized = true;
  }

  function syncTuningSlidersFromState(speakers) {
    if (!tuningInitialized || !speakers) return;
    CHANNELS.forEach((ch) => {
      const sp = speakers[ch];
      if (!sp) return;
      const dEl = $(`delay-${ch}`);
      if (dEl && !isControlBusy(dEl)) {
        dEl.value = sp.delay_ms;
        $(`delay-val-${ch}`).textContent = `${sp.delay_ms} ms`;
      }
      const tEl = $(`trim-${ch}`);
      if (tEl && !isControlBusy(tEl)) {
        tEl.value = sp.trim_db;
        $(`trim-val-${ch}`).textContent = `${sp.trim_db >= 0 ? "+" : ""}${Number(sp.trim_db).toFixed(1)} dB`;
      }
    });
  }

  async function runPhoneMicAutoSync() {
    const btn = $("auto-sync-btn");
    const statusEl = $("auto-sync-status");
    const badgeEl = $("auto-sync-badge");

    if (!window.isSecureContext || !navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
      const httpsUrl = `https://${window.location.hostname}:8443${window.location.pathname}`;
      if (statusEl) {
        statusEl.innerHTML = `iPhone requires HTTPS for mic access. <a href="${httpsUrl}" style="color:var(--accent);text-decoration:underline">Tap here to open ${httpsUrl}</a> (accept the local certificate once), then tap Auto-Sync again.`;
      }
      showToast("Open HTTPS (:8443) for phone mic");
      return;
    }

    btn.disabled = true;
    btn.textContent = "Listening...";
    if (badgeEl) badgeEl.textContent = "Calibrating";
    if (statusEl) statusEl.textContent = "Hold your phone still at the listening spot — waking speakers and playing 5 chirps...";

    let stream = null;
    let audioCtx = null;
    try {
      // Create & resume AudioContext synchronously inside click gesture so iOS Safari never leaves it suspended (H7)
      const AudioCtx = window.AudioContext || window.webkitAudioContext;
      audioCtx = new AudioCtx();
      if (audioCtx.state === "suspended") audioCtx.resume().catch(() => {});

      stream = await navigator.mediaDevices.getUserMedia({
        audio: { echoCancellation: false, noiseSuppression: false, autoGainControl: false },
      });
      if (audioCtx.state === "suspended") await audioCtx.resume();
      const sampleRate = audioCtx.sampleRate || 48000;
      const source = audioCtx.createMediaStreamSource(stream);
      const proc = audioCtx.createScriptProcessor(4096, 1, 1);
      const zeroGain = audioCtx.createGain();
      zeroGain.gain.value = 0;
      const chunks = [];
      proc.onaudioprocess = (ev) => {
        chunks.push(new Float32Array(ev.inputBuffer.getChannelData(0)));
      };
      source.connect(proc);
      proc.connect(zeroGain);
      zeroGain.connect(audioCtx.destination);

      // Let iOS mic stream settle briefly before firing the Pi's 5.45s 5-chirp probe
      await new Promise((resolve) => setTimeout(resolve, 350));
      await api("/api/sync/chirp", { method: "POST", body: JSON.stringify({}) });
      // Record 7.9s after chirp start (~8.25s total) to comfortably cover startup + 5.45s probe + BT latency (H7)
      await new Promise((resolve) => setTimeout(resolve, 7900));

      zeroGain.disconnect();
      proc.disconnect();
      source.disconnect();
      stream.getTracks().forEach((t) => t.stop());
      await audioCtx.close();
      stream = null;
      audioCtx = null;

      btn.textContent = "Analyzing...";
      if (statusEl) statusEl.textContent = "Cross-correlating speaker arrival times...";

      // Flatten Float32 chunks to Int16 PCM and base64-encode
      const totalLen = chunks.reduce((acc, c) => acc + c.length, 0);
      if (totalLen < sampleRate * 6.0) {
        throw new Error("Microphone captured too little audio — check Safari mic permissions and retry.");
      }
      const pcm = new Int16Array(totalLen);
      let off = 0;
      for (const c of chunks) {
        for (let i = 0; i < c.length; i++) {
          const s = Math.max(-1, Math.min(1, c[i]));
          pcm[off++] = s < 0 ? s * 0x8000 : s * 0x7fff;
        }
      }
      const bytes = new Uint8Array(pcm.buffer);
      let bin = "";
      const step = 0x8000;
      for (let i = 0; i < bytes.length; i += step) {
        bin += String.fromCharCode.apply(null, bytes.subarray(i, i + step));
      }
      const pcm_b64 = btoa(bin);

      const res = await api("/api/sync/analyze", {
        method: "POST",
        body: JSON.stringify({ pcm_b64, sample_rate: sampleRate, apply: true }),
      });

      const summary = Object.entries(res.new_delays_ms || {})
        .map(([ch, ms]) => `${ch} ${ms}ms`)
        .join(" · ");
      if (badgeEl) badgeEl.textContent = `Aligned (${res.spread_before_ms}ms → ~0ms)`;
      if (statusEl) statusEl.textContent = `Aligned ${res.detected_count} speakers (was ${res.spread_before_ms} ms spread): ${summary}`;
      showToast("Speakers aligned!");
      await refresh();
      if (state?.settings?.speakers) syncTuningSlidersFromState(state.settings.speakers);
    } catch (err) {
      if (badgeEl) badgeEl.textContent = "Retry";
      if (statusEl) statusEl.textContent = `Auto-Sync error: ${err.message}`;
      showToast(`Sync failed: ${err.message}`);
    } finally {
      if (stream) stream.getTracks().forEach((t) => t.stop());
      if (audioCtx) audioCtx.close().catch(() => {});
      btn.disabled = false;
      btn.textContent = "Auto-Sync (Phone Mic)";
    }
  }

  function setPairSlot(ch) {
    selectedPairSlot = ch;
  }

  function renderScanResults() {
    const root = $("bt-scan-results");
    const showAll = $("bt-show-all").checked;
    const filtered = showAll ? lastScanDevices : lastScanDevices.filter((d) => d.is_kallsup || d.assigned_channel);
    const kCount = lastScanDevices.filter((d) => d.is_kallsup).length;
    if ($("bt-found-count")) {
      $("bt-found-count").textContent = `${kCount} speaker${kCount === 1 ? "" : "s"} found`;
    }

    if (filtered.length === 0) {
      root.innerHTML = `<p class="help-text">${
        lastScanDevices.length > 0 ? "No KALLSUP or Soundcore devices found. Enable 'All devices' or re-scan." : "Tap Scan while your speakers are in pairing mode."
      }</p>`;
      return;
    }

    root.innerHTML = "";
    filtered.forEach((dev) => {
      const row = document.createElement("div");
      row.className = `bt-item ${dev.connected ? "connected" : ""}`;
      const statusText = dev.connected ? "Connected" : (dev.paired ? "Paired (offline)" : "New");
      const rawTitle = dev.is_kallsup ? `${dev.name} · ${dev.short_id || dev.mac.slice(-5)}` : dev.name;
      const safeTitle = escapeHtml(rawTitle);
      const safeMac = escapeHtml(dev.mac);

      row.innerHTML = `
        <div class="bt-item-head">
          <div class="bt-info">
            <div class="bt-name">${safeTitle}</div>
            <div class="bt-mac">${safeMac} · ${statusText}</div>
          </div>
          <div class="btn-group">
            ${dev.connected
              ? `<button type="button" class="btn sm" data-beep-mac="${safeMac}">Beep</button>`
              : `<button type="button" class="btn sm primary" data-connect-mac="${safeMac}">Connect</button>`
            }
            <button type="button" class="btn sm danger" data-forget-mac="${safeMac}" title="Remove from Bluetooth">×</button>
          </div>
        </div>
        ${dev.connected ? `
        <div class="bt-slot-row" role="group" aria-label="Assign speaker position">
          ${CHANNELS.map((ch) => `<button type="button" class="bt-slot-btn ${dev.assigned_channel === ch ? "active" : ""}" data-assign-mac="${safeMac}" data-assign-ch="${ch}">${ch}</button>`).join("")}
        </div>` : ""}
      `;

      const title = rawTitle;
      const connBtn = row.querySelector("[data-connect-mac]");
      if (connBtn) {
        connBtn.addEventListener("click", async () => {
          connBtn.disabled = true;
          connBtn.textContent = "Connecting...";
          $("pair-error").classList.add("hidden");
          try {
            const res = await api("/api/bluetooth/connect", { method: "POST", body: JSON.stringify({ mac: dev.mac }) });
            if (res.devices) lastScanDevices = res.devices;
            showToast(`Connected ${title} — listen for chime`);
            await refresh();
            renderScanResults();
          } catch (err) {
            $("pair-error").textContent = err.message;
            $("pair-error").classList.remove("hidden");
            connBtn.disabled = false;
            connBtn.textContent = "Connect";
          }
        });
      }

      const beepBtn = row.querySelector("[data-beep-mac]");
      if (beepBtn) {
        beepBtn.addEventListener("click", async () => {
          beepBtn.disabled = true;
          $("pair-error").classList.add("hidden");
          try {
            await api("/api/bluetooth/identify", { method: "POST", body: JSON.stringify({ mac: dev.mac }) });
            showToast(`Beeping ${title}`);
          } catch (err) {
            $("pair-error").textContent = err.message;
            $("pair-error").classList.remove("hidden");
          } finally {
            beepBtn.disabled = false;
          }
        });
      }

      const forgetBtn = row.querySelector("[data-forget-mac]");
      if (forgetBtn) {
        forgetBtn.addEventListener("click", async () => {
          if (!window.confirm(`Forget ${title} (${dev.mac})?`)) return;
          forgetBtn.disabled = true;
          try {
            const res = await api("/api/bluetooth/forget", { method: "POST", body: JSON.stringify({ mac: dev.mac }) });
            if (res.devices) lastScanDevices = res.devices;
            showToast(`Removed ${title}`);
            await refresh();
            renderScanResults();
          } catch (err) {
            $("pair-error").textContent = err.message;
            $("pair-error").classList.remove("hidden");
            forgetBtn.disabled = false;
          }
        });
      }

      row.querySelectorAll("[data-assign-ch]").forEach((slotBtn) => {
        slotBtn.addEventListener("click", async () => {
          const ch = slotBtn.dataset.assignCh;
          slotBtn.disabled = true;
          $("pair-error").classList.add("hidden");
          try {
            const res = await api("/api/bluetooth/assign", { method: "POST", body: JSON.stringify({ mac: dev.mac, channel: ch }) });
            if (res.devices) lastScanDevices = res.devices;
            showToast(`Assigned ${title} → ${ch}`);
            await refresh();
            renderScanResults();
          } catch (err) {
            $("pair-error").textContent = err.message;
            $("pair-error").classList.remove("hidden");
            slotBtn.disabled = false;
          }
        });
      });

      root.appendChild(row);
    });
  }

  function renderPower(power) {
    if (power) powerState = { ...powerState, ...power };
    const st = powerState.state || "on";
    const isOff = st === "standby" || st === "idle_sleep";
    const isBusy = st === "waking" || st === "shutdown" || st === "rebooting" || (isOff && powerState.phase && powerState.phase !== "idle" && powerState.phase !== "ready");

    const pBtn = $("power-btn");
    if (pBtn) {
      pBtn.classList.toggle("is-on", st === "on" && !isBusy);
      pBtn.classList.toggle("is-standby", isOff);
      pBtn.classList.toggle("is-busy", isBusy);
      pBtn.title = isOff ? "Speakers disconnected — tap to turn on" : "Turn system off or shut down";
    }

    const banner = $("standby-card");
    if (banner) {
      const showBanner = st !== "on";
      banner.classList.toggle("hidden", !showBanner);
      if (showBanner) {
        const titles = {
          standby: "System Off",
          idle_sleep: "Speakers Disconnected (Idle)",
          waking: "Turning System On...",
          shutdown: "Shutting Down Pi...",
          rebooting: "Rebooting Pi...",
        };
        $("standby-title").textContent = titles[st] || "System Off";
        $("standby-phase").textContent = isBusy ? `${powerState.progress || 0}%` : (st === "idle_sleep" ? "Idle Sleep" : "Standby");
        $("standby-detail").textContent = powerState.detail || "All speakers are disconnected so they can power down.";
        const progWrap = $("standby-progress-wrap");
        const progFill = $("standby-progress-fill");
        if (progWrap && progFill) {
          progWrap.classList.toggle("hidden", !isBusy);
          progFill.style.width = `${Math.max(5, Math.min(100, powerState.progress || 0))}%`;
        }
        const wakeBtn = $("standby-wake-btn");
        if (wakeBtn) {
          wakeBtn.disabled = isBusy;
          wakeBtn.textContent = st === "waking" ? "Turning On..." : (st === "idle_sleep" ? "Reconnect Speakers" : "Turn On System");
        }
      }
    }

    if ($("sheet-standby-btn")) $("sheet-standby-btn").classList.toggle("hidden", st === "standby");
    if ($("sheet-wake-btn")) $("sheet-wake-btn").classList.toggle("hidden", !isOff);
    if ($("sys-standby-btn")) {
      $("sys-standby-btn").textContent = isOff ? "Turn On / Reconnect Speakers" : "Turn Off Speakers (Standby)";
    }

    // Poll faster during active power transitions so progress feels snappy
    clearTimeout(powerPollTimer);
    if (isBusy) {
      powerPollTimer = setTimeout(() => refresh(), 1200);
    }
  }

  function openPowerSheet(open) {
    const sheet = $("power-sheet");
    if (!sheet) return;
    sheet.classList.toggle("hidden", !open);
    // Reset any two-tap confirmations when opening/closing
    ["sheet-reboot-btn", "sheet-shutdown-btn"].forEach((id) => {
      const b = $(id);
      if (b && b.dataset.defaultLabel) {
        b.textContent = b.dataset.defaultLabel;
        delete b.dataset.armed;
      }
      clearTimeout(confirmTimers[id]);
    });
  }

  async function triggerPower(mode) {
    try {
      const res = await api("/api/power", { method: "POST", body: JSON.stringify({ mode }) });
      if (res.power) renderPower(res.power);
      openPowerSheet(false);
      const msgs = {
        standby: "Turning off — disconnecting speakers...",
        on: "Turning on — waking speakers...",
        shutdown: "Shutting down Raspberry Pi...",
        reboot: "Rebooting Raspberry Pi...",
      };
      showToast(msgs[mode] || "Done");
      setTimeout(() => refresh(), 1200);
    } catch (err) {
      showToast(`Power error: ${err.message}`);
    }
  }

  function twoTapConfirm(btn, armedText, onConfirm) {
    if (!btn.dataset.defaultLabel) btn.dataset.defaultLabel = btn.textContent;
    if (btn.dataset.armed === "1") {
      clearTimeout(confirmTimers[btn.id]);
      btn.textContent = btn.dataset.defaultLabel;
      delete btn.dataset.armed;
      onConfirm();
      return;
    }
    btn.dataset.armed = "1";
    btn.textContent = armedText;
    clearTimeout(confirmTimers[btn.id]);
    confirmTimers[btn.id] = setTimeout(() => {
      btn.textContent = btn.dataset.defaultLabel;
      delete btn.dataset.armed;
    }, 4000);
  }

  function renderStatus(data, skipSliders = false) {
    if (skipSliders && state) {
      // Preserve local optimistic settings & speaker trim/delay during active drags / recent edits so sliders NEVER rubber-band!
      const mergedSpeakers = {};
      CHANNELS.forEach((ch) => {
        const fresh = (data.speakers && data.speakers[ch]) || {};
        const prev = (state.speakers && state.speakers[ch]) || {};
        mergedSpeakers[ch] = {
          ...fresh,
          trim_db: prev.trim_db != null ? prev.trim_db : fresh.trim_db,
          delay_ms: prev.delay_ms != null ? prev.delay_ms : fresh.delay_ms,
        };
      });
      state = { ...data, settings: state.settings, speakers: mergedSpeakers };
    } else {
      state = data;
    }
    const s = state.settings;
    if (data.power) renderPower(data.power);

    $("airplay-title").textContent = s.airplay_name || "Surround Speakers";
    $("host-meta").textContent = `${data.hostname}.local`;

    const pill = $("airplay-pill");
    const isStandby = (data.power && data.power.state === "standby");
    const playing = Boolean(!isStandby && data.airplay && data.airplay.playing);
    pill.classList.toggle("playing", playing);
    $("airplay-state").textContent = isStandby ? "Off" : (playing ? "Playing" : "Idle");

    if (!skipSliders) {
      if (!isControlBusy($("master-volume"))) {
        $("master-volume").value = s.master_volume;
        $("master-volume-val").textContent = s.master_muted ? "Muted" : `${s.master_volume}%`;
        // PipeWire uses cubic volume mapping: 20*log10((v/100)^3) = 60*log10(v/100)
        const dbEst = s.master_volume <= 0 ? "-∞" : (60 * Math.log10(s.master_volume / 100)).toFixed(1);
        $("master-db-val").textContent = `${dbEst} dB`;
      }
      $("mute-btn").textContent = s.master_muted ? "Unmute" : "Mute";
      $("mute-btn").classList.toggle("danger", Boolean(s.master_muted));

      document.querySelectorAll("[data-rear]").forEach((btn) => {
        btn.classList.toggle("active", btn.dataset.rear === s.rear_preset);
      });
      if (!isControlBusy($("rear-gain-slider"))) {
        $("rear-gain-slider").value = s.rear_gain_db;
        $("rear-gain-val").textContent = `${s.rear_gain_db >= 0 ? "+" : ""}${Number(s.rear_gain_db).toFixed(1)} dB`;
      }
    }

    // Center / Sub (FC) visibility & state (cleanly hidden in 4.0 Quad mode!)
    const fcSpk = (data.speakers || {}).FC || {};
    const hasFc = Boolean(fcSpk.configured);
    if ($("fc-room-card")) $("fc-room-card").classList.toggle("hidden", !hasFc);
    if ($("eq-boom-card")) $("eq-boom-card").classList.toggle("hidden", !hasFc);
    if ($("eq-legend-boom")) $("eq-legend-boom").classList.toggle("hidden", !hasFc);
    if ($("eq-auto-boom-wrap")) $("eq-auto-boom-wrap").classList.toggle("hidden", !hasFc);
    if ($("sync-click-fc-btn")) $("sync-click-fc-btn").classList.toggle("hidden", !hasFc);
    if ($("sync-click-rr-btn")) $("sync-click-rr-btn").classList.toggle("hidden", hasFc);
    if ($("sync-click-all-btn")) $("sync-click-all-btn").textContent = hasFc ? "All 5" : "All 4";
    if ($("tune-row-FC")) $("tune-row-FC").classList.toggle("hidden", !hasFc);
    const fcBadge = $("fc-status-badge");
    if (fcBadge) {
      fcBadge.textContent = fcSpk.connected ? "Connected" : (fcSpk.configured ? "Offline" : "Unpaired");
      fcBadge.classList.toggle("accent-text", Boolean(fcSpk.connected));
    }
    if (!skipSliders) {
      document.querySelectorAll("[data-fc-mode]").forEach((btn) => {
        btn.classList.toggle("active", btn.dataset.fcMode === (s.fc_mode || "center_sub"));
      });
      syncBoomEqSlidersFromSettings(s);
      if ($("fc-trim") && !isControlBusy($("fc-trim"))) {
        const ft = Number((s.speakers && s.speakers.FC && s.speakers.FC.trim_db) || 0);
        $("fc-trim").value = ft;
        $("fc-trim-val").textContent = `${ft >= 0 ? "+" : ""}${ft.toFixed(1)} dB`;
      }
    }

    if (!skipSliders && s.room) {
      if (!isControlBusy($("room-width"))) {
        $("room-width").value = s.room.width_m;
        $("room-width-val").textContent = `${s.room.width_m.toFixed(1)} m`;
      }
      if (!isControlBusy($("room-length"))) {
        $("room-length").value = s.room.length_m;
        $("room-length-val").textContent = `${s.room.length_m.toFixed(1)} m`;
      }
      if (!isControlBusy($("seat-depth"))) {
        $("seat-depth").value = s.room.seat_depth_pct;
        $("seat-depth-val").textContent = `${s.room.seat_depth_pct}%`;
      }
    }

    if (!skipSliders && !isControlBusy($("lipsync"))) {
      $("lipsync").value = s.lipsync_offset_ms;
      updateSyncViz(s.lipsync_offset_ms);
    }
    document.querySelectorAll("[data-upmix]").forEach((b) => {
      b.classList.toggle("active", b.dataset.upmix === s.upmix_mode);
    });
    const upmixMeta = {
      cinema_3d: ["Cinema 3D", "Dolby-style center lock on Boom 2, widened front stage, and decorrelated 3D rear hemisphere (130 Hz–6.8 kHz, asymmetric Haas delay)."],
      psd: ["PSD", "PipeWire built-in Phase-Shifted Delay upmixer — balanced surround for general music and casual listening."],
      "filter-chain": ["L−R Matrix", "Classic passive L−R difference surround with symmetric rear delay."],
    };
    const [umLabel, umDesc] = upmixMeta[s.upmix_mode] || upmixMeta.psd;
    $("upmix-mode-label").textContent = umLabel;
    if ($("upmix-mode-desc")) $("upmix-mode-desc").textContent = umDesc;
    if (!skipSliders && !isControlBusy($("upmix-rear-delay"))) {
      $("upmix-rear-delay").value = s.upmix_rear_delay_ms;
      $("upmix-rear-delay-val").textContent = `${s.upmix_rear_delay_ms} ms`;
    }
    if (document.activeElement !== $("airplay-name-input")) {
      $("airplay-name-input").value = s.airplay_name || "";
    }

    const stabGrid = $("stability-grid");
    const profiles = data.stability_profiles || {};
    stabGrid.innerHTML = "";
    Object.entries(profiles).forEach(([key, prof]) => {
      const b = document.createElement("button");
      b.type = "button";
      b.className = `seg-btn ${s.stability_profile === key ? "active" : ""}`;
      b.textContent = prof.name;
      b.addEventListener("click", () => saveSettings({ stability_profile: key }, `Buffer: ${prof.name}`));
      stabGrid.appendChild(b);
    });
    $("stability-desc").textContent = profiles[s.stability_profile]?.description || "";

    const idleMin = Number(s.idle_disconnect_min ?? 5);
    if ($("idle-disconnect-label")) {
      $("idle-disconnect-label").textContent = idleMin > 0 ? `${idleMin} min silence` : "Disabled";
    }
    document.querySelectorAll("[data-idle-min]").forEach((b) => {
      b.classList.toggle("active", Number(b.dataset.idleMin) === idleMin);
    });

    if (!skipSliders && !eqDirty) {
      const eff = s.eq.active_mode === "boom" && s.eq.effective ? s.eq.effective : s.eq;
      eqDraft = {
        enabled: s.eq.enabled,
        auto_boom: s.eq.auto_boom !== false,
        preset: s.eq.preset,
        hpf_enabled: eff.hpf_enabled,
        hpf_hz: eff.hpf_hz,
        preamp_db: eff.preamp_db,
        bands: { ...eff.bands },
      };
      renderEqControls();
    }

    renderSpeakersGrid(data.speakers || {});
    if (data.demo) {
      demoState = { ...demoState, ...data.demo };
      renderDemo();
      syncDemoTicker();
    }
    if (Array.isArray(data.bluetooth_devices)) {
      lastScanDevices = data.bluetooth_devices;
      renderScanResults();
    }
    renderRoomViz();
    renderInspector();

    if (!tuningInitialized) {
      initTuningRows(s.speakers || {});
      if ($("tune-row-FC")) $("tune-row-FC").classList.toggle("hidden", !hasFc);
    } else if (!skipSliders) {
      syncTuningSlidersFromState(s.speakers || {});
    }
  }

  async function saveSettings(payload, toastText) {
    markLocalEdit();
    try {
      const res = await api("/api/settings", { method: "POST", body: JSON.stringify(payload) });
      if (toastText) showToast(toastText);
      if (res.apply_warning) showToast(`Saved (${res.apply_warning})`);
      if (res.settings && state && !liveSaveInFlight && !liveQueuePayload) {
        state.settings = { ...state.settings, ...res.settings };
        renderRoomViz();
        renderInspector();
      }
    } catch (err) {
      showToast(`Error: ${err.message}`);
    }
  }

  async function refresh() {
    if (refreshInFlight) return;
    refreshInFlight = true;
    const pollEpoch = settingsEpoch;
    try {
      const data = await api("/api/status");
      showPinGate(false);
      const userBusy =
        pollEpoch !== settingsEpoch ||
        liveSaveInFlight ||
        Boolean(liveQueuePayload) ||
        activeInputs.size > 0 ||
        (Date.now() - lastLocalEditTs) < 2200;
      renderStatus(data, userBusy);
    } catch (_) {
      // Handled by api()
    } finally {
      refreshInFlight = false;
    }
  }

  function bindEvents() {
    document.querySelectorAll(".nav-btn").forEach((btn) => {
      btn.addEventListener("click", () => switchTab(btn.dataset.goTab));
    });

    $("pin-form").addEventListener("submit", async (e) => {
      e.preventDefault();
      $("pin-error").classList.add("hidden");
      try {
        await api("/api/auth/login", { method: "POST", body: JSON.stringify({ pin: $("pin-input").value }) });
        $("pin-input").value = "";
        showPinGate(false);
        await refresh();
      } catch (err) {
        $("pin-error").textContent = err.message;
        $("pin-error").classList.remove("hidden");
      }
    });

    $("insp-beep-btn").addEventListener("click", () => beepChannel(selectedSpeaker, $("insp-beep-btn")));
    $("insp-pair-btn").addEventListener("click", () => {
      setPairSlot(selectedSpeaker);
      switchTab("system");
    });
    $("insp-trim").addEventListener("input", (e) => {
      const v = Number(e.target.value);
      $("insp-trim-val").textContent = `${v >= 0 ? "+" : ""}${v.toFixed(1)} dB`;
      if (state?.speakers?.[selectedSpeaker]) state.speakers[selectedSpeaker].trim_db = v;
      if (state?.settings?.speakers?.[selectedSpeaker]) state.settings.speakers[selectedSpeaker].trim_db = v;
      renderRoomViz();
      queueLiveSettings({ speakers: { [selectedSpeaker]: { trim_db: v } } }, 50);
    });
    $("insp-delay").addEventListener("input", (e) => {
      const ms = Number(e.target.value);
      $("insp-delay-val").textContent = `${ms} ms`;
      if (state?.speakers?.[selectedSpeaker]) state.speakers[selectedSpeaker].delay_ms = ms;
      if (state?.settings?.speakers?.[selectedSpeaker]) state.settings.speakers[selectedSpeaker].delay_ms = ms;
      renderRoomViz();
      queueLiveSettings({ speakers: { [selectedSpeaker]: { delay_ms: ms } } }, 50);
    });

    const setVol = (v) => {
      const clamped = Math.max(0, Math.min(100, Math.round(v)));
      $("master-volume").value = clamped;
      $("master-volume-val").textContent = `${clamped}%`;
      $("master-db-val").textContent = `${clamped <= 0 ? "-∞" : (60 * Math.log10(clamped / 100)).toFixed(1)} dB`;
      if (state) {
        state.settings.master_volume = clamped;
        state.settings.master_muted = false;
      }
      renderRoomViz();
      queueLiveSettings({ master_volume: clamped, master_muted: false }, 50);
    };
    $("master-volume").addEventListener("input", (e) => setVol(Number(e.target.value)));
    $("vol-down-btn").addEventListener("click", () => setVol(Number($("master-volume").value) - 5));
    $("vol-up-btn").addEventListener("click", () => setVol(Number($("master-volume").value) + 5));
    $("mute-btn").addEventListener("click", () => {
      const nextMuted = !(state?.settings?.master_muted);
      if (state) state.settings.master_muted = nextMuted;
      $("mute-btn").textContent = nextMuted ? "Unmute" : "Mute";
      $("mute-btn").classList.toggle("danger", nextMuted);
      $("master-volume-val").textContent = nextMuted ? "Muted" : `${$("master-volume").value}%`;
      renderRoomViz();
      saveSettings({ master_muted: nextMuted }, nextMuted ? "Muted" : "Unmuted");
    });

    document.querySelectorAll("[data-rear]").forEach((btn) => {
      btn.addEventListener("click", () => {
        const preset = btn.dataset.rear;
        const db = REAR_PRESET_DB[preset] ?? 0;
        $("rear-gain-slider").value = db;
        $("rear-gain-val").textContent = `${db >= 0 ? "+" : ""}${db.toFixed(1)} dB`;
        if (state) {
          state.settings.rear_preset = preset;
          state.settings.rear_gain_db = db;
        }
        document.querySelectorAll("[data-rear]").forEach((b) => b.classList.toggle("active", b === btn));
        renderRoomViz();
        saveSettings({ rear_preset: preset }, `Rear: ${preset}`);
      });
    });

    $("rear-gain-slider").addEventListener("input", (e) => {
      const db = Number(e.target.value);
      $("rear-gain-val").textContent = `${db >= 0 ? "+" : ""}${db.toFixed(1)} dB`;
      if (state) state.settings.rear_gain_db = db;
      renderRoomViz();
      queueLiveSettings({ rear_gain_db: db }, 50);
    });

    const updateRoom = () => {
      const w = Number($("room-width").value);
      const l = Number($("room-length").value);
      const sd = Number($("seat-depth").value);
      $("room-width-val").textContent = `${w.toFixed(1)} m`;
      $("room-length-val").textContent = `${l.toFixed(1)} m`;
      $("seat-depth-val").textContent = `${sd}%`;
      if (state) state.settings.room = { width_m: w, length_m: l, seat_depth_pct: sd };
      renderRoomViz();
      renderInspector();
      debounce("room", () => saveSettings({ room: { width_m: w, length_m: l, seat_depth_pct: sd } }), 350);
    };
    $("room-width").addEventListener("input", updateRoom);
    $("room-length").addEventListener("input", updateRoom);
    $("seat-depth").addEventListener("input", updateRoom);

    $("calc-room-delays-btn").addEventListener("click", () => {
      if (!state) return;
      if (!window.confirm("Replace your current Bluetooth-calibrated delays with geometry-only room distance delays?")) return;
      const tofs = {};
      const activeChs = (state.speakers?.FC?.configured) ? CHANNELS : ["FL", "FR", "RL", "RR"];
      activeChs.forEach((ch) => { tofs[ch] = computeSpeakerDistance(ch, state.settings.room).tofMs; });
      const maxTof = Math.max(...Object.values(tofs));
      const speakers = {};
      activeChs.forEach((ch) => { speakers[ch] = { delay_ms: Math.round(Math.max(0, maxTof - tofs[ch])) }; });
      saveSettings({ speakers }, "Room delays applied");
    });

    $("eq-enabled").addEventListener("change", () => {
      if (!eqDraft) return;
      eqDraft.enabled = $("eq-enabled").checked;
      renderEqGraph();
      saveSettings({ eq: { enabled: eqDraft.enabled } }, eqDraft.enabled ? "EQ on" : "EQ bypassed");
    });
    if ($("eq-auto-boom")) {
      $("eq-auto-boom").addEventListener("change", () => {
        if (!eqDraft) return;
        eqDraft.auto_boom = $("eq-auto-boom").checked;
        saveSettings({ eq: { auto_boom: eqDraft.auto_boom } }, eqDraft.auto_boom ? "Auto Boom 2 EQ on" : "Auto Boom 2 EQ off");
        setTimeout(refresh, 400);
      });
    }
    $("eq-show-ghost").addEventListener("change", renderEqGraph);
    $("eq-hpf-enabled").addEventListener("change", () => {
      if (!eqDraft) return;
      eqDraft.hpf_enabled = $("eq-hpf-enabled").checked;
      eqDraft.preset = "custom";
      renderEqControls();
      queueLiveSettings({ eq: { preset: "custom", hpf_enabled: eqDraft.hpf_enabled } }, 40);
    });
    $("eq-hpf-hz").addEventListener("input", (e) => {
      if (!eqDraft) return;
      eqDraft.hpf_hz = Number(e.target.value);
      eqDraft.preset = "custom";
      if (state?.settings?.eq) {
        state.settings.eq.hpf_hz = eqDraft.hpf_hz;
        state.settings.eq.preset = "custom";
      }
      $("eq-hpf-hz-val").textContent = `${eqDraft.hpf_hz} Hz`;
      $("eq-preset-name").textContent = "Custom";
      document.querySelectorAll("#eq-presets-grid .preset-card.active").forEach((el) => el.classList.remove("active"));
      renderEqGraph();
      queueLiveSettings({ eq: { preset: "custom", hpf_hz: eqDraft.hpf_hz } }, 50);
    });
    $("eq-preamp").addEventListener("input", (e) => {
      if (!eqDraft) return;
      eqDraft.preamp_db = Number(e.target.value);
      if (state?.settings?.eq) state.settings.eq.preamp_db = eqDraft.preamp_db;
      $("eq-preamp-val").textContent = `${eqDraft.preamp_db.toFixed(1)} dB`;
      renderEqGraph();
      queueLiveSettings({ eq: { preamp_db: eqDraft.preamp_db } }, 50);
    });
    $("eq-auto-preamp-btn").addEventListener("click", () => {
      if (!eqDraft) return;
      const maxBoost = Math.max(0, ...Object.values(eqDraft.bands).map(Number));
      eqDraft.preamp_db = Math.max(-12, Math.min(0, -Math.ceil(maxBoost * 2) / 2));
      renderEqControls();
      saveSettings({ eq: { preamp_db: eqDraft.preamp_db } }, `Preamp set to ${eqDraft.preamp_db.toFixed(1)} dB`);
    });
    $("eq-reset-bands-btn").addEventListener("click", () => {
      if (!eqDraft) return;
      Object.keys(eqDraft.bands).forEach((k) => { eqDraft.bands[k] = 0.0; });
      eqDraft.preamp_db = 0.0;
      eqDraft.preset = "custom";
      renderEqControls();
      saveSettings({ eq: { preset: "custom", preamp_db: 0.0, bands: { ...eqDraft.bands } } }, "Bands reset to 0 dB");
    });
    if ($("eq-save-profile-open")) {
      $("eq-save-profile-open").addEventListener("click", () => {
        const inp = $("eq-profile-name-input");
        if (inp) {
          inp.scrollIntoView({ behavior: "smooth", block: "center" });
          inp.focus();
        }
      });
    }
    if ($("eq-profile-form")) {
      $("eq-profile-form").addEventListener("submit", async (e) => {
        e.preventDefault();
        const inp = $("eq-profile-name-input");
        const name = (inp ? inp.value : "").trim();
        if (!name) return;
        // Flush any queued live slider tweaks first so the saved profile captures the exact current sliders
        clearTimeout(liveFlushTimer);
        await flushLiveSettings();
        try {
          const res = await api("/api/eq/profiles", { method: "POST", body: JSON.stringify({ name }) });
          if (state) {
            state.custom_eq_profiles = res.custom_eq_profiles || [];
            if (res.settings) state.settings = { ...state.settings, ...res.settings };
          }
          if (eqDraft && res.profile) eqDraft.preset = `user:${res.profile.id}`;
          if (inp) inp.value = "";
          renderEqControls();
          showToast(`Saved profile "${name}"`);
        } catch (err) {
          showToast(`Save failed: ${err.message}`);
        }
      });
    }

    if ($("eq-fc-sub")) {
      $("eq-fc-sub").addEventListener("input", (e) => {
        const v = Number(e.target.value);
        $("eq-fc-sub-val").textContent = `${v >= 0 ? "+" : ""}${v.toFixed(1)} dB`;
        if (state) state.settings.fc_sub_db = v;
        renderEqGraph();
        queueLiveSettings({ fc_sub_db: v }, 50);
      });
    }
    if ($("eq-fc-center")) {
      $("eq-fc-center").addEventListener("input", (e) => {
        const v = Number(e.target.value);
        $("eq-fc-center-val").textContent = `${v >= 0 ? "+" : ""}${v.toFixed(1)} dB`;
        if (state) state.settings.fc_center_db = v;
        renderEqGraph();
        queueLiveSettings({ fc_center_db: v }, 50);
      });
    }
    if ($("eq-fc-xover")) {
      $("eq-fc-xover").addEventListener("input", (e) => {
        const hz = Number(e.target.value);
        $("eq-fc-xover-val").textContent = `${hz} Hz`;
        if ($("eq-boom-badge")) $("eq-boom-badge").textContent = `LR4 · ${hz} Hz`;
        if ($("fc-crossover")) {
          $("fc-crossover").value = hz;
          $("fc-crossover-val").textContent = `${hz} Hz`;
        }
        if (state) {
          state.settings.fc_crossover_hz = hz;
          if (state.settings.eq?.active_mode === "boom" && eqDraft) {
            eqDraft.hpf_hz = hz;
            $("eq-hpf-hz").value = hz;
            $("eq-hpf-hz-val").textContent = `${hz} Hz`;
          }
        }
        renderEqGraph();
        queueLiveSettings({ fc_crossover_hz: hz }, 50);
      });
    }

    $("lipsync").addEventListener("input", (e) => updateSyncViz(Number(e.target.value)));
    $("lipsync").addEventListener("change", (e) => {
      const ms = Number(e.target.value);
      saveSettings({ lipsync_offset_ms: ms }, `Lip-sync: ${ms} ms`);
    });
    document.querySelectorAll("[data-sync-nudge]").forEach((btn) => {
      btn.addEventListener("click", () => {
        const cur = Number($("lipsync").value);
        const next = Math.max(-300, Math.min(300, cur + Number(btn.dataset.syncNudge)));
        $("lipsync").value = next;
        updateSyncViz(next);
        saveSettings({ lipsync_offset_ms: next }, `Lip-sync: ${next} ms`);
      });
    });

    document.querySelectorAll("[data-upmix]").forEach((btn) => {
      btn.addEventListener("click", () => saveSettings({ upmix_mode: btn.dataset.upmix }, `Upmix: ${btn.textContent}`));
    });
    $("upmix-rear-delay").addEventListener("input", (e) => {
      const ms = Number(e.target.value);
      $("upmix-rear-delay-val").textContent = `${ms} ms`;
      if (state?.settings) state.settings.upmix_rear_delay_ms = ms;
      queueLiveSettings({ upmix_rear_delay_ms: ms }, 50);
    });

    $("apply-delays-btn").addEventListener("click", () => {
      const speakers = {};
      CHANNELS.forEach((ch) => {
        speakers[ch] = { delay_ms: 0 };
        const el = $(`delay-${ch}`);
        if (el) {
          el.value = 0;
          $(`delay-val-${ch}`).textContent = "0 ms";
        }
      });
      saveSettings({ speakers }, "All delays reset to 0 ms");
    });

    if ($("auto-sync-btn")) {
      $("auto-sync-btn").addEventListener("click", runPhoneMicAutoSync);
    }
    if ($("sync-clicks-stop-btn")) {
      $("sync-clicks-stop-btn").addEventListener("click", () => {
        api("/api/action", { method: "POST", body: JSON.stringify({ action: "sync_clicks_stop" }) })
          .then(() => showToast("Sync clicks stopped"))
          .catch((e) => showToast(`Error: ${e.message}`));
      });
    }
    document.querySelectorAll("[data-sync-click]").forEach((btn) => {
      btn.addEventListener("click", () => {
        const mode = btn.dataset.syncClick;
        api("/api/action", { method: "POST", body: JSON.stringify({ action: `sync_clicks:${mode}` }) })
          .then(() => showToast(`Clicks: ${btn.textContent} — drag delays live`))
          .catch((e) => showToast(`Error: ${e.message}`));
      });
    });

    $("airplay-name-form").addEventListener("submit", (e) => {
      e.preventDefault();
      const name = $("airplay-name-input").value.trim();
      if (name) saveSettings({ airplay_name: name }, `Renamed to ${name}`);
    });

    $("bt-show-all").addEventListener("change", () => {
      renderScanResults();
    });
    $("bt-scan-btn").addEventListener("click", async () => {
      const btn = $("bt-scan-btn");
      btn.disabled = true;
      btn.textContent = "Scanning...";
      $("pair-error").classList.add("hidden");
      $("bt-scan-results").innerHTML = `<p class="help-text">Scanning for nearby Bluetooth devices (8 s)...</p>`;
      try {
        const res = await api("/api/bluetooth/scan", { method: "POST", body: JSON.stringify({ duration: 8 }) });
        lastScanDevices = res.devices || [];
        renderScanResults();
      } catch (err) {
        $("pair-error").textContent = err.message;
        $("pair-error").classList.remove("hidden");
      } finally {
        btn.disabled = false;
        btn.textContent = "Scan (8 s)";
      }
    });

    document.querySelectorAll("[data-fc-mode]").forEach((btn) => {
      btn.addEventListener("click", () => {
        saveSettings({ fc_mode: btn.dataset.fcMode }, `Center / Sub: ${btn.textContent}`);
      });
    });
    if ($("fc-crossover")) {
      $("fc-crossover").addEventListener("input", (e) => {
        const hz = Number(e.target.value);
        $("fc-crossover-val").textContent = `${hz} Hz`;
        if ($("eq-fc-xover")) {
          $("eq-fc-xover").value = hz;
          $("eq-fc-xover-val").textContent = `${hz} Hz`;
        }
        if ($("eq-boom-badge")) $("eq-boom-badge").textContent = `LR4 · ${hz} Hz`;
        if (state?.settings) {
          state.settings.fc_crossover_hz = hz;
          if (state.settings.eq?.active_mode === "boom" && eqDraft) {
            eqDraft.hpf_hz = hz;
            $("eq-hpf-hz").value = hz;
            $("eq-hpf-hz-val").textContent = `${hz} Hz`;
          }
        }
        renderEqGraph();
        queueLiveSettings({ fc_crossover_hz: hz }, 50);
      });
    }
    if ($("fc-trim")) {
      $("fc-trim").addEventListener("input", (e) => {
        const val = Number(e.target.value);
        $("fc-trim-val").textContent = `${val >= 0 ? "+" : ""}${val.toFixed(1)} dB`;
        if (state?.speakers?.FC) state.speakers.FC.trim_db = val;
        if (state?.settings?.speakers?.FC) state.settings.speakers.FC.trim_db = val;
        renderRoomViz();
        queueLiveSettings({ speakers: { FC: { trim_db: val } } }, 50);
      });
    }

    $("demo-toggle-btn").addEventListener("click", async () => {
      const btn = $("demo-toggle-btn");
      const wantStop = Boolean(demoState.running);
      btn.disabled = true;
      try {
        const res = await api("/api/action", {
          method: "POST",
          body: JSON.stringify({ action: wantStop ? "demo_stop" : "demo_start" }),
        });
        demoState = res.demo || { running: !wantStop, elapsed_s: 0, duration_s: 85, segment: "Corner chimes" };
        renderDemo();
        syncDemoTicker();
        showToast(wantStop ? "Sound test stopped" : "Playing surround test (1:25)");
      } catch (err) {
        showToast(`Failed: ${err.message}`);
      } finally {
        btn.disabled = false;
      }
    });

    // Power button, standby banner & power bottom sheet
    if ($("power-btn")) $("power-btn").addEventListener("click", () => openPowerSheet(true));
    if ($("standby-more-btn")) $("standby-more-btn").addEventListener("click", () => openPowerSheet(true));
    if ($("power-sheet-close")) $("power-sheet-close").addEventListener("click", () => openPowerSheet(false));
    if ($("power-sheet")) {
      $("power-sheet").addEventListener("click", (e) => {
        if (e.target === $("power-sheet")) openPowerSheet(false);
      });
    }
    if ($("sheet-standby-btn")) $("sheet-standby-btn").addEventListener("click", () => triggerPower("standby"));
    if ($("sheet-wake-btn")) $("sheet-wake-btn").addEventListener("click", () => triggerPower("on"));
    if ($("standby-wake-btn")) $("standby-wake-btn").addEventListener("click", () => triggerPower("on"));
    if ($("sys-standby-btn")) {
      $("sys-standby-btn").addEventListener("click", () => {
        triggerPower((powerState.state === "standby" || powerState.state === "idle_sleep") ? "on" : "standby");
      });
    }
    document.querySelectorAll("[data-idle-min]").forEach((btn) => {
      btn.addEventListener("click", () => {
        const mins = Number(btn.dataset.idleMin);
        document.querySelectorAll("[data-idle-min]").forEach((b) => b.classList.toggle("active", b === btn));
        if ($("idle-disconnect-label")) $("idle-disconnect-label").textContent = mins > 0 ? `${mins} min silence` : "Disabled";
        saveSettings({ idle_disconnect_min: mins }, mins > 0 ? `Auto-disconnect: ${mins} min` : "Auto-disconnect off");
      });
    });
    if ($("sheet-reboot-btn")) {
      $("sheet-reboot-btn").addEventListener("click", (e) => {
        twoTapConfirm(e.currentTarget, "Tap again to Restart Pi", () => triggerPower("reboot"));
      });
    }
    if ($("sheet-shutdown-btn")) {
      $("sheet-shutdown-btn").addEventListener("click", (e) => {
        twoTapConfirm(e.currentTarget, "Tap again to Shut Down Pi", () => triggerPower("shutdown"));
      });
    }

    // Track touch/pointer drags on all range inputs so iOS Safari never snaps sliders mid-drag (M5)
    document.querySelectorAll('input[type="range"]').forEach(trackControlDrag);

    document.querySelectorAll("[data-action]").forEach((btn) => {
      btn.addEventListener("click", async () => {
        const action = btn.dataset.action;
        if (action === "reboot") {
          twoTapConfirm(btn, "Tap again to Restart Pi", () => triggerPower("reboot"));
          return;
        }
        if (action === "shutdown") {
          twoTapConfirm(btn, "Tap again to Shut Down Pi", () => triggerPower("shutdown"));
          return;
        }
        btn.disabled = true;
        try {
          await api("/api/action", { method: "POST", body: JSON.stringify({ action }) });
          const labels = {
            reconnect: "Reconnecting speakers...",
            restart_audio: "Audio restarted",
            test_sweep: "Played speaker chime sweep",
          };
          showToast(labels[action] || "Done");
          setTimeout(refresh, 1500);
        } catch (err) {
          showToast(`Failed: ${err.message}`);
        } finally {
          btn.disabled = false;
        }
      });
    });
  }

  async function boot() {
    bindEvents();
    try {
      const auth = await api("/api/auth/state");
      if (auth.pin_required && !auth.authenticated) {
        showPinGate(true);
      } else {
        await refresh();
      }
    } catch (err) {
      $("host-meta").textContent = `Offline (${err.message})`;
    }
    setInterval(() => {
      if (document.visibilityState !== "hidden" && $("pin-gate").classList.contains("hidden")) {
        refresh();
      }
    }, 5000);
    document.addEventListener("visibilitychange", () => {
      if (document.visibilityState === "visible" && $("pin-gate").classList.contains("hidden")) {
        refresh();
      }
    });
  }

  boot();
})();
