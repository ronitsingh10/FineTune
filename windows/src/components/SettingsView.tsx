import React, { useEffect, useMemo, useState } from "react";
import { enable, disable, isEnabled } from "@tauri-apps/plugin-autostart";
import { Command, Info, RefreshCw, Settings, Volume2 } from "lucide-react";
import { api } from "../lib/tauriClient";
import {
  AppearancePreference,
  AppSettings,
  HUDStyle,
  MenuBarIconStyle,
  MenuBarPopupSize,
  VOLUME_STEP_DELTAS,
  VolumeHotkeyStep,
} from "../types/finetune";
import { LiquidSlider } from "./LiquidSlider";

type TabId = "general" | "audio" | "shortcuts" | "updates" | "about";

export const SettingsView: React.FC = () => {
  const [tab, setTab] = useState<TabId>("general");
  const [appSettings, setAppSettings] = useState<AppSettings | null>(null);
  const [autostartOn, setAutostartOn] = useState(false);

  useEffect(() => {
    api.getSnapshot().then((s) => setAppSettings(s.settings.appSettings));
    isEnabled()
      .then(setAutostartOn)
      .catch(() => {});
  }, []);

  const resolvedTheme = useMemo(() => {
    const pref = appSettings?.appearance ?? "system";
    if (pref === "system") {
      return window.matchMedia("(prefers-color-scheme: dark)").matches
        ? "dark"
        : "light";
    }
    return pref;
  }, [appSettings?.appearance]);

  const patchSettings = async (patch: Partial<AppSettings>) => {
    if (!appSettings) return;
    const next = { ...appSettings, ...patch };
    setAppSettings(next);
    await api.updateAppSettings(next);
  };

  if (!appSettings) {
    return (
      <div
        data-theme={resolvedTheme}
        style={{
          width: "100%",
          height: "100%",
          background: "var(--bg-settings)",
          padding: 24,
        }}
      >
        Loading settings...
      </div>
    );
  }

  const tabs: Array<{ id: TabId; label: string; icon: React.ReactNode }> = [
    { id: "general", label: "General", icon: <Settings size={15} /> },
    { id: "audio", label: "Audio", icon: <Volume2 size={15} /> },
    { id: "shortcuts", label: "Shortcuts", icon: <Command size={15} /> },
    { id: "updates", label: "Updates", icon: <RefreshCw size={15} /> },
    { id: "about", label: "About", icon: <Info size={15} /> },
  ];

  return (
    <div
      data-theme={resolvedTheme}
      style={{
        width: "100%",
        height: "100%",
        background: "var(--bg-settings)",
        color: "var(--text-primary)",
        display: "flex",
        flexDirection: "column",
      }}
    >
      {/* Tab Bar */}
      <div
        style={{
          display: "flex",
          justifyContent: "center",
          gap: 6,
          padding: "12px 16px",
          borderBottom: "1px solid var(--border-glass)",
        }}
      >
        {tabs.map((t) => (
          <button
            key={t.id}
            onClick={() => setTab(t.id)}
            style={{
              display: "flex",
              alignItems: "center",
              gap: 6,
              padding: "6px 12px",
              borderRadius: 8,
              border: "1px solid transparent",
              cursor: "pointer",
              fontSize: 12.5,
              fontWeight: 600,
              background: tab === t.id ? "var(--bg-card)" : "transparent",
              borderColor: tab === t.id ? "var(--border-glass)" : "transparent",
              color: tab === t.id ? "var(--accent)" : "var(--text-secondary)",
            }}
          >
            {t.icon}
            {t.label}
          </button>
        ))}
      </div>

      {/* Content */}
      <div style={{ flex: 1, overflowY: "auto", padding: 20 }}>
        {tab === "general" && (
          <div style={{ display: "flex", flexDirection: "column", gap: 18 }}>
            <Section title="General">
              <Row
                title="Launch at Login"
                desc="Start FineTune automatically when you sign in to Windows"
              >
                <input
                  type="checkbox"
                  checked={autostartOn}
                  onChange={async (e) => {
                    const checked = e.target.checked;
                    setAutostartOn(checked);
                    try {
                      if (checked) await enable();
                      else await disable();
                    } catch {
                      // ignore in browser preview
                    }
                    await patchSettings({ launchAtLogin: checked });
                  }}
                />
              </Row>
              <Row
                title="Theme"
                desc="Match Windows appearance, or lock Light or Dark"
              >
                <select
                  className="pill-select"
                  value={appSettings.appearance}
                  onChange={(e) =>
                    patchSettings({
                      appearance: e.target.value as AppearancePreference,
                    })
                  }
                >
                  <option value="system">System</option>
                  <option value="light">Light</option>
                  <option value="dark">Dark</option>
                </select>
              </Row>
              <Row
                title="Device Disconnect Alerts"
                desc="Show notification when an audio device disconnects"
              >
                <input
                  type="checkbox"
                  checked={appSettings.showDeviceDisconnectAlerts}
                  onChange={(e) =>
                    patchSettings({ showDeviceDisconnectAlerts: e.target.checked })
                  }
                />
              </Row>
            </Section>

            <Section title="System Tray">
              <Row title="Icon Style" desc="How FineTune appears in the tray">
                <select
                  className="pill-select"
                  value={appSettings.menuBarIconStyle}
                  onChange={(e) =>
                    patchSettings({
                      menuBarIconStyle: e.target.value as MenuBarIconStyle,
                    })
                  }
                >
                  <option value="Default">Default</option>
                  <option value="Speaker">Speaker</option>
                  <option value="Device">Device</option>
                  <option value="Waveform">Waveform</option>
                  <option value="Equalizer">Equalizer</option>
                </select>
              </Row>
              <Row
                title="Popup Size"
                desc="Compact fits more on small screens; Spacious gives bigger hit areas"
              >
                <select
                  className="pill-select"
                  value={appSettings.popupSize}
                  onChange={(e) =>
                    patchSettings({
                      popupSize: e.target.value as MenuBarPopupSize,
                    })
                  }
                >
                  <option value="compact">Compact</option>
                  <option value="comfortable">Comfortable</option>
                  <option value="spacious">Spacious</option>
                </select>
              </Row>
            </Section>

            <Section title="Data">
              <Row
                title="Reset All Settings"
                desc="Clear saved volumes, mutes, priorities, and routing"
              >
                <button
                  className="pill-select"
                  style={{ color: "var(--danger)" }}
                  onClick={async () => {
                    const fresh = await api.resetAllSettings();
                    setAppSettings(fresh.settings.appSettings);
                  }}
                >
                  Reset
                </button>
              </Row>
            </Section>
          </div>
        )}

        {tab === "audio" && (
          <div style={{ display: "flex", flexDirection: "column", gap: 18 }}>
            <Section title="Volume & Devices">
              <Row title="Default Volume" desc="Initial volume for newly pinned apps">
                <div style={{ width: 180 }}>
                  <LiquidSlider
                    value={appSettings.defaultNewAppVolume}
                    onChange={(v) => patchSettings({ defaultNewAppVolume: v })}
                  />
                </div>
              </Row>
              <Row
                title="Lock Input Device"
                desc="Prevent Windows from auto-switching your microphone when headsets connect"
              >
                <input
                  type="checkbox"
                  checked={appSettings.lockInputDevice}
                  onChange={(e) =>
                    patchSettings({ lockInputDevice: e.target.checked })
                  }
                />
              </Row>
            </Section>

            <Section title="Windows Driver Roadmap (v2)">
              <div style={{ padding: "12px 14px", fontSize: 12, color: "var(--text-secondary)", lineHeight: 1.5 }}>
                User-space Windows v1 handles per-app WASAPI volume/mute, VU metering,
                per-app endpoint routing, priority auto-switch, DDC monitor speakers, media keys,
                and URL schemes. Per-app 10-band EQ, 4× boost, AutoEQ, and multi-output require a
                signed Windows Virtual Audio Driver (scheduled for v2).
              </div>
            </Section>
          </div>
        )}

        {tab === "shortcuts" && (
          <div style={{ display: "flex", flexDirection: "column", gap: 18 }}>
            <Section title="Volume">
              <Row
                title="Volume Step"
                desc="Step size for media keys, global hotkeys, and popup arrow keys"
              >
                <select
                  className="pill-select"
                  value={appSettings.volumeHotkeyStep}
                  onChange={(e) =>
                    patchSettings({
                      volumeHotkeyStep: e.target.value as VolumeHotkeyStep,
                    })
                  }
                >
                  {(Object.keys(VOLUME_STEP_DELTAS) as VolumeHotkeyStep[]).map((k) => (
                    <option key={k} value={k}>
                      {VOLUME_STEP_DELTAS[k].label}
                    </option>
                  ))}
                </select>
              </Row>
            </Section>

            <Section title="Media Keys & HUD">
              <Row
                title="Media Keys Control"
                desc="Intercept hardware volume keys to drive FineTune + custom HUD"
              >
                <input
                  type="checkbox"
                  checked={appSettings.mediaKeyControlEnabled}
                  onChange={(e) =>
                    patchSettings({ mediaKeyControlEnabled: e.target.checked })
                  }
                />
              </Row>
              <Row title="HUD Style" desc="Visual style of the on-screen volume HUD">
                <div style={{ display: "flex", gap: 8 }}>
                  <select
                    className="pill-select"
                    value={appSettings.hudStyle}
                    onChange={(e) =>
                      patchSettings({ hudStyle: e.target.value as HUDStyle })
                    }
                  >
                    <option value="tahoe">Tahoe Pill</option>
                    <option value="classic">Classic 16-Tile</option>
                  </select>
                  <button className="pill-select" onClick={() => api.previewHud()}>
                    Preview
                  </button>
                </div>
              </Row>
            </Section>

            <Section title="Global Hotkeys">
              {Object.entries(appSettings.customShortcuts).map(([action, chord]) => (
                <Row key={action} title={action} desc="Global shortcut binding">
                  <code
                    style={{
                      padding: "3px 8px",
                      borderRadius: 6,
                      background: "var(--bg-recessed)",
                      border: "1px solid var(--border-glass)",
                      fontSize: 11.5,
                    }}
                  >
                    {chord}
                  </code>
                </Row>
              ))}
            </Section>
          </div>
        )}

        {tab === "updates" && (
          <Section title="Updates">
            <Row title="Current Version" desc="FineTune for Windows v0.1.0 (Tauri + Rust WASAPI)">
              <span style={{ fontSize: 12, color: "var(--text-secondary)" }}>Up to date</span>
            </Row>
          </Section>
        )}

        {tab === "about" && (
          <Section title="About FineTune">
            <div style={{ padding: 14, fontSize: 12.5, lineHeight: 1.6 }}>
              <strong>FineTune for Windows</strong> — Per-app volume, audio routing, device
              priority, DDC monitor volume, media keys, and `finetune://` URL automation.
              <div style={{ marginTop: 8, color: "var(--text-secondary)" }}>
                Built with Tauri v2, React, TypeScript, and Rust Win32/WASAPI.
              </div>
            </div>
          </Section>
        )}
      </div>
    </div>
  );
};

const Section: React.FC<{ title: string; children: React.ReactNode }> = ({
  title,
  children,
}) => (
  <div>
    <div
      style={{
        fontSize: 11.5,
        fontWeight: 600,
        color: "var(--text-secondary)",
        marginBottom: 6,
        paddingLeft: 4,
      }}
    >
      {title}
    </div>
    <div
      style={{
        background: "var(--bg-card)",
        border: "1px solid var(--border-glass)",
        borderRadius: 12,
        overflow: "hidden",
      }}
    >
      {children}
    </div>
  </div>
);

const Row: React.FC<{
  title: string;
  desc: string;
  children: React.ReactNode;
}> = ({ title, desc, children }) => (
  <div
    style={{
      display: "flex",
      alignItems: "center",
      justifyContent: "space-between",
      gap: 16,
      padding: "11px 14px",
      borderBottom: "1px solid var(--border-glass)",
    }}
  >
    <div>
      <div style={{ fontWeight: 500, fontSize: 13 }}>{title}</div>
      <div style={{ fontSize: 11.5, color: "var(--text-secondary)", marginTop: 2 }}>
        {desc}
      </div>
    </div>
    <div>{children}</div>
  </div>
);
