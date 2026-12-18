import React, { useEffect, useRef, useState } from "react";
import { listen } from "@tauri-apps/api/event";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { Volume, Volume1, Volume2, VolumeX } from "lucide-react";
import { HudPayload } from "../types/finetune";

export const HudView: React.FC = () => {
  const [payload, setPayload] = useState<HudPayload>({
    sliderFraction: 0.65,
    muted: false,
    deviceName: "Speakers",
    style: "tahoe",
    appearance: "dark",
  });
  const hideTimerRef = useRef<number | null>(null);

  useEffect(() => {
    let unlisten: (() => void) | undefined;
    listen<HudPayload>("hud-update", (event) => {
      setPayload(event.payload);
      if (hideTimerRef.current) {
        window.clearTimeout(hideTimerRef.current);
      }
      hideTimerRef.current = window.setTimeout(() => {
        getCurrentWindow().hide().catch(() => {});
      }, 1500);
    }).then((fn) => {
      unlisten = fn;
    });

    return () => {
      unlisten?.();
      if (hideTimerRef.current) window.clearTimeout(hideTimerRef.current);
    };
  }, []);

  const theme =
    payload.appearance === "system"
      ? window.matchMedia("(prefers-color-scheme: dark)").matches
        ? "dark"
        : "light"
      : payload.appearance;

  const pct = Math.round(Math.max(0, Math.min(1, payload.sliderFraction)) * 100);
  const Icon =
    payload.muted || pct === 0
      ? VolumeX
      : pct <= 33
      ? Volume
      : pct <= 66
      ? Volume1
      : Volume2;

  if (payload.style === "classic") {
    const tiles = 16;
    const filled = payload.muted ? 0 : Math.round((pct / 100) * tiles);

    return (
      <div
        data-theme={theme}
        style={{
          width: 200,
          height: 200,
          margin: 4,
          borderRadius: 16,
          background: "var(--hud-bg)",
          backdropFilter: "blur(24px)",
          border: "1px solid var(--border-glass)",
          display: "flex",
          flexDirection: "column",
          alignItems: "center",
          justifyContent: "space-between",
          padding: "36px 20px 24px",
        }}
      >
        <Icon size={76} style={{ color: "var(--hud-tile-active)" }} />
        <div style={{ display: "flex", gap: 2, width: "100%", justifyContent: "center" }}>
          {Array.from({ length: tiles }, (_, idx) => (
            <div
              key={idx}
              style={{
                width: 8,
                height: 8,
                borderRadius: 1.5,
                background:
                  idx < filled ? "var(--hud-tile-active)" : "var(--hud-tile-inactive)",
              }}
            />
          ))}
        </div>
      </div>
    );
  }

  return (
    <div
      data-theme={theme}
      style={{
        width: 300,
        height: 72,
        margin: 4,
        borderRadius: 22,
        background: "var(--hud-bg)",
        backdropFilter: "blur(24px)",
        border: "1px solid var(--border-glass)",
        padding: "12px 16px",
        display: "flex",
        flexDirection: "column",
        justifyContent: "space-between",
      }}
    >
      <div
        style={{
          fontWeight: 600,
          fontSize: 13,
          whiteSpace: "nowrap",
          overflow: "hidden",
          textOverflow: "ellipsis",
        }}
      >
        {payload.deviceName || "Audio Output"}
      </div>
      <div style={{ display: "flex", alignItems: "center", gap: 10 }}>
        <Icon
          size={16}
          style={{
            color: payload.muted ? "var(--danger)" : "var(--hud-tile-active)",
            flexShrink: 0,
          }}
        />
        <div
          style={{
            flex: 1,
            height: 6,
            borderRadius: 999,
            background: "var(--slider-track)",
            overflow: "hidden",
          }}
        >
          <div
            style={{
              width: `${payload.muted ? 0 : pct}%`,
              height: "100%",
              background: "var(--accent)",
              borderRadius: 999,
            }}
          />
        </div>
        <span
          style={{
            width: 36,
            textAlign: "right",
            fontSize: 12,
            fontVariantNumeric: "tabular-nums",
            color: "var(--text-secondary)",
          }}
        >
          {payload.muted ? "Mute" : `${pct}%`}
        </span>
      </div>
    </div>
  );
};
