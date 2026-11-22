(() => {
  const CHANNELS = ["FL", "FR", "RL", "RR"];
  const CHANNEL_LABELS = {
    FL: "Front Left",
    FR: "Front Right",
    RL: "Rear Left",
    RR: "Rear Right",
  };
  const REAR_HINTS = {
    quiet: "Quiet (-6 dB)",
    medium: "Medium (0 dB)",
    loud: "Loud (+4 dB)",
  };

  let state = null;
  let toastTimer = null;
  let debounceTimers = {};
  let tuningInitialized = false;
  let selectedPairSlot = "FL";
  let lastScanDevices = [];

  const $ = (id) => document.getElementById(id);

  function showToast(msg) {
    const el = $("toast");
    el.textContent = msg;
    el.classList.remove("hidden");
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => el.classList.add("hidden"), 2600);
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
  }

  function renderSpeakers(speakers) {
    const grid = $("speaker-grid");
    let connectedCount = 0;
    grid.innerHTML = "";

    CHANNELS.forEach((ch) => {
      const sp = speakers[ch] || {};
      if (sp.connected) connectedCount++;
      const tile = document.createElement("div");
      tile.className = `spk-tile ${sp.connected ? "connected" : ""}`;
      const badge = !sp.configured
        ? "Not paired"
        : sp.connected
        ? "Connected"
        : "Offline";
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
      btn.addEventListener("click", async () => {
        const ch = btn.dataset.identify;
        btn.disabled = true;
        try {
          await api("/api/bluetooth/identify", {
            method: "POST",
            body: JSON.stringify({ channel: ch }),
          });
          showToast(`Beeping ${ch}...`);
        } catch (err) {
          showToast(`Beep failed: ${err.message}`);
        } finally {
          btn.disabled = false;
        }
      });
    });

    grid.querySelectorAll("[data-open-pair]").forEach((btn) => {
      btn.addEventListener("click", () => openPairDrawer(btn.dataset.openPair));
    });

    $("speaker-count").textContent = `${connectedCount} / 4 connected`;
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

  function openPairDrawer(slot) {
    if (slot) setPairSlot(slot);
    $("pair-drawer").classList.remove("hidden");
  }

  function renderScanResults() {
    const root = $("bt-scan-results");
    const showAll = $("bt-show-all").checked;
    const list = showAll
      ? lastScanDevices
      : lastScanDevices.filter((d) => d.is_kallsup || !d.assigned_channel);

    const filtered = showAll
      ? list
      : list.filter((d) => d.is_kallsup);

    const display = filtered.length > 0 ? filtered : (showAll ? list : []);
    if (display.length === 0) {
      root.innerHTML = `<p class="muted small">${
        lastScanDevices.length > 0
          ? "No KALLSUP devices seen. Tick 'Show non-KALLSUP devices' or re-scan while LED breathes white."
          : "No Bluetooth devices found. Put speaker in pairing mode and tap Scan."
      }</p>`;
      return;
    }

    root.innerHTML = "";
    display.forEach((dev) => {
      const row = document.createElement("div");
      row.className = `bt-item ${dev.is_kallsup ? "kallsup" : ""}`;
      const assignedTag = dev.assigned_channel ? ` · Currently ${dev.assigned_channel}` : "";
      row.innerHTML = `
        <div class="bt-info">
          <div class="bt-name">${dev.name}${assignedTag}</div>
          <div class="bt-mac">${dev.mac}</div>
        </div>
        <button type="button" class="btn primary small">Pair as ${selectedPairSlot}</button>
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
          showToast(`Paired ${selectedPairSlot} (${dev.name}) — listen for chime!`);
          // Advance slot automatically to the next unpaired channel
          const nextUnpaired = CHANNELS.find((c) => c !== selectedPairSlot && !(state?.speakers?.[c]?.configured));
          if (nextUnpaired) setPairSlot(nextUnpaired);
          await refresh();
          renderScanResults();
        } catch (err) {
          showToast(`Pairing failed: ${err.message}`);
          pairBtn.disabled = false;
          pairBtn.textContent = `Pair as ${selectedPairSlot}`;
        }
      });
      root.appendChild(row);
    });
  }

  function initTuningRows(speakers) {
    const root = $("speaker-tuning");
    root.innerHTML = "";
    CHANNELS.forEach((ch) => {
      const sp = speakers[ch] || { delay_ms: 0, trim_db: 0 };
      const row = document.createElement("div");
      row.className = "tune-row";
      row.innerHTML = `
        <div class="tune-head">
          <span>${ch} · ${CHANNEL_LABELS[ch]}</span>
        </div>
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
        debounce(`trim-${ch}`, () => saveSettings({ speakers: { [ch]: { trim_db: val } } }), 180);
      });

      const delayInput = $(`delay-${ch}`);
      delayInput.addEventListener("input", () => {
        $(`delay-val-${ch}`).textContent = `${delayInput.value} ms`;
      });
    });
    tuningInitialized = true;
  }

  function renderStatus(data) {
    state = data;
    const s = data.settings;
    $("airplay-title").textContent = s.airplay_name || "Surround Speakers";
    $("host-meta").textContent = `${data.hostname}.local · ${s.upmix_mode.toUpperCase()} upmix`;

    const pill = $("airplay-pill");
    const playing = Boolean(data.airplay && data.airplay.playing);
    pill.classList.toggle("playing", playing);
    $("airplay-state").textContent = playing ? "AirPlay Playing" : "Idle";

    renderSpeakers(data.speakers || {});

    if (document.activeElement !== $("master-volume")) {
      $("master-volume").value = s.master_volume;
      $("master-volume-val").textContent = `${s.master_volume}%`;
    }
    if (document.activeElement !== $("lipsync")) {
      $("lipsync").value = s.lipsync_offset_ms;
      $("lipsync-val").textContent = `${s.lipsync_offset_ms > 0 ? "+" : ""}${s.lipsync_offset_ms} ms`;
    }

    document.querySelectorAll(".seg-btn").forEach((btn) => {
      btn.classList.toggle("active", btn.dataset.rear === s.rear_preset);
    });
    $("rear-preset-hint").textContent = REAR_HINTS[s.rear_preset] || s.rear_preset;

    if (!tuningInitialized) {
      initTuningRows(s.speakers || {});
    }
  }

  function debounce(key, fn, ms) {
    clearTimeout(debounceTimers[key]);
    debounceTimers[key] = setTimeout(fn, ms);
  }

  async function saveSettings(payload, toastText) {
    try {
      const res = await api("/api/settings", {
        method: "POST",
        body: JSON.stringify(payload),
      });
      if (toastText) showToast(toastText);
      if (res.apply_warning) showToast(`Saved (note: ${res.apply_warning})`);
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
    $("pin-form").addEventListener("submit", async (e) => {
      e.preventDefault();
      $("pin-error").classList.add("hidden");
      try {
        await api("/api/auth/login", {
          method: "POST",
          body: JSON.stringify({ pin: $("pin-input").value }),
        });
        $("pin-input").value = "";
        showPinGate(false);
        await refresh();
      } catch (err) {
        $("pin-error").textContent = err.message;
        $("pin-error").classList.remove("hidden");
      }
    });

    $("master-volume").addEventListener("input", (e) => {
      const vol = Number(e.target.value);
      $("master-volume-val").textContent = `${vol}%`;
      debounce("vol", () => saveSettings({ master_volume: vol }), 120);
    });

    document.querySelectorAll(".seg-btn").forEach((btn) => {
      btn.addEventListener("click", () => {
        const preset = btn.dataset.rear;
        document.querySelectorAll(".seg-btn").forEach((b) => b.classList.toggle("active", b === btn));
        $("rear-preset-hint").textContent = REAR_HINTS[preset] || preset;
        saveSettings({ rear_preset: preset }, `Rear level: ${preset}`);
      });
    });

    $("lipsync").addEventListener("input", (e) => {
      const ms = Number(e.target.value);
      $("lipsync-val").textContent = `${ms > 0 ? "+" : ""}${ms} ms`;
    });

    $("lipsync").addEventListener("change", (e) => {
      const ms = Number(e.target.value);
      saveSettings({ lipsync_offset_ms: ms }, `Lip-sync set to ${ms} ms`);
    });

    $("toggle-pair-btn").addEventListener("click", () => {
      $("pair-drawer").classList.toggle("hidden");
    });

    $("close-pair-btn").addEventListener("click", () => {
      $("pair-drawer").classList.add("hidden");
    });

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
        await api("/api/bluetooth/unpair", {
          method: "POST",
          body: JSON.stringify({ channel: selectedPairSlot }),
        });
        showToast(`Removed ${selectedPairSlot}`);
        await refresh();
        setPairSlot(selectedPairSlot);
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
        const res = await api("/api/bluetooth/scan", {
          method: "POST",
          body: JSON.stringify({ duration: 8 }),
        });
        lastScanDevices = res.devices || [];
        renderScanResults();
      } catch (err) {
        $("bt-scan-results").innerHTML = `<p class="error-text">${err.message}</p>`;
      } finally {
        btn.disabled = false;
        btn.textContent = "Scan (8 s)";
      }
    });

    $("apply-delays-btn").addEventListener("click", () => {
      const speakers = {};
      CHANNELS.forEach((ch) => {
        const el = $(`delay-${ch}`);
        if (el) speakers[ch] = { delay_ms: Number(el.value) };
      });
      saveSettings({ speakers }, "Speaker delays applied");
    });

    document.querySelectorAll("[data-action]").forEach((btn) => {
      btn.addEventListener("click", async () => {
        const action = btn.dataset.action;
        if (action === "reboot" && !window.confirm("Reboot the Raspberry Pi now?")) {
          return;
        }
        btn.disabled = true;
        try {
          await api("/api/action", {
            method: "POST",
            body: JSON.stringify({ action }),
          });
          const labels = {
            reconnect: "Reconnecting speakers...",
            restart_audio: "Audio stack restarted",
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
      if ($("pin-gate").classList.contains("hidden")) {
        refresh();
      }
    }, 5000);
  }

  boot();
})();
