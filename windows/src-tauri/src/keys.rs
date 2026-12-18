use crate::audio::wasapi;
use crate::engine::{
    apply_default_device_step, build_snapshot, show_hud, toggle_default_device_mute, SharedEngine,
};
use crate::models::{AudioApp, HudPayload, ShortcutAction, VolumeMapping};
use tauri::{AppHandle, Manager};

/// Resolves which app should receive global App Volume Up/Down/Mute hotkeys.
/// Mirrors `TargetAppResolver.swift`:
/// 1. Currently audible app (highest peak level > 0.002, not muted)
/// 2. Else the foreground window's process if it has an active audio session
pub fn resolve_target_app(apps: &[AudioApp]) -> Option<AudioApp> {
    if let Some(audible) = apps
        .iter()
        .filter(|a| a.is_active && !a.muted && a.peak_level > 0.002)
        .max_by(|a, b| {
            a.peak_level
                .partial_cmp(&b.peak_level)
                .unwrap_or(std::cmp::Ordering::Equal)
        })
    {
        return Some(audible.clone());
    }

    let fg_pid = foreground_pid();
    if fg_pid != 0 {
        if let Some(fg_app) = apps.iter().find(|a| a.pid == fg_pid) {
            return Some(fg_app.clone());
        }
    }

    apps.iter().find(|a| a.is_active).cloned()
}

pub fn handle_shortcut_action(app: &AppHandle, engine: &SharedEngine, action: ShortcutAction) {
    match action {
        ShortcutAction::TogglePopup => {
            if let Some(win) = app.get_webview_window("main") {
                if win.is_visible().unwrap_or(false) {
                    let _ = win.hide();
                } else {
                    crate::position_and_show_popup(app, &win);
                }
            }
        }
        ShortcutAction::TargetAppVolumeUp | ShortcutAction::TargetAppVolumeDown => {
            let mut guard = engine.lock();
            let step = guard.settings.app_settings.volume_hotkey_step.slider_delta();
            let delta = if action == ShortcutAction::TargetAppVolumeUp {
                step
            } else {
                -step
            };
            let snap = build_snapshot(&mut guard);
            let Some(target) = resolve_target_app(&snap.apps) else {
                return;
            };
            let current_slider = VolumeMapping::gain_to_slider(target.volume);
            let next_slider = (current_slider + delta).clamp(0.0, 1.0);
            let next_gain = VolumeMapping::slider_to_gain(next_slider);
            let next_muted = if delta > 0.0 && target.muted && next_slider > 0.001 {
                false
            } else {
                target.muted
            };

            guard.settings.app_volumes.insert(target.id.clone(), next_gain);
            guard.settings.app_mutes.insert(target.id.clone(), next_muted);
            guard.save();
            let hud_style = guard.settings.app_settings.hud_style;
            let appearance = guard.settings.app_settings.appearance;
            drop(guard);

            let _ = wasapi::set_app_volume(&target.id, next_gain);
            let _ = wasapi::set_app_mute(&target.id, next_muted);

            show_hud(
                app,
                HudPayload {
                    slider_fraction: next_slider,
                    muted: next_muted,
                    device_name: target.name,
                    style: hud_style,
                    appearance,
                },
            );
        }
        ShortcutAction::TargetAppMuteToggle => {
            let mut guard = engine.lock();
            let snap = build_snapshot(&mut guard);
            let Some(target) = resolve_target_app(&snap.apps) else {
                return;
            };
            let next_muted = !target.muted;
            let slider = VolumeMapping::gain_to_slider(target.volume);
            guard.settings.app_mutes.insert(target.id.clone(), next_muted);
            guard.save();
            let hud_style = guard.settings.app_settings.hud_style;
            let appearance = guard.settings.app_settings.appearance;
            drop(guard);

            let _ = wasapi::set_app_mute(&target.id, next_muted);

            show_hud(
                app,
                HudPayload {
                    slider_fraction: slider,
                    muted: next_muted,
                    device_name: target.name,
                    style: hud_style,
                    appearance,
                },
            );
        }
    }
}

#[cfg(windows)]
fn foreground_pid() -> u32 {
    use windows::Win32::UI::WindowsAndMessaging::{GetForegroundWindow, GetWindowThreadProcessId};
    unsafe {
        let hwnd = GetForegroundWindow();
        if hwnd.0.is_null() {
            return 0;
        }
        let mut pid = 0u32;
        GetWindowThreadProcessId(hwnd, Some(&mut pid));
        pid
    }
}

#[cfg(not(windows))]
fn foreground_pid() -> u32 {
    0
}

#[cfg(windows)]
pub fn start_media_key_hook(app: AppHandle, engine: SharedEngine) {
    use once_cell::sync::OnceCell;
    use windows::Win32::Foundation::{LPARAM, LRESULT, WPARAM};
    use windows::Win32::UI::Input::KeyboardAndMouse::{
        VK_VOLUME_DOWN, VK_VOLUME_MUTE, VK_VOLUME_UP,
    };
    use windows::Win32::UI::WindowsAndMessaging::{
        CallNextHookEx, DispatchMessageW, GetMessageW, SetWindowsHookExW, TranslateMessage,
        HHOOK, KBDLLHOOKSTRUCT, MSG, WH_KEYBOARD_LL, WM_KEYDOWN, WM_SYSKEYDOWN,
    };

    struct HookCtx {
        app: AppHandle,
        engine: SharedEngine,
    }
    static HOOK_CTX: OnceCell<HookCtx> = OnceCell::new();
    let _ = HOOK_CTX.set(HookCtx { app, engine });

    unsafe extern "system" fn ll_keyboard_proc(
        code: i32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        if code >= 0 && (wparam.0 as u32 == WM_KEYDOWN || wparam.0 as u32 == WM_SYSKEYDOWN) {
            let kb = &*(lparam.0 as *const KBDLLHOOKSTRUCT);
            let vk = kb.vkCode as u16;
            if vk == VK_VOLUME_UP.0 || vk == VK_VOLUME_DOWN.0 || vk == VK_VOLUME_MUTE.0 {
                if let Some(ctx) = HOOK_CTX.get() {
                    let (enabled, step) = {
                        let guard = ctx.engine.lock();
                        (
                            guard.settings.app_settings.media_key_control_enabled,
                            guard.settings.app_settings.volume_hotkey_step.slider_delta(),
                        )
                    };
                    if enabled {
                        let app_handle = ctx.app.clone();
                        let eng = ctx.engine.clone();
                        std::thread::spawn(move || {
                            if vk == VK_VOLUME_UP.0 {
                                apply_default_device_step(&app_handle, &eng, step);
                            } else if vk == VK_VOLUME_DOWN.0 {
                                apply_default_device_step(&app_handle, &eng, -step);
                            } else if vk == VK_VOLUME_MUTE.0 {
                                toggle_default_device_mute(&app_handle, &eng);
                            }
                        });
                        // Swallow the key so Windows doesn't show the duplicate stock OSD
                        return LRESULT(1);
                    }
                }
            }
        }
        CallNextHookEx(HHOOK::default(), code, wparam, lparam)
    }

    std::thread::spawn(move || unsafe {
        let Ok(_hook) = SetWindowsHookExW(WH_KEYBOARD_LL, Some(ll_keyboard_proc), None, 0) else {
            return;
        };
        let mut msg = MSG::default();
        while GetMessageW(&mut msg, None, 0, 0).as_bool() {
            let _ = TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    });
}

#[cfg(not(windows))]
pub fn start_media_key_hook(_app: AppHandle, _engine: SharedEngine) {}
