use crate::audio::{ddc, policy_config, priority, wasapi};
use crate::models::{
    AppSettings, AudioApp, FineTuneSnapshot, HudPayload, IgnoredAppInfo,
    PersistedSettings, PinnedAppInfo, VolumeControlTier, VolumeMapping,
};
use crate::settings::SettingsStore;
use parking_lot::Mutex;
use std::collections::HashSet;
use std::sync::Arc;
use tauri::{AppHandle, Emitter, Manager};

pub struct EngineState {
    pub settings: PersistedSettings,
    store: SettingsStore,
    last_output_uids: HashSet<String>,
    last_input_uids: HashSet<String>,
    last_default_output_uid: Option<String>,
}

impl EngineState {
    pub fn new() -> Self {
        let store = SettingsStore::new();
        let settings = store.load();
        Self {
            settings,
            store,
            last_output_uids: HashSet::new(),
            last_input_uids: HashSet::new(),
            last_default_output_uid: None,
        }
    }

    pub fn save(&self) {
        let _ = self.store.save(&self.settings);
    }
}

pub type SharedEngine = Arc<Mutex<EngineState>>;

pub fn build_snapshot(state: &mut EngineState) -> FineTuneSnapshot {
    let mut raw_outputs = wasapi::enumerate_devices(false);
    let mut raw_inputs = wasapi::enumerate_devices(true);
    let ddc_monitors = ddc::probe_monitors();

    // Register any newly discovered devices in priority lists (matching AudioEngine.registerNewDevicesInPriority)
    for dev in &raw_outputs {
        if !state.settings.output_device_priority.contains(&dev.uid) {
            state.settings.output_device_priority.push(dev.uid.clone());
        }
    }
    for dev in &raw_inputs {
        if !state.settings.input_device_priority.contains(&dev.uid) {
            state.settings.input_device_priority.push(dev.uid.clone());
        }
    }

    // Auto-switch on output connect / fallback on disconnect
    let current_out_uids: HashSet<String> = raw_outputs.iter().map(|d| d.uid.clone()).collect();
    if !state.last_output_uids.is_empty() && current_out_uids != state.last_output_uids {
        if let Some(best) =
            priority::resolve_highest_priority(&state.settings.output_device_priority, &raw_outputs, None)
        {
            let best_uid = best.uid.clone();
            let current_default = raw_outputs.iter().find(|d| d.is_default).map(|d| d.uid.as_str());
            if current_default != Some(best_uid.as_str()) {
                let _ = policy_config::set_default_endpoint(&best_uid);
                raw_outputs = wasapi::enumerate_devices(false);
            }
        }
    }
    state.last_output_uids = current_out_uids;

    // Input device lock: if enabled and preferred input exists, keep it locked
    let current_in_uids: HashSet<String> = raw_inputs.iter().map(|d| d.uid.clone()).collect();
    if state.settings.app_settings.lock_input_device
        && !state.last_input_uids.is_empty()
        && current_in_uids != state.last_input_uids
    {
        if let Some(preferred) = state.settings.preferred_input_device_uid.clone() {
            if current_in_uids.contains(&preferred) {
                let _ = policy_config::set_default_endpoint(&preferred);
                raw_inputs = wasapi::enumerate_devices(true);
            }
        }
    }
    state.last_input_uids = current_in_uids;

    let mut default_output_uid = None;
    for dev in &mut raw_outputs {
        if dev.is_default {
            default_output_uid = Some(dev.uid.clone());
            state.last_default_output_uid = Some(dev.uid.clone());
        }
        dev.hidden = state.settings.hidden_output_device_uids.contains(&dev.uid);
        if let Some(icon) = state.settings.device_icon_overrides.get(&dev.uid) {
            dev.icon_name = icon.clone();
        }
        if let Some(&tier) = state.settings.device_volume_tier_override.get(&dev.uid) {
            dev.control_tier = tier;
        } else if dev.has_ddc && !ddc_monitors.is_empty() {
            dev.control_tier = VolumeControlTier::Ddc;
            if let Some(&v) = state.settings.ddc_volumes.get(&dev.uid) {
                dev.volume = (v as f32 / 100.0).clamp(0.0, 1.0);
            }
            if let Some(&m) = state.settings.ddc_mute_states.get(&dev.uid) {
                dev.muted = m;
            }
        }
    }

    let mut default_input_uid = None;
    for dev in &mut raw_inputs {
        if dev.is_default {
            default_input_uid = Some(dev.uid.clone());
        }
        dev.hidden = state.settings.hidden_input_device_uids.contains(&dev.uid);
        if let Some(icon) = state.settings.device_icon_overrides.get(&dev.uid) {
            dev.icon_name = icon.clone();
        }
    }

    let output_devices =
        priority::sort_by_priority(raw_outputs, &state.settings.output_device_priority);
    let input_devices =
        priority::sort_by_priority(raw_inputs, &state.settings.input_device_priority);

    let active_raw = wasapi::enumerate_active_apps();
    let mut apps = Vec::new();
    let mut seen_ids = HashSet::new();

    for mut app in active_raw {
        seen_ids.insert(app.id.clone());
        let is_ignored = state.settings.ignored_apps.contains(&app.id);
        let is_pinned = state.settings.pinned_apps.contains(&app.id);
        app.is_ignored = is_ignored;
        app.is_pinned = is_pinned;

        // Apply saved per-app volume/mute if we have overrides stored and app isn't ignored
        if !is_ignored {
            if let Some(&saved_vol) = state.settings.app_volumes.get(&app.id) {
                if (app.volume - saved_vol).abs() > 0.01 {
                    let _ = wasapi::set_app_volume(&app.id, saved_vol);
                    app.volume = saved_vol;
                }
            }
            if let Some(&saved_mute) = state.settings.app_mutes.get(&app.id) {
                if app.muted != saved_mute {
                    let _ = wasapi::set_app_mute(&app.id, saved_mute);
                    app.muted = saved_mute;
                }
            }
            if let Some(routed) = state.settings.app_device_routing.get(&app.id) {
                app.routed_device_uid = Some(routed.clone());
            }
        }

        if !is_ignored {
            apps.push(app);
        }
    }

    let mut inactive_pinned_apps = Vec::new();
    for (id, info) in &state.settings.pinned_app_info {
        if seen_ids.contains(id) || state.settings.ignored_apps.contains(id) {
            continue;
        }
        inactive_pinned_apps.push(AudioApp {
            id: id.clone(),
            pid: 0,
            name: info.display_name.clone(),
            executable_path: info.executable_path.clone(),
            volume: *state
                .settings
                .app_volumes
                .get(id)
                .unwrap_or(&state.settings.app_settings.default_new_app_volume),
            muted: *state.settings.app_mutes.get(id).unwrap_or(&false),
            peak_level: 0.0,
            is_active: false,
            is_pinned: true,
            is_ignored: false,
            routed_device_uid: state.settings.app_device_routing.get(id).cloned(),
        });
    }
    inactive_pinned_apps.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));

    let mut ignored_apps: Vec<IgnoredAppInfo> =
        state.settings.ignored_app_info.values().cloned().collect();
    ignored_apps.sort_by(|a, b| a.display_name.to_lowercase().cmp(&b.display_name.to_lowercase()));

    FineTuneSnapshot {
        apps,
        inactive_pinned_apps,
        ignored_apps,
        output_devices,
        input_devices,
        default_output_uid,
        default_input_uid,
        settings: state.settings.clone(),
        per_app_routing_supported: policy_config::is_per_app_routing_supported(),
    }
}

