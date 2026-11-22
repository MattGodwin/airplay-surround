(() => {
  const CHANNELS = ["FL", "FR", "RL", "RR"];
  const CHANNEL_LABELS = {
    FL: "Front Left",
    FR: "Front Right",
    RL: "Rear Left",
    RR: "Rear Right",
  };
  const SPEAKER_COORDS = {
    FL: { x: 60, y: 74, group: "front", angle: 42 },
    FR: { x: 300, y: 74, group: "front", angle: 138 },
    RL: { x: 60, y: 234, group: "rear", angle: -42 },
    RR: { x: 300, y: 234, group: "rear", angle: -138 },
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
    toastTimer = setTimeout(() => el.classList.add("hidden"), 2800);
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

  /* ==================== ROOM GEOMETRY & SVG VISUALIZER ==================== */
  function computeSpeakerDistance(ch, room) {
    const w = room?.width_m || 3.6;
    const l = room?.length_m || 4.2;
    const seatY = ((room?.seat_depth_pct || 58) / 100) * l;
    const seatX = w / 2;
    const pos = {
      FL: [0.35, 0.45],
      FR: [w - 0.35, 0.45],
      RL: [0.35, l - 0.45],
      RR: [w - 0.35, l - 0.45],
    }[ch];
    const distM = Math.hypot(pos[0] - seatX, pos[1] - seatY);
    const tofMs = (distM / 0.343); // speed of sound 343 m/s -> 0.343 m/ms
    return { distM, tofMs };
  }

  function renderRoomViz() {
    if (!state) return;
    const s = state.settings;
    const speakers = state.speakers || {};
    const room = s.room || { width_m: 3.6, length_m: 4.2, seat_depth_pct: 58 };

    // Position sofa vertically according to seat_depth_pct (y range: 112..238)
    const seatSvgY = 70 + ((room.seat_depth_pct - 25) / 60) * 140;
    const sofaOffset = seatSvgY - 175;
    $("svg-sweetspot").setAttribute("transform", `translate(0, ${sofaOffset.toFixed(1)})`);

    // Shift balance halo toward front or rear based on rear_gain_db (-12..+6 dB)
    const rearDb = Number(s.rear_gain_db || 0);
    const haloShiftY = Math.max(-24, Math.min(24, rearDb * 2.2));
    $("svg-balance-halo").setAttribute("cy", (175 + haloShiftY).toFixed(1));
    $("svg-balance-halo").setAttribute("r", (s.master_muted ? 22 : 34 + (s.master_volume / 100) * 24).toFixed(1));

    $("svg-dim-w").textContent = `${room.width_m.toFixed(1)} m`;
    $("svg-dim-l").textContent = `${room.length_m.toFixed(1)} m`;
    $("room-dim-summary").textContent = `${room.width_m.toFixed(1)} × ${room.length_m.toFixed(1)} m`;

    const conesG = $("svg-cones");
    const raysG = $("svg-rays");
    const spkG = $("svg-speakers");
    conesG.innerHTML = "";
    raysG.innerHTML = "";
    spkG.innerHTML = "";

    const masterFactor = s.master_muted ? 0 : Math.max(0.15, s.master_volume / 100);

    CHANNELS.forEach((ch) => {
      const c = SPEAKER_COORDS[ch];
      const sp = speakers[ch] || {};
      const trim = Number(sp.trim_db || 0);
      const delay = Number(sp.delay_ms || 0);
      const isRear = c.group === "rear";
      const effDb = trim + (isRear ? rearDb : 0);
      const gainScale = Math.max(0.25, Math.min(1.45, Math.pow(10, effDb / 24)));
      const radius = (sp.connected ? 62 : 24) * masterFactor * gainScale;

      // Acoustic ray to listening seat
      const ray = elSvg("line", {
        x1: c.x,
        y1: c.y,
        x2: 180,
        y2: seatSvgY.toFixed(1),
        class: ch === selectedSpeaker ? "selected" : "",
      });
      raysG.appendChild(ray);

      // Animated dispersion halo when connected
      if (sp.connected && !s.master_muted) {
        const halo = elSvg("circle", {
          cx: c.x,
          cy: c.y,
          r: Math.max(24, radius).toFixed(1),
          fill: isRear ? "url(#wave-rear)" : "url(#wave-front)",
        });
        conesG.appendChild(halo);

        const ring = elSvg("circle", {
          cx: c.x,
          cy: c.y,
          r: (Math.max(20, radius * 0.65)).toFixed(1),
          class: "svg-spk-ring",
          stroke: isRear ? "#38bdf8" : "#f59e0b",
          "stroke-dasharray": "4 4",
        });
        conesG.appendChild(ring);
      }

      // Speaker KALLSUP cube node
      const grp = elSvg("g", {
        class: `svg-spk-group ${c.group} ${sp.connected ? "connected" : ""} ${ch === selectedSpeaker ? "selected" : ""}`,
        transform: `translate(${c.x}, ${c.y})`,
      });
      grp.appendChild(elSvg("rect", { x: -20, y: -20, width: 40, height: 40, rx: 10, class: "svg-spk-cube" }));
      grp.appendChild(elSvg("text", { x: 0, y: -1, "text-anchor": "middle", class: "svg-spk-label" }, ch));
      const trimTxt = `${trim >= 0 ? "+" : ""}${trim.toFixed(1)}dB`;
      grp.appendChild(elSvg("text", { x: 0, y: 12, "text-anchor": "middle", class: "svg-spk-meta" }, trimTxt));

      // Status dot & delay/battery badge outside cube
      const dotColor = sp.connected ? "#34d399" : (sp.configured ? "#f87171" : "#64748b");
      grp.appendChild(elSvg("circle", { cx: 14, cy: -14, r: 3.5, fill: dotColor }));

      const badgeY = isRear ? 35 : -30;
      const infoParts = [];
      if (delay > 0) infoParts.push(`+${delay}ms`);
      if (sp.battery != null) infoParts.push(`${sp.battery}%`);
      if (infoParts.length === 0) infoParts.push(sp.connected ? "LIVE" : (sp.configured ? "OFF" : "PAIR"));
      const badgeTxt = infoParts.join(" · ");
      const pillW = Math.max(36, badgeTxt.length * 5.6 + 10);
      grp.appendChild(elSvg("rect", {
        x: (-pillW / 2).toFixed(1),
        y: (badgeY - 9.5).toFixed(1),
        width: pillW.toFixed(1),
        height: 13,
        rx: 6.5,
        fill: "#0b101b",
        "fill-opacity": "0.92",
        stroke: "rgba(148,163,184,0.22)",
        "stroke-width": "0.8",
      }));
      grp.appendChild(elSvg("text", { x: 0, y: badgeY, "text-anchor": "middle", class: "svg-spk-meta" }, badgeTxt));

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

    const chBadge = $("insp-ch");
    chBadge.textContent = ch;
    chBadge.classList.toggle("rear", ch === "RL" || ch === "RR");
    $("insp-name").textContent = CHANNEL_LABELS[ch];
    $("insp-dist").textContent = `${distM.toFixed(2)} m · ${tofMs.toFixed(1)} ms air${sp.connected ? " · Connected" : (sp.configured ? " · Offline" : " · Unpaired")}`;

    $("insp-beep-btn").disabled = !sp.connected;
    $("insp-pair-btn").textContent = sp.configured ? "Replace" : "Pair";

    if (document.activeElement !== $("insp-trim")) {
      $("insp-trim").value = sp.trim_db;
      $("insp-trim-val").textContent = `${sp.trim_db >= 0 ? "+" : ""}${Number(sp.trim_db).toFixed(1)} dB`;
    }
    if (document.activeElement !== $("insp-delay")) {
      $("insp-delay").value = sp.delay_ms;
      $("insp-delay-val").textContent = `${sp.delay_ms} ms`;
    }
  }

  /* ==================== EXACT DIGITAL BIQUAD EQ CURVE (BODE PLOT) ==================== */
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
    const cosW = Math.cos(w);
    const cos2W = Math.cos(2 * w);
    const sinW = Math.sin(w);
    const sin2W = Math.sin(2 * w);

    const numRe = b0 + b1 * cosW + b2 * cos2W;
    const numIm = -(b1 * sinW + b2 * sin2W);
    const denRe = a0 + a1 * cosW + a2 * cos2W;
    const denIm = -(a1 * sinW + a2 * sin2W);
    const magSq = (numRe * numRe + numIm * numIm) / Math.max(1e-18, denRe * denRe + denIm * denIm);
    return 10 * Math.log10(Math.max(1e-12, magSq));
  }

  function kallsupRawAcousticsDb(f) {
    // Representative 1.8" 70mm cube acoustic curve (steep sub-bass roll-off <150Hz + bright 3.2kHz peak)
    const bassRoll = biquadMagDb("highpass", 155, 0.65, 0, f);
    const brightPeak = biquadMagDb("peaking", 3100, 1.3, 3.6, f);
    const topRoll = f > 12000 ? -6 * Math.log2(f / 12000) : 0;
    return Math.max(-18, bassRoll + brightPeak + topRoll);
  }

  function renderEqGraph() {
    if (!eqDraft || !state) return;
    const bands = state.eq_bands || [];
    const W = 360, H = 165;
    const padL = 28, padR = 12, padT = 14, padB = 22;
    const plotW = W - padL - padR;
    const plotH = H - padT - padB;
    const fMin = 20, fMax = 20000;
    const dbMin = -15, dbMax = 15;

    const xForFreq = (f) => padL + (Math.log10(f / fMin) / Math.log10(fMax / fMin)) * plotW;
    const yForDb = (db) => {
      const clamped = Math.max(dbMin, Math.min(dbMax, db));
      return padT + ((dbMax - clamped) / (dbMax - dbMin)) * plotH;
    };

    const gridG = $("eq-grid");
    gridG.innerHTML = "";
    [50, 100, 200, 500, 1000, 2000, 5000, 10000].forEach((f) => {
      const x = xForFreq(f);
      gridG.appendChild(elSvg("line", { x1: x, y1: padT, x2: x, y2: padT + plotH, class: "eq-grid-line" }));
      const lbl = f >= 1000 ? `${f / 1000}k` : `${f}`;
      gridG.appendChild(elSvg("text", { x, y: H - 6, "text-anchor": "middle", class: "eq-grid-text" }, lbl));
    });
    [-12, -6, 0, 6, 12].forEach((db) => {
      const y = yForDb(db);
      gridG.appendChild(elSvg("line", {
        x1: padL,
        y1: y,
        x2: padL + plotW,
        y2: y,
        class: db === 0 ? "eq-grid-zero" : "eq-grid-line",
      }));
      gridG.appendChild(elSvg("text", { x: padL - 4, y: y + 3, "text-anchor": "end", class: "eq-grid-text" }, `${db > 0 ? "+" : ""}${db}`));
    });

    const pts = [];
    const ghostPts = [];
    const steps = 130;
    for (let i = 0; i <= steps; i++) {
      const f = fMin * Math.pow(fMax / fMin, i / steps);
      let db = 0;
      if (eqDraft.enabled) {
        db += Number(eqDraft.preamp_db || 0);
        if (eqDraft.hpf_enabled) {
          db += biquadMagDb("highpass", eqDraft.hpf_hz, 0.707, 0, f);
        }
        bands.forEach((b) => {
          const g = Number(eqDraft.bands[b.key] || 0);
          if (Math.abs(g) > 0.01) {
            db += biquadMagDb(b.type, b.freq, b.q, g, f);
          }
        });
      }
      pts.push([xForFreq(f), yForDb(db)]);
      ghostPts.push([xForFreq(f), yForDb(kallsupRawAcousticsDb(f))]);
    }

    const dCurve = pts.map(([x, y], idx) => `${idx === 0 ? "M" : "L"}${x.toFixed(1)},${y.toFixed(1)}`).join(" ");
    const zeroY = yForDb(0).toFixed(1);
    const dArea = `${dCurve} L${pts[pts.length - 1][0].toFixed(1)},${zeroY} L${pts[0][0].toFixed(1)},${zeroY} Z`;
    $("eq-curve-path").setAttribute("d", dCurve);
    $("eq-area-path").setAttribute("d", dArea);

    const showGhost = $("eq-show-ghost").checked;
    $("eq-kallsup-ghost").setAttribute("d", showGhost ? ghostPts.map(([x, y], idx) => `${idx === 0 ? "M" : "L"}${x.toFixed(1)},${y.toFixed(1)}`).join(" ") : "");

    // HPF vertical line
    const hpfLine = $("eq-hpf-line");
    if (eqDraft.enabled && eqDraft.hpf_enabled) {
      const hx = xForFreq(eqDraft.hpf_hz).toFixed(1);
      hpfLine.setAttribute("x1", hx);
      hpfLine.setAttribute("x2", hx);
      hpfLine.setAttribute("y1", padT);
      hpfLine.setAttribute("y2", padT + plotH);
      hpfLine.style.opacity = "0.85";
    } else {
      hpfLine.style.opacity = "0";
    }

    // Band handle dots
    const handlesG = $("eq-handles");
    handlesG.innerHTML = "";
    if (eqDraft.enabled) {
      bands.forEach((b) => {
        const g = Number(eqDraft.bands[b.key] || 0) + Number(eqDraft.preamp_db || 0);
        handlesG.appendChild(elSvg("circle", {
          cx: xForFreq(b.freq).toFixed(1),
          cy: yForDb(g).toFixed(1),
          r: 4,
          class: "eq-handle",
        }));
      });
    }
  }

  function renderEqControls() {
    if (!eqDraft || !state) return;
    $("eq-enabled").checked = Boolean(eqDraft.enabled);
    $("eq-hpf-enabled").checked = Boolean(eqDraft.hpf_enabled);
    $("eq-hpf-hz").value = eqDraft.hpf_hz;
    $("eq-hpf-hz-val").textContent = `${eqDraft.hpf_hz} Hz`;
    $("eq-preamp").value = eqDraft.preamp_db;
    $("eq-preamp-val").textContent = `${Number(eqDraft.preamp_db).toFixed(1)} dB`;
    $("eq-dirty-badge").textContent = eqDirty ? "Unsaved EQ edits — tap Apply EQ" : "Synced with PipeWire";
    $("eq-dirty-badge").style.color = eqDirty ? "#f59e0b" : "";

    const presets = state.eq_presets || {};
    const grid = $("eq-presets-grid");
    grid.innerHTML = "";
    Object.entries(presets).forEach(([key, p]) => {
      const card = document.createElement("button");
      card.type = "button";
      card.className = `preset-card ${eqDraft.preset === key ? "active" : ""}`;
      card.innerHTML = `
        <div class="preset-card-title">${p.name}</div>
        <span class="preset-card-tag">${p.tag}</span>
      `;
      card.addEventListener("click", () => {
        eqDraft = {
          enabled: key === "flat" ? true : true,
          preset: key,
          hpf_enabled: p.hpf_enabled,
          hpf_hz: p.hpf_hz,
          preamp_db: p.preamp_db,
          bands: { ...p.bands },
        };
        eqDirty = false;
        renderEqControls();
        renderEqGraph();
        saveSettings({ eq: { preset: key, enabled: true } }, `EQ Profile: ${p.name}`);
      });
      grid.appendChild(card);
    });

    const curPreset = presets[eqDraft.preset];
    $("eq-preset-name").textContent = curPreset ? curPreset.name : "Custom";
    $("eq-preset-desc").textContent = curPreset
      ? curPreset.description
      : "Custom 5-band parametric curve — tap Apply EQ to load into PipeWire.";

    const bands = state.eq_bands || [];
    if (!eqBandsInitialized) {
      const root = $("eq-bands-list");
      root.innerHTML = "";
      bands.forEach((b) => {
        const row = document.createElement("div");
        row.className = "eq-band-row";
        row.innerHTML = `
          <div class="label-row compact">
            <span><strong>${b.short}</strong> · ${b.label}</span>
            <output id="eq-bval-${b.key}" class="mono">0.0 dB</output>
          </div>
          <input id="eq-band-${b.key}" type="range" min="-12" max="12" step="0.5" value="0" />
        `;
        root.appendChild(row);
        const inp = $(`eq-band-${b.key}`);
        inp.addEventListener("input", () => {
          const v = Number(inp.value);
          eqDraft.bands[b.key] = v;
          eqDraft.preset = "custom";
          eqDirty = true;
          $(`eq-bval-${b.key}`).textContent = `${v >= 0 ? "+" : ""}${v.toFixed(1)} dB`;
          $("eq-preset-name").textContent = "Custom";
          $("eq-dirty-badge").textContent = "Unsaved EQ edits — tap Apply EQ";
          $("eq-dirty-badge").style.color = "#f59e0b";
          renderEqGraph();
        });
      });
      eqBandsInitialized = true;
    }

    bands.forEach((b) => {
      const v = Number(eqDraft.bands[b.key] || 0);
      const inp = $(`eq-band-${b.key}`);
      if (inp && document.activeElement !== inp) inp.value = v;
      const out = $(`eq-bval-${b.key}`);
      if (out) out.textContent = `${v >= 0 ? "+" : ""}${v.toFixed(1)} dB`;
    });

    renderEqGraph();
  }

  /* ==================== SPEAKERS, SYNC & ENGINE ==================== */
  function renderSpeakersGrid(speakers) {
    const grid = $("speaker-grid");
    let connectedCount = 0;
    grid.innerHTML = "";

    CHANNELS.forEach((ch) => {
      const sp = speakers[ch] || {};
      if (sp.connected) connectedCount++;
      const tile = document.createElement("div");
      tile.className = `spk-tile ${sp.connected ? "connected" : ""}`;
      const badge = !sp.configured ? "Not paired" : sp.connected ? "Connected" : "Offline";
      const extra = sp.battery != null ? ` · ${sp.battery}%` : "";
      tile.innerHTML = `
        <div class="spk-top">
          <span class="spk-name">${ch}</span>
          <span class="spk-badge">${badge}</span>
        </div>
        <div class="spk-meta">${CHANNEL_LABELS[ch]}${extra}</div>
        <div class="spk-actions">
          <button type="button" class="spk-mini-btn" data-identify="${ch}" ${sp.connected ? "" : "disabled"}>Beep</button>
          <button type="button" class="spk-mini-btn" data-open-pair="${ch}">${sp.configured ? "Replace" : "Pair"}</button>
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

    $("speaker-count").textContent = `${connectedCount}/4`;
  }

  async function beepChannel(ch, btn) {
    if (btn) btn.disabled = true;
    try {
      await api("/api/bluetooth/identify", {
        method: "POST",
        body: JSON.stringify({ channel: ch }),
      });
      showToast(`Beeping ${ch} (${CHANNEL_LABELS[ch]})...`);
    } catch (err) {
      showToast(`Beep failed: ${err.message}`);
    } finally {
      if (btn) btn.disabled = false;
    }
  }

  function updateSyncViz(ms) {
    $("lipsync-val").textContent = `${ms > 0 ? "+" : ""}${ms} ms`;
    const pct = (ms / 300) * 50; // -50%..+50%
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
      row.className = "tune-row";
      row.innerHTML = `
        <div class="tune-head">${ch} · ${CHANNEL_LABELS[ch]}</div>
        <div class="tune-sliders">
          <div class="tune-field">
            <label for="trim-${ch}">
              <span>Trim</span>
              <output id="trim-val-${ch}" class="mono">${Number(sp.trim_db).toFixed(1)} dB</output>
            </label>
            <input id="trim-${ch}" type="range" min="-12" max="6" step="0.5" value="${sp.trim_db}" />
          </div>
          <div class="tune-field">
            <label for="delay-${ch}">
              <span>Delay</span>
              <output id="delay-val-${ch}" class="mono">${sp.delay_ms} ms</output>
            </label>
            <input id="delay-${ch}" type="range" min="0" max="150" step="1" value="${sp.delay_ms}" />
          </div>
        </div>
      `;
      root.appendChild(row);

      const trimInput = $(`trim-${ch}`);
      trimInput.addEventListener("input", () => {
        const val = Number(trimInput.value);
        $(`trim-val-${ch}`).textContent = `${val >= 0 ? "+" : ""}${val.toFixed(1)} dB`;
        if (state?.speakers?.[ch]) state.speakers[ch].trim_db = val;
        renderRoomViz();
        debounce(`trim-${ch}`, () => saveSettings({ speakers: { [ch]: { trim_db: val } } }), 180);
      });

      const delayInput = $(`delay-${ch}`);
      delayInput.addEventListener("input", () => {
        $(`delay-val-${ch}`).textContent = `${delayInput.value} ms`;
      });
    });
    tuningInitialized = true;
  }

  function setPairSlot(ch) {
    selectedPairSlot = ch;
    document.querySelectorAll("#pair-slot-picker .seg-btn").forEach((b) => {
      b.classList.toggle("active", b.dataset.slot === ch);
    });
    const unpairBtn = $("bt-unpair-btn");
    const sp = state?.speakers?.[ch];
    if (unpairBtn) {
      unpairBtn.textContent = `Forget ${ch}`;
      unpairBtn.classList.toggle("hidden", !(sp && sp.configured));
    }
  }

  function renderScanResults() {
    const root = $("bt-scan-results");
    const showAll = $("bt-show-all").checked;
    const filtered = showAll ? lastScanDevices : lastScanDevices.filter((d) => d.is_kallsup);
    if (filtered.length === 0) {
      root.innerHTML = `<p class="muted small">${
        lastScanDevices.length > 0
          ? "No KALLSUP devices seen. Tick 'Show all Bluetooth' or re-scan while LED breathes white."
          : "No Bluetooth devices found. Put speaker in pairing mode and tap Scan."
      }</p>`;
      return;
    }

    root.innerHTML = "";
    filtered.forEach((dev) => {
      const row = document.createElement("div");
      row.className = `bt-item ${dev.is_kallsup ? "kallsup" : ""}`;
      const assignedTag = dev.assigned_channel ? ` · Currently ${dev.assigned_channel}` : "";
      row.innerHTML = `
        <div class="bt-info">
          <div class="bt-name">${dev.name}${assignedTag}</div>
          <div class="bt-mac">${dev.mac}</div>
        </div>
        <button type="button" class="btn primary small">Pair ${selectedPairSlot}</button>
      `;
      const pairBtn = row.querySelector("button");
      pairBtn.addEventListener("click", async () => {
        pairBtn.disabled = true;
        pairBtn.textContent = "Pairing...";
        try {
          await api("/api/bluetooth/pair", {
            method: "POST",
            body: JSON.stringify({ channel: selectedPairSlot, mac: dev.mac }),
          });
          showToast(`Paired ${selectedPairSlot} — listen for chime!`);
          const nextUnpaired = CHANNELS.find((c) => c !== selectedPairSlot && !(state?.speakers?.[c]?.configured));
          if (nextUnpaired) setPairSlot(nextUnpaired);
          await refresh();
          renderScanResults();
        } catch (err) {
          showToast(`Pairing failed: ${err.message}`);
          pairBtn.disabled = false;
          pairBtn.textContent = `Pair ${selectedPairSlot}`;
        }
      });
      root.appendChild(row);
    });
  }

  function renderStatus(data) {
    state = data;
    const s = data.settings;

    $("airplay-title").textContent = s.airplay_name || "Surround Speakers";
    $("host-meta").textContent = `${data.hostname}.local · ${s.upmix_mode.toUpperCase()} · ${s.eq.enabled ? "EQ Active" : "EQ Bypass"}`;
    $("active-eq-badge").textContent = s.eq.enabled ? (data.eq_presets?.[s.eq.preset]?.name || "Custom EQ") : "EQ Bypass";

    const pill = $("airplay-pill");
    const playing = Boolean(data.airplay && data.airplay.playing);
    pill.classList.toggle("playing", playing);
    $("airplay-state").textContent = playing ? "AirPlay Live" : "Idle";

    // Volume & Mute
    if (document.activeElement !== $("master-volume")) {
      $("master-volume").value = s.master_volume;
      $("master-volume-val").textContent = s.master_muted ? "MUTED" : `${s.master_volume}%`;
      const dbEst = s.master_volume <= 0 ? "-∞" : (20 * Math.log10(s.master_volume / 100)).toFixed(1);
      $("master-db-val").textContent = `${dbEst} dB`;
    }
    $("mute-btn").textContent = s.master_muted ? "Unmute" : "Mute";
    $("mute-btn").classList.toggle("danger", Boolean(s.master_muted));

    // Rear Balance
    document.querySelectorAll("[data-rear]").forEach((btn) => {
      btn.classList.toggle("active", btn.dataset.rear === s.rear_preset);
    });
    if (document.activeElement !== $("rear-gain-slider")) {
      $("rear-gain-slider").value = s.rear_gain_db;
      $("rear-gain-val").textContent = `${s.rear_gain_db >= 0 ? "+" : ""}${Number(s.rear_gain_db).toFixed(1)} dB`;
    }

    // Room dims
    if (s.room) {
      if (document.activeElement !== $("room-width")) {
        $("room-width").value = s.room.width_m;
        $("room-width-val").textContent = `${s.room.width_m.toFixed(1)} m`;
      }
      if (document.activeElement !== $("room-length")) {
        $("room-length").value = s.room.length_m;
        $("room-length-val").textContent = `${s.room.length_m.toFixed(1)} m`;
      }
      if (document.activeElement !== $("seat-depth")) {
        $("seat-depth").value = s.room.seat_depth_pct;
        $("seat-depth-val").textContent = `${s.room.seat_depth_pct}%`;
      }
    }

    // Sync & Upmix
    if (document.activeElement !== $("lipsync")) {
      $("lipsync").value = s.lipsync_offset_ms;
      updateSyncViz(s.lipsync_offset_ms);
    }
    document.querySelectorAll("[data-upmix]").forEach((b) => {
      b.classList.toggle("active", b.dataset.upmix === s.upmix_mode);
    });
    $("upmix-mode-label").textContent = s.upmix_mode === "psd" ? "PipeWire PSD" : "L−R Matrix";
    if (document.activeElement !== $("upmix-rear-delay")) {
      $("upmix-rear-delay").value = s.upmix_rear_delay_ms;
      $("upmix-rear-delay-val").textContent = `${s.upmix_rear_delay_ms} ms`;
    }

    if (document.activeElement !== $("airplay-name-input")) {
      $("airplay-name-input").value = s.airplay_name || "";
    }

    // Stability profiles
    const stabGrid = $("stability-grid");
    const profiles = data.stability_profiles || {};
    stabGrid.innerHTML = "";
    Object.entries(profiles).forEach(([key, prof]) => {
      const b = document.createElement("button");
      b.type = "button";
      b.className = `seg-btn ${s.stability_profile === key ? "active" : ""}`;
      b.textContent = prof.name;
      b.addEventListener("click", () => saveSettings({ stability_profile: key }, `Buffer profile: ${prof.name}`));
      stabGrid.appendChild(b);
    });
    $("stability-desc").textContent = profiles[s.stability_profile]?.description || "";

    // Signal chain strip
    $("sig-upmix").textContent = s.upmix_mode === "psd" ? "PSD Upmix" : "L−R Matrix";
    $("sig-eq").textContent = s.eq.enabled ? `EQ (${s.eq.hpf_enabled ? s.eq.hpf_hz + "Hz HPF" : "Full"})` : "EQ Bypass";

    // Sync EQ draft if user doesn't have unsaved edits
    if (!eqDirty) {
      eqDraft = {
        enabled: s.eq.enabled,
        preset: s.eq.preset,
        hpf_enabled: s.eq.hpf_enabled,
        hpf_hz: s.eq.hpf_hz,
        preamp_db: s.eq.preamp_db,
        bands: { ...s.eq.bands },
      };
      renderEqControls();
    }

    renderSpeakersGrid(data.speakers || {});
    renderRoomViz();
    renderInspector();
    setPairSlot(selectedPairSlot);

    if (!tuningInitialized) {
      initTuningRows(s.speakers || {});
    }
  }

  async function saveSettings(payload, toastText) {
    try {
      const res = await api("/api/settings", {
        method: "POST",
        body: JSON.stringify(payload),
      });
      if (toastText) showToast(toastText);
      if (res.apply_warning) showToast(`Saved (note: ${res.apply_warning})`);
      if (res.settings && state) {
        state.settings = res.settings;
        renderRoomViz();
        renderInspector();
      }
    } catch (err) {
      showToast(`Error: ${err.message}`);
    }
  }

  async function refresh() {
    try {
      const data = await api("/api/status");
      showPinGate(false);
      renderStatus(data);
    } catch (_) {
      // Handled by api()
    }
  }

  function bindEvents() {
    // Bottom Navigation
    document.querySelectorAll(".nav-btn").forEach((btn) => {
      btn.addEventListener("click", () => switchTab(btn.dataset.goTab));
    });

    // PIN Gate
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

    // Selected Speaker Inspector
    $("insp-beep-btn").addEventListener("click", () => beepChannel(selectedSpeaker, $("insp-beep-btn")));
    $("insp-pair-btn").addEventListener("click", () => {
      setPairSlot(selectedSpeaker);
      switchTab("system");
    });
    $("insp-trim").addEventListener("input", (e) => {
      const v = Number(e.target.value);
      $("insp-trim-val").textContent = `${v >= 0 ? "+" : ""}${v.toFixed(1)} dB`;
      if (state?.speakers?.[selectedSpeaker]) state.speakers[selectedSpeaker].trim_db = v;
      renderRoomViz();
      debounce(`insp-trim-${selectedSpeaker}`, () => saveSettings({ speakers: { [selectedSpeaker]: { trim_db: v } } }), 160);
    });
    $("insp-delay").addEventListener("input", (e) => {
      $("insp-delay-val").textContent = `${e.target.value} ms`;
    });
    $("insp-delay").addEventListener("change", (e) => {
      const ms = Number(e.target.value);
      if (state?.speakers?.[selectedSpeaker]) state.speakers[selectedSpeaker].delay_ms = ms;
      renderRoomViz();
      saveSettings({ speakers: { [selectedSpeaker]: { delay_ms: ms } } }, `${selectedSpeaker} delay: ${ms} ms`);
    });

    // Master Volume & Mute
    const setVol = (v) => {
      const clamped = Math.max(0, Math.min(100, Math.round(v)));
      $("master-volume").value = clamped;
      $("master-volume-val").textContent = `${clamped}%`;
      $("master-db-val").textContent = `${clamped <= 0 ? "-∞" : (20 * Math.log10(clamped / 100)).toFixed(1)} dB`;
      if (state) {
        state.settings.master_volume = clamped;
        state.settings.master_muted = false;
      }
      renderRoomViz();
      debounce("vol", () => saveSettings({ master_volume: clamped, master_muted: false }), 120);
    };
    $("master-volume").addEventListener("input", (e) => setVol(Number(e.target.value)));
    $("vol-down-btn").addEventListener("click", () => setVol(Number($("master-volume").value) - 5));
    $("vol-up-btn").addEventListener("click", () => setVol(Number($("master-volume").value) + 5));
    $("mute-btn").addEventListener("click", () => {
      const nextMuted = !(state?.settings?.master_muted);
      if (state) state.settings.master_muted = nextMuted;
      $("mute-btn").textContent = nextMuted ? "Unmute" : "Mute";
      $("mute-btn").classList.toggle("danger", nextMuted);
      $("master-volume-val").textContent = nextMuted ? "MUTED" : `${$("master-volume").value}%`;
      renderRoomViz();
      saveSettings({ master_muted: nextMuted }, nextMuted ? "Audio muted" : "Audio unmuted");
    });

    // Rear Surround Level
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
        saveSettings({ rear_preset: preset }, `Rear level: ${preset}`);
      });
    });

    $("rear-gain-slider").addEventListener("input", (e) => {
      const db = Number(e.target.value);
      $("rear-gain-val").textContent = `${db >= 0 ? "+" : ""}${db.toFixed(1)} dB`;
      if (state) state.settings.rear_gain_db = db;
      renderRoomViz();
      debounce("rear-db", () => saveSettings({ rear_gain_db: db }), 150);
    });

    // Room Geometry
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
      const tofs = {};
      CHANNELS.forEach((ch) => { tofs[ch] = computeSpeakerDistance(ch, state.settings.room).tofMs; });
      const maxTof = Math.max(...Object.values(tofs));
      const speakers = {};
      CHANNELS.forEach((ch) => {
        const d = Math.round(Math.max(0, maxTof - tofs[ch]));
        speakers[ch] = { delay_ms: d };
      });
      saveSettings({ speakers }, "Applied geometric air-distance delays");
    });

    // EQ Controls
    $("eq-enabled").addEventListener("change", () => {
      if (!eqDraft) return;
      eqDraft.enabled = $("eq-enabled").checked;
      renderEqGraph();
      saveSettings({ eq: { enabled: eqDraft.enabled } }, eqDraft.enabled ? "EQ Enabled" : "EQ Bypassed");
    });
    $("eq-show-ghost").addEventListener("change", renderEqGraph);
    $("eq-hpf-enabled").addEventListener("change", () => {
      if (!eqDraft) return;
      eqDraft.hpf_enabled = $("eq-hpf-enabled").checked;
      eqDraft.preset = "custom";
      eqDirty = true;
      renderEqControls();
    });
    $("eq-hpf-hz").addEventListener("input", (e) => {
      if (!eqDraft) return;
      eqDraft.hpf_hz = Number(e.target.value);
      eqDraft.preset = "custom";
      eqDirty = true;
      $("eq-hpf-hz-val").textContent = `${eqDraft.hpf_hz} Hz`;
      $("eq-dirty-badge").textContent = "Unsaved EQ edits — tap Apply EQ";
      $("eq-dirty-badge").style.color = "#f59e0b";
      renderEqGraph();
    });
    $("eq-preamp").addEventListener("input", (e) => {
      if (!eqDraft) return;
      eqDraft.preamp_db = Number(e.target.value);
      eqDirty = true;
      $("eq-preamp-val").textContent = `${eqDraft.preamp_db.toFixed(1)} dB`;
      $("eq-dirty-badge").textContent = "Unsaved EQ edits — tap Apply EQ";
      $("eq-dirty-badge").style.color = "#f59e0b";
      renderEqGraph();
    });
    $("eq-auto-preamp-btn").addEventListener("click", () => {
      if (!eqDraft) return;
      const maxBoost = Math.max(0, ...Object.values(eqDraft.bands).map(Number));
      eqDraft.preamp_db = Math.max(-12, Math.min(0, -Math.ceil(maxBoost * 2) / 2));
      eqDirty = true;
      renderEqControls();
      showToast(`Auto headroom set to ${eqDraft.preamp_db.toFixed(1)} dB`);
    });
    $("eq-reset-bands-btn").addEventListener("click", () => {
      if (!eqDraft) return;
      Object.keys(eqDraft.bands).forEach((k) => { eqDraft.bands[k] = 0.0; });
      eqDraft.preamp_db = 0.0;
      eqDraft.preset = "custom";
      eqDirty = true;
      renderEqControls();
    });
    $("eq-apply-btn").addEventListener("click", async () => {
      if (!eqDraft) return;
      await saveSettings({ eq: eqDraft }, "EQ applied to PipeWire");
      eqDirty = false;
      renderEqControls();
    });

    // Lip-Sync & Upmix
    $("lipsync").addEventListener("input", (e) => updateSyncViz(Number(e.target.value)));
    $("lipsync").addEventListener("change", (e) => {
      const ms = Number(e.target.value);
      saveSettings({ lipsync_offset_ms: ms }, `Lip-sync set to ${ms} ms`);
    });
    document.querySelectorAll("[data-sync-nudge]").forEach((btn) => {
      btn.addEventListener("click", () => {
        const cur = Number($("lipsync").value);
        const next = Math.max(-300, Math.min(300, cur + Number(btn.dataset.syncNudge)));
        $("lipsync").value = next;
        updateSyncViz(next);
        saveSettings({ lipsync_offset_ms: next }, `Lip-sync set to ${next} ms`);
      });
    });

    document.querySelectorAll("[data-upmix]").forEach((btn) => {
      btn.addEventListener("click", () => {
        const mode = btn.dataset.upmix;
        saveSettings({ upmix_mode: mode }, `Upmix: ${mode === "psd" ? "PipeWire PSD" : "L−R Matrix"}`);
      });
    });

    $("upmix-rear-delay").addEventListener("input", (e) => {
      $("upmix-rear-delay-val").textContent = `${e.target.value} ms`;
    });
    $("upmix-rear-delay").addEventListener("change", (e) => {
      saveSettings({ upmix_rear_delay_ms: Number(e.target.value) }, `Rear ambient delay: ${e.target.value} ms`);
    });

    $("apply-delays-btn").addEventListener("click", () => {
      const speakers = {};
      CHANNELS.forEach((ch) => {
        const el = $(`delay-${ch}`);
        if (el) speakers[ch] = { delay_ms: Number(el.value) };
      });
      saveSettings({ speakers }, "Speaker delays applied");
    });

    $("airplay-name-form").addEventListener("submit", (e) => {
      e.preventDefault();
      const name = $("airplay-name-input").value.trim();
      if (name) saveSettings({ airplay_name: name }, `AirPlay name: ${name}`);
    });

    // Pairing Wizard
    document.querySelectorAll("#pair-slot-picker .seg-btn").forEach((btn) => {
      btn.addEventListener("click", () => {
        setPairSlot(btn.dataset.slot);
        if (lastScanDevices.length > 0) renderScanResults();
      });
    });
    $("bt-show-all").addEventListener("change", () => {
      if (lastScanDevices.length > 0) renderScanResults();
    });
    $("bt-unpair-btn").addEventListener("click", async () => {
      if (!window.confirm(`Forget and unpair speaker ${selectedPairSlot}?`)) return;
      const btn = $("bt-unpair-btn");
      btn.disabled = true;
      try {
        await api("/api/bluetooth/unpair", { method: "POST", body: JSON.stringify({ channel: selectedPairSlot }) });
        showToast(`Removed ${selectedPairSlot}`);
        await refresh();
      } catch (err) {
        showToast(`Unpair failed: ${err.message}`);
      } finally {
        btn.disabled = false;
      }
    });
    $("bt-scan-btn").addEventListener("click", async () => {
      const btn = $("bt-scan-btn");
      btn.disabled = true;
      btn.textContent = "Scanning...";
      $("bt-scan-results").innerHTML = `<p class="muted small">Scanning nearby Bluetooth devices (8 s)...</p>`;
      try {
        const res = await api("/api/bluetooth/scan", { method: "POST", body: JSON.stringify({ duration: 8 }) });
        lastScanDevices = res.devices || [];
        renderScanResults();
      } catch (err) {
        $("bt-scan-results").innerHTML = `<p class="error-text">${err.message}</p>`;
      } finally {
        btn.disabled = false;
        btn.textContent = "Scan Nearby (8 s)";
      }
    });

    // System Actions
    document.querySelectorAll("[data-action]").forEach((btn) => {
      btn.addEventListener("click", async () => {
        const action = btn.dataset.action;
        if (action === "reboot" && !window.confirm("Reboot the Raspberry Pi now?")) return;
        btn.disabled = true;
        try {
          await api("/api/action", { method: "POST", body: JSON.stringify({ action }) });
          const labels = {
            reconnect: "Reconnecting speakers...",
            restart_audio: "Audio stack restarted",
            test_sweep: "Played 4-channel speaker sweep",
            reboot: "Rebooting Raspberry Pi...",
          };
          showToast(labels[action] || "Done");
          if (action !== "reboot") setTimeout(refresh, 1500);
        } catch (err) {
          showToast(`Action failed: ${err.message}`);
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
      if ($("pin-gate").classList.contains("hidden")) refresh();
    }, 5000);
  }

  boot();
})();
