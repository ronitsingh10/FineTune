use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum VolumeControlTier {
    Hardware,
    Ddc,
    Software,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MenuBarIconStyle {
    #[serde(rename = "Default")]
    Default,
    #[serde(rename = "Speaker")]
    Speaker,
    #[serde(rename = "Device")]
    Device,
    #[serde(rename = "Waveform")]
    Waveform,
    #[serde(rename = "Equalizer")]
    Equalizer,
}

impl Default for MenuBarIconStyle {
    fn default() -> Self {
        Self::Default
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum HUDStyle {
    Tahoe,
    Classic,
}

impl Default for HUDStyle {
    fn default() -> Self {
        Self::Tahoe
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AppearancePreference {
    System,
    Light,
    Dark,
}

impl Default for AppearancePreference {
    fn default() -> Self {
        Self::System
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MenuBarPopupSize {
    Compact,
    Comfortable,
    Spacious,
}

impl Default for MenuBarPopupSize {
    fn default() -> Self {
        Self::Comfortable
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum VolumeHotkeyStep {
    Coarse,
    Normal,
    Fine,
    ExtraFine,
}

impl Default for VolumeHotkeyStep {
    fn default() -> Self {
        Self::Normal
    }
}

impl VolumeHotkeyStep {
    pub fn slider_delta(self) -> f32 {
        match self {
            Self::Coarse => 1.0 / 8.0,
            Self::Normal => 1.0 / 16.0,
            Self::Fine => 1.0 / 32.0,
            Self::ExtraFine => 1.0 / 64.0,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ShortcutAction {
    TogglePopup,
    #[serde(rename = "frontmostAppVolumeUp")]
    TargetAppVolumeUp,
    #[serde(rename = "frontmostAppVolumeDown")]
    TargetAppVolumeDown,
    #[serde(rename = "frontmostAppMuteToggle")]
    TargetAppMuteToggle,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PinnedAppInfo {
    pub persistence_identifier: String,
    pub display_name: String,
    pub executable_path: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IgnoredAppInfo {
    pub persistence_identifier: String,
    pub display_name: String,
    pub executable_path: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppSettings {
    pub launch_at_login: bool,
    pub menu_bar_icon_style: MenuBarIconStyle,
    pub default_new_app_volume: f32,
    pub lock_input_device: bool,
    pub show_device_disconnect_alerts: bool,
    pub hud_style: HUDStyle,
    pub media_key_control_enabled: bool,
    pub volume_hotkey_step: VolumeHotkeyStep,
    pub custom_shortcuts: HashMap<String, String>,
    pub appearance: AppearancePreference,
    pub popup_size: MenuBarPopupSize,
}

impl Default for AppSettings {
    fn default() -> Self {
        Self {
            launch_at_login: false,
            menu_bar_icon_style: MenuBarIconStyle::Default,
            default_new_app_volume: 1.0,
            lock_input_device: true,
            show_device_disconnect_alerts: true,
            hud_style: HUDStyle::Tahoe,
            media_key_control_enabled: true,
            volume_hotkey_step: VolumeHotkeyStep::Normal,
            custom_shortcuts: HashMap::from([
                ("togglePopup".to_string(), "Alt+Shift+F".to_string()),
                ("frontmostAppVolumeUp".to_string(), "Alt+Shift+Up".to_string()),
                ("frontmostAppVolumeDown".to_string(), "Alt+Shift+Down".to_string()),
                ("frontmostAppMuteToggle".to_string(), "Alt+Shift+M".to_string()),
            ]),
            appearance: AppearancePreference::System,
            popup_size: MenuBarPopupSize::Comfortable,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PersistedSettings {
    pub version: u32,
    pub app_volumes: HashMap<String, f32>,
    pub app_mutes: HashMap<String, bool>,
    pub app_device_routing: HashMap<String, String>,
    pub app_settings: AppSettings,
    pub pinned_apps: HashSet<String>,
    pub pinned_app_info: HashMap<String, PinnedAppInfo>,
    pub ignored_apps: HashSet<String>,
    pub ignored_app_info: HashMap<String, IgnoredAppInfo>,
    pub output_device_priority: Vec<String>,
    pub input_device_priority: Vec<String>,
    pub hidden_output_device_uids: HashSet<String>,
    pub hidden_input_device_uids: HashSet<String>,
    pub device_volume_tier_override: HashMap<String, VolumeControlTier>,
    pub device_icon_overrides: HashMap<String, String>,
    pub ddc_volumes: HashMap<String, u32>,
    pub ddc_mute_states: HashMap<String, bool>,
    pub ddc_saved_volumes: HashMap<String, u32>,
    pub software_device_volumes: HashMap<String, f32>,
    pub software_device_mute_states: HashMap<String, bool>,
    pub locked_input_device_uid: Option<String>,
    pub preferred_input_device_uid: Option<String>,
}

impl Default for PersistedSettings {
    fn default() -> Self {
        Self {
            version: 1,
            app_volumes: HashMap::new(),
            app_mutes: HashMap::new(),
            app_device_routing: HashMap::new(),
            app_settings: AppSettings::default(),
            pinned_apps: HashSet::new(),
            pinned_app_info: HashMap::new(),
            ignored_apps: HashSet::new(),
            ignored_app_info: HashMap::new(),
            output_device_priority: Vec::new(),
            input_device_priority: Vec::new(),
            hidden_output_device_uids: HashSet::new(),
            hidden_input_device_uids: HashSet::new(),
            device_volume_tier_override: HashMap::new(),
            device_icon_overrides: HashMap::new(),
            ddc_volumes: HashMap::new(),
            ddc_mute_states: HashMap::new(),
            ddc_saved_volumes: HashMap::new(),
            software_device_volumes: HashMap::new(),
            software_device_mute_states: HashMap::new(),
            locked_input_device_uid: None,
            preferred_input_device_uid: None,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceInspectorInfo {
    pub transport_label: String,
    pub sample_rate: f64,
    pub format_label: Option<String>,
    pub uid: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AudioDevice {
    pub uid: String,
    pub name: String,
    pub is_input: bool,
    pub is_default: bool,
    pub is_communications_default: bool,
    pub volume: f32,
    pub muted: bool,
    pub control_tier: VolumeControlTier,
    pub has_ddc: bool,
    pub icon_name: String,
    pub hidden: bool,
    pub inspector: DeviceInspectorInfo,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AudioApp {
    pub id: String,
    pub pid: u32,
    pub name: String,
    pub executable_path: Option<String>,
    pub volume: f32,
    pub muted: bool,
    pub peak_level: f32,
    pub is_active: bool,
    pub is_pinned: bool,
    pub is_ignored: bool,
    pub routed_device_uid: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FineTuneSnapshot {
    pub apps: Vec<AudioApp>,
    pub inactive_pinned_apps: Vec<AudioApp>,
    pub ignored_apps: Vec<IgnoredAppInfo>,
    pub output_devices: Vec<AudioDevice>,
    pub input_devices: Vec<AudioDevice>,
    pub default_output_uid: Option<String>,
    pub default_input_uid: Option<String>,
    pub settings: PersistedSettings,
    pub per_app_routing_supported: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HudPayload {
    pub slider_fraction: f32,
    pub muted: bool,
    pub device_name: String,
    pub style: HUDStyle,
    pub appearance: AppearancePreference,
}

/// Square-law perceptual mapping matching FineTune/Models/VolumeMapping.swift.
pub struct VolumeMapping;

impl VolumeMapping {
    pub fn slider_to_gain(slider: f32) -> f32 {
        if slider <= 0.0 {
            return 0.0;
        }
        let t = slider.min(1.0);
        t * t
    }

    pub fn gain_to_slider(gain: f32) -> f32 {
        if gain <= 0.0 {
            return 0.0;
        }
        gain.min(1.0).sqrt()
    }

    pub fn slider_fraction_for_system(gain: f32, tier: VolumeControlTier) -> f32 {
        match tier {
            VolumeControlTier::Software => Self::gain_to_slider(gain),
            VolumeControlTier::Hardware | VolumeControlTier::Ddc => gain.clamp(0.0, 1.0),
        }
    }

    pub fn system_gain_for_slider(fraction: f32, tier: VolumeControlTier) -> f32 {
        match tier {
            VolumeControlTier::Software => Self::slider_to_gain(fraction),
            VolumeControlTier::Hardware | VolumeControlTier::Ddc => fraction.clamp(0.0, 1.0),
        }
    }
}