pub fn show_hud(app: &AppHandle, payload: HudPayload) {
    if let Some(main_win) = app.get_webview_window("main") {
        if main_win.is_visible().unwrap_or(false) {
            return;
        }
    }
    let Some(hud) = app.get_webview_window("hud") else {
        return;
    };
    let (w, h) = match payload.style {
        crate::models::HUDStyle::Tahoe => (308.0, 80.0),
        crate::models::HUDStyle::Classic => (208.0, 208.0),
    };
    let _ = hud.set_size(tauri::Size::Logical(tauri::LogicalSize::new(w, h)));

    if let Ok(Some(monitor)) = hud.primary_monitor() {
        let size = monitor.size();
        let scale = monitor.scale_factor();
        let sw = size.width as f64 / scale;
        let sh = size.height as f64 / scale;
        let (x, y) = match payload.style {
            crate::models::HUDStyle::Tahoe => (sw - w - 24.0, 24.0),
            crate::models::HUDStyle::Classic => ((sw - w) / 2.0, sh - h - 96.0),
        };
        let _ = hud.set_position(tauri::Position::Logical(tauri::LogicalPosition::new(x, y)));
    }

    let _ = hud.emit("hud-update", &payload);
    let _ = hud.show();
}

pub fn apply_default_device_step(app: &AppHandle, engine: &SharedEngine, delta_slider: f32) {
    let mut guard = engine.lock();
    let snap = build_snapshot(&mut guard);
    let Some(default_uid) = snap.default_output_uid else {
        return;
    };
    let Some(dev) = snap.output_devices.iter().find(|d| d.uid == default_uid) else {
        return;
    };

    let current_slider = VolumeMapping::slider_fraction_for_system(dev.volume, dev.control_tier);
    let next_slider = (current_slider + delta_slider).clamp(0.0, 1.0);
    let next_gain = VolumeMapping::system_gain_for_slider(next_slider, dev.control_tier);
    let next_muted = if delta_slider > 0.0 && dev.muted && next_slider > 0.001 {
        false
    } else if next_slider <= 0.001 {
        true
    } else {
        dev.muted
    };

    drop(guard);
    let _ = set_device_volume_internal(engine, &default_uid, next_gain, dev.control_tier);
    let _ = set_device_mute_internal(engine, &default_uid, next_muted, dev.control_tier);

    let guard = engine.lock();
    show_hud(
        app,
        HudPayload {
            slider_fraction: next_slider,
            muted: next_muted,
            device_name: dev.name.clone(),
            style: guard.settings.app_settings.hud_style,
            appearance: guard.settings.app_settings.appearance,
        },
    );
}

