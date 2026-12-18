import { invoke } from "@tauri-apps/api/core";
import {
  AppSettings,
  FineTuneSnapshot,
  VolumeControlTier,
} from "../types/finetune";

const isTauri = () =>
  typeof window !== "undefined" && "__TAURI_INTERNALS__" in window;

const MOCK_SNAPSHOT: FineTuneSnapshot = {
  apps: [
    {
      id: "c:\\program files\\brave\\brave.exe",
      pid: 4120,
      name: "Brave Browser",
      executablePath: "C:\\Program Files\\Brave\\brave.exe",
      volume: 0.64,
      muted: false,
      peakLevel: 0.42,
      isActive: true,
      isPinned: true,
      isIgnored: false,
      routedDeviceUid: "dev-headphones",
    },
    {
      id: "c:\\users\\amit\\appdata\\roaming\\spotify\\spotify.exe",
      pid: 8812,
      name: "Spotify",
      executablePath: "C:\\Users\\amit\\AppData\\Roaming\\Spotify\\Spotify.exe",
      volume: 0.49,
      muted: false,
      peakLevel: 0.28,
      isActive: true,
      isPinned: false,
      isIgnored: false,
      routedDeviceUid: null,
    },
  ],
  inactivePinnedApps: [],
  ignoredApps: [],
  outputDevices: [
    {
      uid: "dev-headphones",
      name: "Sony WH-1000XM5",
      isInput: false,
      isDefault: true,
      isCommunicationsDefault: true,
      volume: 0.72,
      muted: false,
      controlTier: "hardware",
      hasDdc: false,
      iconName: "headphones",
      hidden: false,
      inspector: {
        transportLabel: "Bluetooth",
        sampleRate: 48000,
        formatLabel: "16-bit PCM",
        uid: "dev-headphones",
      },
    },
    {
      uid: "dev-monitor",
      name: "LG UltraGear (NVIDIA High Definition Audio)",
      isInput: false,
      isDefault: false,
      isCommunicationsDefault: false,
      volume: 0.5,
      muted: false,
      controlTier: "ddc",
      hasDdc: true,
      iconName: "monitor",
      hidden: false,
      inspector: {
        transportLabel: "HDMI / DisplayPort",
        sampleRate: 48000,
        formatLabel: "24-bit PCM",
        uid: "dev-monitor",
      },
    },
  ],
  inputDevices: [
    {
      uid: "dev-mic",
      name: "Microphone Array (Realtek Audio)",
      isInput: true,
      isDefault: true,
      isCommunicationsDefault: true,
      volume: 0.85,
      muted: false,
      controlTier: "hardware",
      hasDdc: false,
      iconName: "mic",
      hidden: false,
      inspector: {
        transportLabel: "Built-in",
        sampleRate: 48000,
        formatLabel: "24-bit PCM",
        uid: "dev-mic",
      },
    },
  ],
  defaultOutputUid: "dev-headphones",
  defaultInputUid: "dev-mic",
  perAppRoutingSupported: true,
  settings: {
    version: 1,
    appVolumes: {},
    appMutes: {},
    appDeviceRouting: {},
    pinnedApps: ["c:\\program files\\brave\\brave.exe"],
    ignoredApps: [],
    outputDevicePriority: ["dev-headphones", "dev-monitor"],
    inputDevicePriority: ["dev-mic"],
    hiddenOutputDeviceUIDs: [],
    hiddenInputDeviceUIDs: [],
    deviceVolumeTierOverride: {},
    deviceIconOverrides: {},
    appSettings: {
      launchAtLogin: false,
      menuBarIconStyle: "Default",
      defaultNewAppVolume: 1.0,
      lockInputDevice: true,
      showDeviceDisconnectAlerts: true,
      hudStyle: "tahoe",
      mediaKeyControlEnabled: true,
      volumeHotkeyStep: "normal",
      customShortcuts: {
        togglePopup: "Alt+Shift+F",
        frontmostAppVolumeUp: "Alt+Shift+Up",
        frontmostAppVolumeDown: "Alt+Shift+Down",
        frontmostAppMuteToggle: "Alt+Shift+M",
      },
      appearance: "system",
      popupSize: "comfortable",
    },
  },
};

export const api = {
  async getSnapshot(): Promise<FineTuneSnapshot> {
    if (!isTauri()) return structuredClone(MOCK_SNAPSHOT);
    return invoke<FineTuneSnapshot>("get_snapshot");
  },
  async setAppVolume(appId: string, volume: number): Promise<void> {
    if (!isTauri()) return;
    await invoke("set_app_volume", { appId, volume });
  },
  async setAppMute(appId: string, muted: boolean): Promise<void> {
    if (!isTauri()) return;
    await invoke("set_app_mute", { appId, muted });
  },
  async setAppDevice(appId: string, pid: number, deviceUid: string | null): Promise<void> {
    if (!isTauri()) return;
    await invoke("set_app_device", { appId, pid, deviceUid });
  },
  async setDeviceVolume(deviceUid: string, volume: number, tier: VolumeControlTier): Promise<void> {
    if (!isTauri()) return;
    await invoke("set_device_volume", { deviceUid, volume, tier });
  },
  async setDeviceMute(deviceUid: string, muted: boolean, tier: VolumeControlTier): Promise<void> {
    if (!isTauri()) return;
    await invoke("set_device_mute", { deviceUid, muted, tier });
  },
  async setDefaultDevice(deviceUid: string, isInput: boolean): Promise<void> {
    if (!isTauri()) return;
    await invoke("set_default_device", { deviceUid, isInput });
  },
  async setDevicePriorityOrder(isInput: boolean, orderedUids: string[]): Promise<void> {
    if (!isTauri()) return;
    await invoke("set_device_priority_order", { isInput, orderedUids });
  },
  async toggleDeviceHidden(deviceUid: string, isInput: boolean, hidden: boolean): Promise<void> {
    if (!isTauri()) return;
    await invoke("toggle_device_hidden", { deviceUid, isInput, hidden });
  },
  async setDeviceTierOverride(deviceUid: string, tier: VolumeControlTier | null): Promise<void> {
    if (!isTauri()) return;
    await invoke("set_device_tier_override", { deviceUid, tier });
  },
  async setAppPinned(
    appId: string,
    displayName: string,
    executablePath: string | null,
    pinned: boolean
  ): Promise<void> {
    if (!isTauri()) return;
    await invoke("set_app_pinned", { appId, displayName, executablePath, pinned });
  },
  async setAppIgnored(
    appId: string,
    displayName: string,
    executablePath: string | null,
    ignored: boolean
  ): Promise<void> {
    if (!isTauri()) return;
    await invoke("set_app_ignored", { appId, displayName, executablePath, ignored });
  },
  async updateAppSettings(appSettings: AppSettings): Promise<void> {
    if (!isTauri()) return;
    await invoke("update_app_settings", { appSettings });
  },
  async resetAllSettings(): Promise<FineTuneSnapshot> {
    if (!isTauri()) return structuredClone(MOCK_SNAPSHOT);
    return invoke<FineTuneSnapshot>("reset_all_settings");
  },
  async openSettingsWindow(): Promise<void> {
    if (!isTauri()) return;
    await invoke("open_settings_window");
  },
  async previewHud(): Promise<void> {
    if (!isTauri()) return;
    await invoke("preview_hud");
  },
};
