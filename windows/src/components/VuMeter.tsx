import React from "react";

interface VuMeterProps {
  level: number;
  muted?: boolean;
}

export const VuMeter: React.FC<VuMeterProps> = ({ level, muted = false }) => {
  const clamped = muted ? 0 : Math.max(0, Math.min(1, level));
  const bars = 8;
  const activeCount = Math.round(clamped * bars);

  return (
    <div
      style={{
        display: "flex",
        alignItems: "center",
        gap: 2,
        height: 10,
      }}
      aria-hidden="true"
    >
      {Array.from({ length: bars }, (_, idx) => {
        const active = idx < activeCount;
        const color =
          idx >= 6
            ? "#ff453a"
            : idx >= 4
            ? "#ffd60a"
            : "var(--accent)";
        return (
          <div
            key={idx}
            style={{
              width: 3,
              height: active ? 10 : 5,
              borderRadius: 2,
              background: active ? color : "var(--slider-track)",
              transition: "height 70ms ease, background 70ms ease",
            }}
          />
        );
      })}
    </div>
  );
};