pub fn toggle_default_device_mute(app: &AppHandle, engine: &SharedEngine) {
    let mut guard = engine.lock();
    let snap = build_snapshot(&mut guard);
    let Some(default_uid) = snap.default_output_uid else {
        return;
    };
    let Some(dev) = snap.output_devices.iter().find(|d| d.uid == default_uid) else {
        return;
    };
    let next_muted = !dev.muted;
    let slider = VolumeMapping::slider_fraction_for_system(dev.volume, dev.control_tier);
    drop(guard);

    let _ = set_device_mute_internal(engine, &default_uid, next_muted, dev.control_tier);
    let guard = engine.lock();
    show_hud(
        app,
        HudPayload {
            slider_fraction: slider,
            muted: next_muted,
            device_name: dev.name.clone(),
            style: guard.settings.app_settings.hud_style,
            appearance: guard.settings.app_settings.appearance,
        },
    );
}

pub fn set_device_volume_internal(
    engine: &SharedEngine,
    uid: &str,
    gain: f32,
    tier: VolumeControlTier,
) -> Result<(), String> {
    let clamped = gain.clamp(0.0, 1.0);
    match tier {
        VolumeControlTier::Ddc => {
            let pct = (clamped * 100.0).round() as u32;
            let monitors = ddc::probe_monitors();
            if let Some(first) = monitors.first() {
                ddc::set_monitor_volume(first.index, pct);
            }
            let mut guard = engine.lock();
            guard.settings.ddc_volumes.insert(uid.to_string(), pct);
            guard.save();
            Ok(())
        }
        VolumeControlTier::Hardware | VolumeControlTier::Software => {
            wasapi::set_device_volume(uid, clamped)
        }
    }
}

