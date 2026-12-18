import React, { useEffect, useMemo, useState } from "react";
import { listen } from "@tauri-apps/api/event";
import { getCurrentWindow } from "@tauri-apps/api/window";
import {
  ArrowDown,
  ArrowUp,
  Check,
  Copy,
  Eye,
  EyeOff,
  Headphones,
  Info,
  Mic,
  Monitor,
  Pencil,
  Pin,
  PinOff,
  Settings,
  Speaker,
  Usb,
  Volume2,
  VolumeX,
} from "lucide-react";
import { api } from "../lib/tauriClient";
import {
  gainToSlider,
  sliderFractionForSystem,
  sliderToGain,
  systemGainForSlider,
} from "../lib/volumeMapping";
import {
  AudioApp,
  AudioDevice,
  FineTuneSnapshot,
  POPUP_DIMENSIONS,
  VOLUME_STEP_DELTAS,
} from "../types/finetune";
import { LiquidSlider } from "./LiquidSlider";
import { VuMeter } from "./VuMeter";

const DeviceGlyph: React.FC<{ iconName: string; size?: number }> = ({
  iconName,
  size = 15,
}) => {
  switch (iconName) {
    case "headphones":
      return <Headphones size={size} />;
    case "monitor":
      return <Monitor size={size} />;
    case "usb":
      return <Usb size={size} />;
    case "mic":
      return <Mic size={size} />;
    default:
      return <Speaker size={size} />;
  }
};

