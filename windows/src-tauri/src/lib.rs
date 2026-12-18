mod audio;
mod engine;
mod keys;
mod models;
mod settings;
mod url_handler;

use engine::{build_snapshot, EngineState, SharedEngine};
use models::ShortcutAction;
use parking_lot::Mutex;
use std::sync::Arc;
use std::time::Duration;
use tauri::{
    menu::{Menu, MenuItem},
    tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent},
    AppHandle, Emitter, Manager, WebviewWindow, WindowEvent,
};
use tauri_plugin_deep_link::DeepLinkExt;
use tauri_plugin_global_shortcut::{GlobalShortcutExt, Shortcut, ShortcutState};

pub fn position_and_show_popup(_app: &AppHandle, win: &WebviewWindow) {
    if let Ok(Some(monitor)) = win.primary_monitor() {
        let m_size = monitor.size();
        let scale = monitor.scale_factor();
        let sw = m_size.width as f64 / scale;
        let sh = m_size.height as f64 / scale;
        let w_size = win
            .outer_size()
            .map(|s| (s.width as f64 / scale, s.height as f64 / scale))
            .unwrap_or((510.0, 680.0));
        let x = (sw - w_size.0 - 14.0).max(8.0);
        let y = (sh - w_size.1 - 56.0).max(8.0);
        let _ = win.set_position(tauri::Position::Logical(tauri::LogicalPosition::new(x, y)));
    }
    let _ = win.show();
    let _ = win.set_focus();
}