pub fn set_device_mute_internal(
    engine: &SharedEngine,
    uid: &str,
    muted: bool,
    tier: VolumeControlTier,
) -> Result<(), String> {
    match tier {
        VolumeControlTier::Ddc => {
            let mut guard = engine.lock();
            if muted {
                let current = *guard.settings.ddc_volumes.get(uid).unwrap_or(&50);
                guard.settings.ddc_saved_volumes.insert(uid.to_string(), current);
                guard.settings.ddc_volumes.insert(uid.to_string(), 0);
                if let Some(first) = ddc::probe_monitors().first() {
                    ddc::set_monitor_volume(first.index, 0);
                }
            } else {
                let restored = *guard.settings.ddc_saved_volumes.get(uid).unwrap_or(&50);
                guard.settings.ddc_volumes.insert(uid.to_string(), restored);
                if let Some(first) = ddc::probe_monitors().first() {
                    ddc::set_monitor_volume(first.index, restored);
                }
            }
            guard.settings.ddc_mute_states.insert(uid.to_string(), muted);
            guard.save();
            Ok(())
        }
        VolumeControlTier::Hardware | VolumeControlTier::Software => {
            wasapi::set_device_mute(uid, muted)
        }
    }
}

// MARK: - Tauri Commands

#[tauri::command]
pub fn get_snapshot(engine: tauri::State<'_, SharedEngine>) -> FineTuneSnapshot {
    let mut guard = engine.lock();
    build_snapshot(&mut guard)
}

#[tauri::command]
pub fn set_app_volume(
    engine: tauri::State<'_, SharedEngine>,
    app_id: String,
    volume: f32,
) -> Result<(), String> {
    let clamped = volume.clamp(0.0, 1.0);
    wasapi::set_app_volume(&app_id, clamped)?;
    let mut guard = engine.lock();
    guard.settings.app_volumes.insert(app_id, clamped);
    guard.save();
    Ok(())
}

#[tauri::command]
pub fn set_app_mute(
    engine: tauri::State<'_, SharedEngine>,
    app_id: String,
    muted: bool,
) -> Result<(), String> {
    wasapi::set_app_mute(&app_id, muted)?;
    let mut guard = engine.lock();
    guard.settings.app_mutes.insert(app_id, muted);
    guard.save();
    Ok(())
}

#[tauri::command]
pub fn set_app_device(
    engine: tauri::State<'_, SharedEngine>,
    app_id: String,
    pid: u32,
    device_uid: Option<String>,
) -> Result<(), String> {
    if pid > 0 {
        policy_config::set_app_output_endpoint(pid, device_uid.as_deref())?;
    }
    let mut guard = engine.lock();
    if let Some(uid) = device_uid {
        guard.settings.app_device_routing.insert(app_id, uid);
    } else {
        guard.settings.app_device_routing.remove(&app_id);
    }
    guard.save();
    Ok(())
}

#[tauri::command]
pub fn set_device_volume(
    engine: tauri::State<'_, SharedEngine>,
    device_uid: String,
    volume: f32,
    tier: VolumeControlTier,
) -> Result<(), String> {
    set_device_volume_internal(&engine, &device_uid, volume, tier)
}

#[tauri::command]
pub fn set_device_mute(
    engine: tauri::State<'_, SharedEngine>,
    device_uid: String,
    muted: bool,
    tier: VolumeControlTier,
) -> Result<(), String> {
    set_device_mute_internal(&engine, &device_uid, muted, tier)
}

#[tauri::command]
pub fn set_default_device(
    engine: tauri::State<'_, SharedEngine>,
    device_uid: String,
    is_input: bool,
) -> Result<(), String> {
    policy_config::set_default_endpoint(&device_uid)?;
    let mut guard = engine.lock();
    if is_input {
        guard.settings.preferred_input_device_uid = Some(device_uid.clone());
        guard.settings.locked_input_device_uid = Some(device_uid);
    } else {
        guard.last_default_output_uid = Some(device_uid);
    }
    guard.save();
    Ok(())
}

#[tauri::command]
pub fn set_device_priority_order(
    engine: tauri::State<'_, SharedEngine>,
    is_input: bool,
    ordered_uids: Vec<String>,
) {
    let mut guard = engine.lock();
    if is_input {
        guard.settings.input_device_priority = ordered_uids;
    } else {
        guard.settings.output_device_priority = ordered_uids;
    }
    guard.save();
}

