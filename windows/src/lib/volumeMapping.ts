import { VolumeControlTier } from "../types/finetune";

/**
 * Square-law perceptual volume mapping matching FineTune/Models/VolumeMapping.swift.
 * Used for per-app software gain sliders; hardware/DDC scalars are already audio-tapered.
 */
export function sliderToGain(slider: number): number {
  if (slider <= 0) return 0;
  const t = Math.min(slider, 1);
  return t * t;
}

export function gainToSlider(gain: number): number {
  if (gain <= 0) return 0;
  return Math.sqrt(Math.min(gain, 1));
}

export function sliderFractionForSystem(gain: number, tier: VolumeControlTier): number {
  if (tier === "software") {
    return gainToSlider(gain);
  }
  return Math.max(0, Math.min(1, gain));
}

export function systemGainForSlider(fraction: number, tier: VolumeControlTier): number {
  if (tier === "software") {
    return sliderToGain(fraction);
  }
  return Math.max(0, Math.min(1, fraction));
}