export const PopupView: React.FC = () => {
  const [snapshot, setSnapshot] = useState<FineTuneSnapshot | null>(null);
  const [showingInput, setShowingInput] = useState(false);
  const [isEditing, setIsEditing] = useState(false);
  const [expandedDeviceUid, setExpandedDeviceUid] = useState<string | null>(null);
  const [selectedRowKey, setSelectedRowKey] = useState<string | null>(null);
  const [copiedUid, setCopiedUid] = useState<string | null>(null);

  const refresh = async () => {
    const snap = await api.getSnapshot();
    setSnapshot(snap);
  };

  useEffect(() => {
    refresh();
    let unlisten: (() => void) | undefined;
    listen<FineTuneSnapshot>("snapshot-update", (event) => {
      setSnapshot(event.payload);
    }).then((fn) => {
      unlisten = fn;
    });
    return () => {
      unlisten?.();
    };
  }, []);

  const settings = snapshot?.settings.appSettings;
  const popupDims = POPUP_DIMENSIONS[settings?.popupSize ?? "comfortable"];
  const stepDelta = VOLUME_STEP_DELTAS[settings?.volumeHotkeyStep ?? "normal"].delta;

  const resolvedTheme = useMemo(() => {
    const pref = settings?.appearance ?? "system";
    if (pref === "system") {
      return window.matchMedia("(prefers-color-scheme: dark)").matches
        ? "dark"
        : "light";
    }
    return pref;
  }, [settings?.appearance]);

  const devices = useMemo(() => {
    if (!snapshot) return [];
    const raw = showingInput ? snapshot.inputDevices : snapshot.outputDevices;
    return isEditing ? raw : raw.filter((d) => !d.hidden);
  }, [snapshot, showingInput, isEditing]);

  const allNavRows = useMemo(() => {
    if (!snapshot) return [];
    const rows: Array<{ key: string; type: "device" | "app"; item: AudioDevice | AudioApp }> = [];
    for (const d of devices) {
      rows.push({ key: `dev:${d.uid}`, type: "device", item: d });
    }
    if (!showingInput) {
      for (const a of snapshot.apps) {
        rows.push({ key: `app:${a.id}`, type: "app", item: a });
      }
    }
    return rows;
  }, [devices, snapshot, showingInput]);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        getCurrentWindow().hide().catch(() => {});
        return;
      }
      if (e.key === "Tab") {
        e.preventDefault();
        setShowingInput((v) => !v);
        return;
      }
      if (allNavRows.length === 0) return;

      const idx = allNavRows.findIndex((r) => r.key === selectedRowKey);
      if (e.key === "ArrowDown") {
        e.preventDefault();
        const next = idx < 0 ? 0 : Math.min(allNavRows.length - 1, idx + 1);
        setSelectedRowKey(allNavRows[next].key);
        return;
      }
      if (e.key === "ArrowUp") {
        e.preventDefault();
        const prev = idx <= 0 ? 0 : idx - 1;
        setSelectedRowKey(allNavRows[prev].key);
        return;
      }

      const current = idx >= 0 ? allNavRows[idx] : null;
      if (!current) return;

      const mult = e.shiftKey ? 2 : 1;
      if (e.key === "ArrowLeft" || e.key === "ArrowRight") {
        e.preventDefault();
        const dir = e.key === "ArrowRight" ? 1 : -1;
        if (current.type === "device") {
          const d = current.item as AudioDevice;
          const curSlider = sliderFractionForSystem(d.volume, d.controlTier);
          const nextSlider = Math.max(0, Math.min(1, curSlider + dir * stepDelta * mult));
          const gain = systemGainForSlider(nextSlider, d.controlTier);
          api.setDeviceVolume(d.uid, gain, d.controlTier).then(refresh);
        } else {
          const a = current.item as AudioApp;
          const curSlider = gainToSlider(a.volume);
          const nextSlider = Math.max(0, Math.min(1, curSlider + dir * stepDelta * mult));
          const gain = sliderToGain(nextSlider);
          api.setAppVolume(a.id, gain).then(refresh);
        }
      } else if (e.key.toLowerCase() === "m") {
        e.preventDefault();
        if (current.type === "device") {
          const d = current.item as AudioDevice;
          api.setDeviceMute(d.uid, !d.muted, d.controlTier).then(refresh);
        } else {
          const a = current.item as AudioApp;
          api.setAppMute(a.id, !a.muted).then(refresh);
        }
      }
    };

    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [allNavRows, selectedRowKey, stepDelta]);

  const moveDevicePriority = async (index: number, delta: -1 | 1) => {
    const nextIdx = index + delta;
    if (nextIdx < 0 || nextIdx >= devices.length) return;
    const ordered = devices.map((d) => d.uid);
    const [item] = ordered.splice(index, 1);
    ordered.splice(nextIdx, 0, item);
    await api.setDevicePriorityOrder(showingInput, ordered);
    await refresh();
  };

  if (!snapshot) {
    return (
      <div className="popup-shell" data-theme={resolvedTheme} style={{ padding: 20 }}>
        Loading audio devices...
      </div>
    );
  }

  const defaultDeviceName =
    (showingInput
      ? snapshot.inputDevices.find((d) => d.isDefault)
      : snapshot.outputDevices.find((d) => d.isDefault)
    )?.name ?? "None";

  return (
    <div
      className="popup-shell"
      data-theme={resolvedTheme}
      style={{ padding: popupDims.padding }}
    >
      {/* Top Header */}
      <div
        style={{
          display: "flex",
          alignItems: "center",
          justifyContent: "space-between",
          gap: 8,
          paddingBottom: 10,
          borderBottom: "1px solid var(--border-glass)",
        }}
      >
        <div
          style={{
            display: "inline-flex",
            background: "var(--bg-recessed)",
            borderRadius: 9,
            padding: 2,
            border: "1px solid var(--border-glass)",
          }}
        >
          <button
            onClick={() => setShowingInput(false)}
            style={{
              border: "none",
              borderRadius: 7,
              padding: "4px 10px",
              fontSize: 12,
              fontWeight: 600,
              cursor: "pointer",
              background: !showingInput ? "var(--bg-card)" : "transparent",
              color: !showingInput ? "var(--text-primary)" : "var(--text-secondary)",
            }}
          >
            Output
          </button>
          <button
            onClick={() => setShowingInput(true)}
            style={{
              border: "none",
              borderRadius: 7,
              padding: "4px 10px",
              fontSize: 12,
              fontWeight: 600,
              cursor: "pointer",
              background: showingInput ? "var(--bg-card)" : "transparent",
              color: showingInput ? "var(--text-primary)" : "var(--text-secondary)",
            }}
          >
            Input
          </button>
        </div>

        <div
          style={{
            flex: 1,
            fontSize: 11.5,
            color: "var(--text-secondary)",
            textAlign: "center",
            overflow: "hidden",
            textOverflow: "ellipsis",
            whiteSpace: "nowrap",
          }}
          title={defaultDeviceName}
        >
          {isEditing ? "Reorder priority & visibility" : defaultDeviceName}
        </div>

        <div style={{ display: "flex", gap: 4 }}>
          <button
            className={`icon-btn ${isEditing ? "active" : ""}`}
            title={isEditing ? "Done editing" : "Edit priority & visibility"}
            onClick={() => setIsEditing((v) => !v)}
          >
            <Pencil size={14} />
          </button>
          <button
            className="icon-btn"
            title="FineTune Settings"
            onClick={() => api.openSettingsWindow()}
          >
            <Settings size={14} />
          </button>
        </div>
      </div>

      {/* Scrollable Body */}
      <div
        style={{
          flex: 1,
          overflowY: "auto",
          marginTop: 8,
          maxHeight: popupDims.maxContentHeight,
          paddingRight: 2,
        }}
      >
        {/* Apps Section (Output view) */}
        {!showingInput && (
          <>
            <div className="section-label">
              <span>Apps</span>
              {!snapshot.perAppRoutingSupported && (
                <span style={{ fontSize: 10, opacity: 0.7 }}>
                  Per-app routing unavailable on this build
                </span>
              )}
            </div>

            {snapshot.apps.length === 0 && snapshot.inactivePinnedApps.length === 0 && (
              <div
                style={{
                  padding: "14px 10px",
                  color: "var(--text-tertiary)",
                  fontSize: 12,
                }}
              >
                No apps are currently playing audio.
              </div>
            )}

            {snapshot.apps.map((app) => {
              const sliderVal = gainToSlider(app.volume);
              const pct = Math.round(sliderVal * 100);
              const isSelected = selectedRowKey === `app:${app.id}`;

              return (
                <div
                  key={app.id}
                  className={`glass-row ${isSelected ? "selected" : ""}`}
                  onClick={() => setSelectedRowKey(`app:${app.id}`)}
                >
                  <div style={{ width: 118, minWidth: 118 }}>
                    <div
                      style={{
                        fontWeight: 600,
                        fontSize: 12.5,
                        whiteSpace: "nowrap",
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                      }}
                      title={app.executablePath ?? app.name}
                    >
                      {app.name}
                    </div>
                    <div style={{ marginTop: 3 }}>
                      <VuMeter level={app.peakLevel} muted={app.muted} />
                    </div>
                  </div>

                  <div style={{ flex: 1 }}>
                    <LiquidSlider
                      value={sliderVal}
                      muted={app.muted}
                      scrollStep={stepDelta}
                      onChange={(next) => {
                        const gain = sliderToGain(next);
                        setSnapshot((prev) =>
                          prev
                            ? {
                                ...prev,
                                apps: prev.apps.map((a) =>
                                  a.id === app.id ? { ...a, volume: gain } : a
                                ),
                              }
                            : prev
                        );
                        api.setAppVolume(app.id, gain);
                      }}
                    />
                  </div>

                  <span
                    style={{
                      width: 34,
                      textAlign: "right",
                      fontSize: 11.5,
                      fontVariantNumeric: "tabular-nums",
                      color: "var(--text-secondary)",
                    }}
                  >
                    {pct}%
                  </span>

                  <button
                    className={`icon-btn ${app.muted ? "muted" : ""}`}
                    title={app.muted ? "Unmute" : "Mute"}
                    onClick={(e) => {
                      e.stopPropagation();
                      api.setAppMute(app.id, !app.muted).then(refresh);
                    }}
                  >
                    {app.muted ? <VolumeX size={14} /> : <Volume2 size={14} />}
                  </button>

                  {isEditing ? (
                    <div style={{ display: "flex", gap: 2 }}>
                      <button
                        className={`icon-btn ${app.isPinned ? "active" : ""}`}
                        title={app.isPinned ? "Unpin app" : "Pin app"}
                        onClick={(e) => {
                          e.stopPropagation();
                          api
                            .setAppPinned(
                              app.id,
                              app.name,
                              app.executablePath,
                              !app.isPinned
                            )
                            .then(refresh);
                        }}
                      >
                        {app.isPinned ? <PinOff size={13} /> : <Pin size={13} />}
                      </button>
                      <button
                        className="icon-btn"
                        title="Hide / Ignore app"
                        onClick={(e) => {
                          e.stopPropagation();
                          api
                            .setAppIgnored(app.id, app.name, app.executablePath, true)
                            .then(refresh);
                        }}
                      >
                        <EyeOff size={13} />
                      </button>
                    </div>
                  ) : (
                    <select
                      className="pill-select"
                      disabled={!snapshot.perAppRoutingSupported}
                      value={app.routedDeviceUid ?? ""}
                      title="Route app audio output"
                      onChange={(e) => {
                        const val = e.target.value || null;
                        api.setAppDevice(app.id, app.pid, val).then(refresh);
                      }}
                    >
                      <option value="">System Default</option>
                      {snapshot.outputDevices.map((d) => (
                        <option key={d.uid} value={d.uid}>
                          {d.name}
                        </option>
                      ))}
                    </select>
                  )}
                </div>
              );
            })}

            {/* Pinned Inactive Apps */}
            {snapshot.inactivePinnedApps.length > 0 && (
              <>
                <div className="section-label">Pinned (Inactive)</div>
                {snapshot.inactivePinnedApps.map((app) => (
                  <div key={app.id} className="glass-row" style={{ opacity: 0.72 }}>
                    <div style={{ width: 118, minWidth: 118, fontWeight: 500 }}>
                      {app.name}
                    </div>
                    <div style={{ flex: 1 }}>
                      <LiquidSlider
                        value={gainToSlider(app.volume)}
                        muted={app.muted}
                        scrollStep={stepDelta}
                        onChange={(next) => {
                          api.setAppVolume(app.id, sliderToGain(next)).then(refresh);
                        }}
                      />
                    </div>
                    <button
                      className={`icon-btn ${app.muted ? "muted" : ""}`}
                      onClick={() => api.setAppMute(app.id, !app.muted).then(refresh)}
                    >
                      {app.muted ? <VolumeX size={14} /> : <Volume2 size={14} />}
                    </button>
                    <button
                      className="icon-btn active"
                      title="Unpin"
                      onClick={() =>
                        api
                          .setAppPinned(app.id, app.name, app.executablePath, false)
                          .then(refresh)
                      }
                    >
                      <PinOff size={13} />
                    </button>
                  </div>
                ))}
              </>
            )}

            {/* Ignored Apps in Edit Mode */}
            {isEditing && snapshot.ignoredApps.length > 0 && (
              <>
                <div className="section-label">Hidden Apps</div>
                {snapshot.ignoredApps.map((ig) => (
                  <div key={ig.persistenceIdentifier} className="glass-row">
                    <span style={{ flex: 1, fontSize: 12.5 }}>{ig.displayName}</span>
                    <button
                      className="pill-select"
                      onClick={() =>
                        api
                          .setAppIgnored(
                            ig.executablePath?.toLowerCase() ?? ig.persistenceIdentifier,
                            ig.displayName,
                            ig.executablePath,
                            false
                          )
                          .then(refresh)
                      }
                    >
                      Restore
                    </button>
                  </div>
                ))}
              </>
            )}
          </>
        )}

        {/* Output or Input Devices Section */}
        <div className="section-label">
          <span>{showingInput ? "Input Devices" : "Output Devices"}</span>
          <span style={{ fontSize: 10.5, opacity: 0.7 }}>
            {devices.length} {devices.length === 1 ? "device" : "devices"}
          </span>
        </div>

        {devices.map((dev, idx) => {
          const sliderVal = sliderFractionForSystem(dev.volume, dev.controlTier);
          const pct = Math.round(sliderVal * 100);
          const isExpanded = expandedDeviceUid === dev.uid;
          const isSelected = selectedRowKey === `dev:${dev.uid}`;

          return (
            <div key={dev.uid}>
              <div
                className={`glass-row ${isSelected ? "selected" : ""}`}
                style={{ opacity: dev.hidden ? 0.5 : 1 }}
                onClick={() => setSelectedRowKey(`dev:${dev.uid}`)}
              >
                <button
                  className={`icon-btn ${dev.isDefault ? "active" : ""}`}
                  title={dev.isDefault ? "Default device" : "Set as default device"}
                  onClick={(e) => {
                    e.stopPropagation();
                    api.setDefaultDevice(dev.uid, showingInput).then(refresh);
                  }}
                >
                  <DeviceGlyph iconName={dev.iconName} size={15} />
                </button>

                <div style={{ width: 124, minWidth: 124 }}>
                  <div
                    style={{
                      fontWeight: dev.isDefault ? 600 : 500,
                      fontSize: 12.5,
                      whiteSpace: "nowrap",
                      overflow: "hidden",
                      textOverflow: "ellipsis",
                    }}
                    title={dev.name}
                  >
                    {dev.name}
                  </div>
                  <div
                    style={{
                      fontSize: 10.5,
                      color: dev.isDefault ? "var(--accent)" : "var(--text-tertiary)",
                    }}
                  >
                    {dev.isDefault ? "Default" : dev.inspector.transportLabel}
                    {dev.controlTier === "ddc" ? " · DDC" : ""}
                  </div>
                </div>

                <div style={{ flex: 1 }}>
                  <LiquidSlider
                    value={sliderVal}
                    muted={dev.muted}
                    scrollStep={stepDelta}
                    onChange={(next) => {
                      const gain = systemGainForSlider(next, dev.controlTier);
                      setSnapshot((prev) =>
                        prev
                          ? {
                              ...prev,
                              [showingInput ? "inputDevices" : "outputDevices"]: (
                                showingInput ? prev.inputDevices : prev.outputDevices
                              ).map((d) => (d.uid === dev.uid ? { ...d, volume: gain } : d)),
                            }
                          : prev
                      );
                      api.setDeviceVolume(dev.uid, gain, dev.controlTier);
                    }}
                  />
                </div>

                <span
                  style={{
                    width: 34,
                    textAlign: "right",
                    fontSize: 11.5,
                    fontVariantNumeric: "tabular-nums",
                    color: "var(--text-secondary)",
                  }}
                >
                  {pct}%
                </span>

                <button
                  className={`icon-btn ${dev.muted ? "muted" : ""}`}
                  title={dev.muted ? "Unmute device" : "Mute device"}
                  onClick={(e) => {
                    e.stopPropagation();
                    api.setDeviceMute(dev.uid, !dev.muted, dev.controlTier).then(refresh);
                  }}
                >
                  {dev.muted ? <VolumeX size={14} /> : <Volume2 size={14} />}
                </button>

                {isEditing ? (
                  <div style={{ display: "flex", gap: 2 }}>
                    <button
                      className="icon-btn"
                      title="Move up in priority"
                      disabled={idx === 0}
                      onClick={(e) => {
                        e.stopPropagation();
                        moveDevicePriority(idx, -1);
                      }}
                    >
                      <ArrowUp size={13} />
                    </button>
                    <button
                      className="icon-btn"
                      title="Move down in priority"
                      disabled={idx === devices.length - 1}
                      onClick={(e) => {
                        e.stopPropagation();
                        moveDevicePriority(idx, 1);
                      }}
                    >
                      <ArrowDown size={13} />
                    </button>
                    <button
                      className="icon-btn"
                      title={dev.hidden ? "Show device" : "Hide device"}
                      onClick={(e) => {
                        e.stopPropagation();
                        api
                          .toggleDeviceHidden(dev.uid, showingInput, !dev.hidden)
                          .then(refresh);
                      }}
                    >
                      {dev.hidden ? <EyeOff size={13} /> : <Eye size={13} />}
                    </button>
                  </div>
                ) : (
                  <button
                    className={`icon-btn ${isExpanded ? "active" : ""}`}
                    title="Device Inspector"
                    onClick={(e) => {
                      e.stopPropagation();
                      setExpandedDeviceUid((cur) => (cur === dev.uid ? null : dev.uid));
                    }}
                  >
                    <Info size={14} />
                  </button>
                )}
              </div>

              {isExpanded && (
                <div
                  style={{
                    margin: "4px 10px 8px",
                    padding: "10px 12px",
                    borderRadius: 10,
                    background: "var(--bg-recessed)",
                    border: "1px solid var(--border-glass)",
                    fontSize: 11.5,
                    display: "grid",
                    gridTemplateColumns: "1fr 1fr",
                    gap: "6px 12px",
                  }}
                >
                  <div>
                    <span style={{ color: "var(--text-tertiary)" }}>Transport: </span>
                    {dev.inspector.transportLabel}
                  </div>
                  <div>
                    <span style={{ color: "var(--text-tertiary)" }}>Sample Rate: </span>
                    {(dev.inspector.sampleRate / 1000).toFixed(1).replace(".0", "")} kHz
                  </div>
                  <div>
                    <span style={{ color: "var(--text-tertiary)" }}>Format: </span>
                    {dev.inspector.formatLabel ?? "System"}
                  </div>
                  <div>
                    <span style={{ color: "var(--text-tertiary)" }}>Control: </span>
                    {dev.controlTier.toUpperCase()}
                  </div>
                  <div
                    style={{
                      gridColumn: "1 / -1",
                      display: "flex",
                      alignItems: "center",
                      justifyContent: "space-between",
                      gap: 8,
                      paddingTop: 4,
                      borderTop: "1px solid var(--border-glass)",
                    }}
                  >
                    <span
                      style={{
                        color: "var(--text-tertiary)",
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        whiteSpace: "nowrap",
                      }}
                    >
                      UID: {dev.uid}
                    </span>
                    <button
                      className="pill-select"
                      onClick={() => {
                        navigator.clipboard?.writeText(dev.uid);
                        setCopiedUid(dev.uid);
                        window.setTimeout(() => setCopiedUid(null), 1200);
                      }}
                    >
                      {copiedUid === dev.uid ? (
                        <Check size={11} />
                      ) : (
                        <Copy size={11} />
                      )}{" "}
                      Copy
                    </button>
                  </div>
                </div>
              )}
            </div>
          );
        })}
      </div>
    </div>
  );
};