#[tauri::command]
pub fn toggle_device_hidden(
    engine: tauri::State<'_, SharedEngine>,
    device_uid: String,
    is_input: bool,
    hidden: bool,
) {
    let mut guard = engine.lock();
    let set = if is_input {
        &mut guard.settings.hidden_input_device_uids
    } else {
        &mut guard.settings.hidden_output_device_uids
    };
    if hidden {
        set.insert(device_uid);
    } else {
        set.remove(&device_uid);
    }
    guard.save();
}

#[tauri::command]
pub fn set_device_tier_override(
    engine: tauri::State<'_, SharedEngine>,
    device_uid: String,
    tier: Option<VolumeControlTier>,
) {
    let mut guard = engine.lock();
    if let Some(t) = tier {
        guard.settings.device_volume_tier_override.insert(device_uid, t);
    } else {
        guard.settings.device_volume_tier_override.remove(&device_uid);
    }
    guard.save();
}

#[tauri::command]
pub fn set_app_pinned(
    engine: tauri::State<'_, SharedEngine>,
    app_id: String,
    display_name: String,
    executable_path: Option<String>,
    pinned: bool,
) {
    let mut guard = engine.lock();
    if pinned {
        guard.settings.pinned_apps.insert(app_id.clone());
        guard.settings.pinned_app_info.insert(
            app_id,
            PinnedAppInfo {
                persistence_identifier: display_name.clone(),
                display_name,
                executable_path,
            },
        );
    } else {
        guard.settings.pinned_apps.remove(&app_id);
        guard.settings.pinned_app_info.remove(&app_id);
    }
    guard.save();
}

#[tauri::command]
pub fn set_app_ignored(
    engine: tauri::State<'_, SharedEngine>,
    app_id: String,
    display_name: String,
    executable_path: Option<String>,
    ignored: bool,
) {
    let mut guard = engine.lock();
    if ignored {
        guard.settings.ignored_apps.insert(app_id.clone());
        guard.settings.ignored_app_info.insert(
            app_id,
            IgnoredAppInfo {
                persistence_identifier: display_name.clone(),
                display_name,
                executable_path,
            },
        );
    } else {
        guard.settings.ignored_apps.remove(&app_id);
        guard.settings.ignored_app_info.remove(&app_id);
    }
    guard.save();
}

#[tauri::command]
pub fn update_app_settings(
    app: AppHandle,
    engine: tauri::State<'_, SharedEngine>,
    app_settings: AppSettings,
) {
    let mut guard = engine.lock();
    guard.settings.app_settings = app_settings.clone();
    guard.save();
    drop(guard);

    if let Some(main_win) = app.get_webview_window("main") {
        let (w, h) = match app_settings.popup_size {
            crate::models::MenuBarPopupSize::Compact => (470.0, 580.0),
            crate::models::MenuBarPopupSize::Comfortable => (510.0, 680.0),
            crate::models::MenuBarPopupSize::Spacious => (560.0, 760.0),
        };
        let _ = main_win.set_size(tauri::Size::Logical(tauri::LogicalSize::new(w, h)));
    }
}

#[tauri::command]
pub fn reset_all_settings(engine: tauri::State<'_, SharedEngine>) -> FineTuneSnapshot {
    let mut guard = engine.lock();
    guard.settings = guard.store.reset();
    build_snapshot(&mut guard)
}

#[tauri::command]
pub fn open_settings_window(app: AppHandle) {
    if let Some(win) = app.get_webview_window("settings") {
        let _ = win.show();
        let _ = win.set_focus();
    }
}

#[tauri::command]
pub fn preview_hud(app: AppHandle, engine: tauri::State<'_, SharedEngine>) {
    let mut guard = engine.lock();
    let snap = build_snapshot(&mut guard);
    let dev_name = snap
        .output_devices
        .iter()
        .find(|d| d.is_default)
        .map(|d| d.name.clone())
        .unwrap_or_else(|| "Speakers".to_string());
    let payload = HudPayload {
        slider_fraction: 0.65,
        muted: false,
        device_name: dev_name,
        style: guard.settings.app_settings.hud_style,
        appearance: guard.settings.app_settings.appearance,
    };
    drop(guard);
    show_hud(&app, payload);
}