fn register_default_shortcuts(app: &AppHandle, engine: &SharedEngine) {
    let shortcuts_map = {
        let guard = engine.lock();
        guard.settings.app_settings.custom_shortcuts.clone()
    };

    let bindings = [
        ("togglePopup", ShortcutAction::TogglePopup),
        ("frontmostAppVolumeUp", ShortcutAction::TargetAppVolumeUp),
        ("frontmostAppVolumeDown", ShortcutAction::TargetAppVolumeDown),
        ("frontmostAppMuteToggle", ShortcutAction::TargetAppMuteToggle),
    ];

    for (key, action) in bindings {
        if let Some(chord) = shortcuts_map.get(key) {
            if let Ok(parsed) = chord.parse::<Shortcut>() {
                let app_handle = app.clone();
                let eng = engine.clone();
                let _ = app.global_shortcut().on_shortcut(parsed, move |_app, _s, event| {
                    if event.state == ShortcutState::Pressed {
                        keys::handle_shortcut_action(&app_handle, &eng, action);
                    }
                });
            }
        }
    }
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let engine: SharedEngine = Arc::new(Mutex::new(EngineState::new()));
    let engine_for_setup = engine.clone();
    let engine_for_single_instance = engine.clone();

    tauri::Builder::default()
        .manage(engine.clone())
        .plugin(tauri_plugin_autostart::init(
            tauri_plugin_autostart::MacosLauncher::LaunchAgent,
            None,
        ))
        .plugin(tauri_plugin_notification::init())
        .plugin(tauri_plugin_global_shortcut::Builder::new().build())
        .plugin(tauri_plugin_deep_link::init())
        .plugin(tauri_plugin_single_instance::init(move |app, argv, _cwd| {
            for arg in argv {
                if arg.starts_with("finetune://") {
                    url_handler::handle_url(&arg, &engine_for_single_instance);
                }
            }
            if let Some(win) = app.get_webview_window("main") {
                if let Ok(snap) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    let mut g = engine_for_single_instance.lock();
                    build_snapshot(&mut g)
                })) {
                    let _ = win.emit("snapshot-update", snap);
                }
            }
        }))
        .invoke_handler(tauri::generate_handler![
            engine::get_snapshot,
            engine::set_app_volume,
            engine::set_app_mute,
            engine::set_app_device,
            engine::set_device_volume,
            engine::set_device_mute,
            engine::set_default_device,
            engine::set_device_priority_order,
            engine::toggle_device_hidden,
            engine::set_device_tier_override,
            engine::set_app_pinned,
            engine::set_app_ignored,
            engine::update_app_settings,
            engine::reset_all_settings,
            engine::open_settings_window,
            engine::preview_hud,
        ])
        .setup(move |app| {
            let handle = app.handle().clone();

            // Deep-link listener (`finetune://...`)
            let dl_engine = engine_for_setup.clone();
            app.deep_link().on_open_url(move |event| {
                for url in event.urls() {
                    url_handler::handle_url(url.as_str(), &dl_engine);
                }
            });

            // Build Tray Menu + Icon
            let open_item = MenuItem::with_id(app, "open", "Open FineTune", true, None::<&str>)?;
            let settings_item =
                MenuItem::with_id(app, "settings", "Settings…", true, None::<&str>)?;
            let quit_item = MenuItem::with_id(app, "quit", "Quit FineTune", true, None::<&str>)?;
            let tray_menu = Menu::with_items(app, &[&open_item, &settings_item, &quit_item])?;

            let mut tray_builder = TrayIconBuilder::with_id("finetune-tray")
                .menu(&tray_menu)
                .tooltip("FineTune — Per-App Audio Control")
                .show_menu_on_left_click(false)
                .on_menu_event(|app, event| match event.id.as_ref() {
                    "open" => {
                        if let Some(win) = app.get_webview_window("main") {
                            position_and_show_popup(app, &win);
                        }
                    }
                    "settings" => {
                        if let Some(win) = app.get_webview_window("settings") {
                            let _ = win.show();
                            let _ = win.set_focus();
                        }
                    }
                    "quit" => {
                        app.exit(0);
                    }
                    _ => {}
                })
                .on_tray_icon_event(|tray, event| {
                    if let TrayIconEvent::Click {
                        button: MouseButton::Left,
                        button_state: MouseButtonState::Up,
                        ..
                    } = event
                    {
                        let app = tray.app_handle();
                        if let Some(win) = app.get_webview_window("main") {
                            if win.is_visible().unwrap_or(false) {
                                let _ = win.hide();
                            } else {
                                position_and_show_popup(app, &win);
                            }
                        }
                    }
                });

            if let Some(icon) = app.default_window_icon().cloned() {
                tray_builder = tray_builder.icon(icon);
            }
            tray_builder.build(app)?;

            // Hide popup on focus loss; hide settings on close button instead of terminating
            if let Some(main_win) = app.get_webview_window("main") {
                let w = main_win.clone();
                main_win.on_window_event(move |event| {
                    if let WindowEvent::Focused(false) = event {
                        let _ = w.hide();
                    }
                });
            }
            if let Some(settings_win) = app.get_webview_window("settings") {
                let w = settings_win.clone();
                settings_win.on_window_event(move |event| {
                    if let WindowEvent::CloseRequested { api, .. } = event {
                        api.prevent_close();
                        let _ = w.hide();
                    }
                });
            }

            // Global hotkeys & Windows low-level media key hook
            register_default_shortcuts(&handle, &engine_for_setup);
            keys::start_media_key_hook(handle.clone(), engine_for_setup.clone());

            // Live snapshot / VU meter polling loop when popup is visible
            let poll_app = handle.clone();
            let poll_engine = engine_for_setup.clone();
            std::thread::spawn(move || loop {
                std::thread::sleep(Duration::from_millis(80));
                let visible = poll_app
                    .get_webview_window("main")
                    .and_then(|w| w.is_visible().ok())
                    .unwrap_or(false);
                if visible {
                    let snap = {
                        let mut guard = poll_engine.lock();
                        build_snapshot(&mut guard)
                    };
                    let _ = poll_app.emit("snapshot-update", snap);
                }
            });

            Ok(())
        })
        .run(tauri::generate_context!())
        .expect("error while running FineTune Windows");
}
