export type VolumeControlTier = "hardware" | "ddc" | "software";
export type MenuBarIconStyle = "Default" | "Speaker" | "Device" | "Waveform" | "Equalizer";
export type HUDStyle = "tahoe" | "classic";
export type AppearancePreference = "system" | "light" | "dark";
export type MenuBarPopupSize = "compact" | "comfortable" | "spacious";
export type VolumeHotkeyStep = "coarse" | "normal" | "fine" | "extraFine";

export interface AppSettings {
  launchAtLogin: boolean;
  menuBarIconStyle: MenuBarIconStyle;
  defaultNewAppVolume: number;
  lockInputDevice: boolean;
  showDeviceDisconnectAlerts: boolean;
  hudStyle: HUDStyle;
  mediaKeyControlEnabled: boolean;
  volumeHotkeyStep: VolumeHotkeyStep;
  customShortcuts: Record<string, string>;
  appearance: AppearancePreference;
  popupSize: MenuBarPopupSize;
}

export interface PinnedAppInfo {
  persistenceIdentifier: string;
  displayName: string;
  executablePath: string | null;
}

export interface IgnoredAppInfo {
  persistenceIdentifier: string;
  displayName: string;
  executablePath: string | null;
}

export interface PersistedSettings {
  version: number;
  appVolumes: Record<string, number>;
  appMutes: Record<string, boolean>;
  appDeviceRouting: Record<string, string>;
  appSettings: AppSettings;
  pinnedApps: string[];
  ignoredApps: string[];
  outputDevicePriority: string[];
  inputDevicePriority: string[];
  hiddenOutputDeviceUIDs: string[];
  hiddenInputDeviceUIDs: string[];
  deviceVolumeTierOverride: Record<string, VolumeControlTier>;
  deviceIconOverrides: Record<string, string>;
}

export interface DeviceInspectorInfo {
  transportLabel: string;
  sampleRate: number;
  formatLabel: string | null;
  uid: string;
}

export interface AudioDevice {
  uid: string;
  name: string;
  isInput: boolean;
  isDefault: boolean;
  isCommunicationsDefault: boolean;
  volume: number;
  muted: boolean;
  controlTier: VolumeControlTier;
  hasDdc: boolean;
  iconName: string;
  hidden: boolean;
  inspector: DeviceInspectorInfo;
}

export interface AudioApp {
  id: string;
  pid: number;
  name: string;
  executablePath: string | null;
  volume: number;
  muted: boolean;
  peakLevel: number;
  isActive: boolean;
  isPinned: boolean;
  isIgnored: boolean;
  routedDeviceUid: string | null;
}

export interface FineTuneSnapshot {
  apps: AudioApp[];
  inactivePinnedApps: AudioApp[];
  ignoredApps: IgnoredAppInfo[];
  outputDevices: AudioDevice[];
  inputDevices: AudioDevice[];
  defaultOutputUid: string | null;
  defaultInputUid: string | null;
  settings: PersistedSettings;
  perAppRoutingSupported: boolean;
}

export interface HudPayload {
  sliderFraction: number;
  muted: boolean;
  deviceName: string;
  style: HUDStyle;
  appearance: AppearancePreference;
}

export const POPUP_DIMENSIONS: Record<
  MenuBarPopupSize,
  { width: number; padding: number; maxContentHeight: number }
> = {
  compact: { width: 470, padding: 12, maxContentHeight: 500 },
  comfortable: { width: 510, padding: 16, maxContentHeight: 590 },
  spacious: { width: 560, padding: 20, maxContentHeight: 670 },
};

export const VOLUME_STEP_DELTAS: Record<VolumeHotkeyStep, { delta: number; label: string }> = {
  coarse: { delta: 1 / 8, label: "Coarse (12.5%)" },
  normal: { delta: 1 / 16, label: "Normal (6.25%)" },
  fine: { delta: 1 / 32, label: "Fine (3.13%)" },
  extraFine: { delta: 1 / 64, label: "Extra-Fine (1.56%)" },
};
