import React, { useRef, useState } from "react";

interface LiquidSliderProps {
  value: number;
  onChange: (next: number) => void;
  muted?: boolean;
  scrollStep?: number;
  width?: number | string;
}

export const LiquidSlider: React.FC<LiquidSliderProps> = ({
  value,
  onChange,
  muted = false,
  scrollStep = 1 / 16,
  width = "100%",
}) => {
  const trackRef = useRef<HTMLDivElement>(null);
  const [dragging, setDragging] = useState(false);

  const clamp01 = (v: number) => Math.max(0, Math.min(1, v));

  const updateFromClientX = (clientX: number) => {
    const el = trackRef.current;
    if (!el) return;
    const rect = el.getBoundingClientRect();
    if (rect.width <= 0) return;
    onChange(clamp01((clientX - rect.left) / rect.width));
  };

  const handlePointerDown = (e: React.PointerEvent<HTMLDivElement>) => {
    e.currentTarget.setPointerCapture(e.pointerId);
    setDragging(true);
    updateFromClientX(e.clientX);
  };

  const handlePointerMove = (e: React.PointerEvent<HTMLDivElement>) => {
    if (!dragging) return;
    updateFromClientX(e.clientX);
  };

  const handlePointerUp = () => {
    setDragging(false);
  };

  const handleWheel = (e: React.WheelEvent<HTMLDivElement>) => {
    e.preventDefault();
    const dir = e.deltaY < 0 ? 1 : -1;
    onChange(clamp01(value + dir * scrollStep));
  };

  const pct = clamp01(value) * 100;

  return (
    <div
      ref={trackRef}
      onPointerDown={handlePointerDown}
      onPointerMove={handlePointerMove}
      onPointerUp={handlePointerUp}
      onPointerCancel={handlePointerUp}
      onWheel={handleWheel}
      role="slider"
      aria-valuemin={0}
      aria-valuemax={100}
      aria-valuenow={Math.round(pct)}
      style={{
        width,
        height: 20,
        display: "flex",
        alignItems: "center",
        cursor: "pointer",
        opacity: muted ? 0.45 : 1,
        touchAction: "none",
      }}
    >
      <div
        style={{
          position: "relative",
          width: "100%",
          height: 6,
          borderRadius: 999,
          background: "var(--slider-track)",
          overflow: "visible",
        }}
      >
        <div
          style={{
            width: `${pct}%`,
            height: "100%",
            borderRadius: 999,
            background: "var(--accent)",
            transition: dragging ? "none" : "width 60ms linear",
          }}
        />
        <div
          style={{
            position: "absolute",
            left: `calc(${pct}% - 7px)`,
            top: "50%",
            transform: "translateY(-50%)",
            width: 14,
            height: 14,
            borderRadius: "50%",
            background: "#ffffff",
            boxShadow: "0 1px 4px rgba(0,0,0,0.35)",
            border: "0.5px solid rgba(0,0,0,0.15)",
            pointerEvents: "none",
          }}
        />
      </div>
    </div>
  );
};
