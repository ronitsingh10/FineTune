use crate::audio::{policy_config, wasapi};
use crate::engine::{build_snapshot, SharedEngine};
use url::Url;

/// Handles `finetune://` automation URLs matching FineTune/Utilities/URLHandler.swift:
/// - `finetune://set-volumes?app=<name_or_id>&volume=<0..100>`
/// - `finetune://step-volume?app=<name_or_id>&delta=<-100..100>`
/// - `finetune://set-mute?app=<name_or_id>&muted=<true|false>`
/// - `finetune://toggle-mute?app=<name_or_id>`
/// - `finetune://set-device?app=<name_or_id>&device=<uid_or_name>`
/// - `finetune://reset`
pub fn handle_url(raw: &str, engine: &SharedEngine) {
    let Ok(url) = Url::parse(raw) else {
        return;
    };
    if url.scheme() != "finetune" {
        return;
    }

    let action = url.host_str().unwrap_or_default();
    let params: Vec<(String, String)> = url
        .query_pairs()
        .map(|(k, v)| (k.to_lowercase(), v.to_string()))
        .collect();

    match action {
        "set-volumes" => {
            let mut current_app: Option<String> = None;
            for (k, v) in &params {
                match k.as_str() {
                    "app" => current_app = Some(v.clone()),
                    "volume" => {
                        if let (Some(app_q), Ok(pct)) = (current_app.take(), v.parse::<i32>()) {
                            let gain = (pct.clamp(0, 100) as f32) / 100.0;
                            set_matching_app_volume(engine, &app_q, gain);
                        }
                    }
                    _ => {}
                }
            }
        }
        "step-volume" => {
            let app_q = find_param(&params, "app");
            let delta = find_param(&params, "delta").and_then(|v| v.parse::<f32>().ok());
            if let (Some(app_q), Some(d)) = (app_q, delta) {
                let mut guard = engine.lock();
                let snap = build_snapshot(&mut guard);
                if let Some(app) = find_app(&snap.apps, &app_q) {
                    let next = (app.volume + d / 100.0).clamp(0.0, 1.0);
                    let id = app.id.clone();
                    guard.settings.app_volumes.insert(id.clone(), next);
                    guard.save();
                    drop(guard);
                    let _ = wasapi::set_app_volume(&id, next);
                }
            }
        }
        "set-mute" => {
            if let (Some(app_q), Some(m_str)) =
                (find_param(&params, "app"), find_param(&params, "muted"))
            {
                let muted = matches!(m_str.to_lowercase().as_str(), "true" | "1" | "yes");
                let mut guard = engine.lock();
                let snap = build_snapshot(&mut guard);
                if let Some(app) = find_app(&snap.apps, &app_q) {
                    let id = app.id.clone();
                    guard.settings.app_mutes.insert(id.clone(), muted);
                    guard.save();
                    drop(guard);
                    let _ = wasapi::set_app_mute(&id, muted);
                }
            }
        }
        "toggle-mute" => {
            if let Some(app_q) = find_param(&params, "app") {
                let mut guard = engine.lock();
                let snap = build_snapshot(&mut guard);
                if let Some(app) = find_app(&snap.apps, &app_q) {
                    let next = !app.muted;
                    let id = app.id.clone();
                    guard.settings.app_mutes.insert(id.clone(), next);
                    guard.save();
                    drop(guard);
                    let _ = wasapi::set_app_mute(&id, next);
                }
            }
        }
        "set-device" => {
            if let (Some(app_q), Some(dev_q)) =
                (find_param(&params, "app"), find_param(&params, "device"))
            {
                let mut guard = engine.lock();
                let snap = build_snapshot(&mut guard);
                let target_uid = if dev_q.eq_ignore_ascii_case("default") {
                    None
                } else {
                    snap.output_devices
                        .iter()
                        .find(|d| {
                            d.uid.eq_ignore_ascii_case(&dev_q)
                                || d.name.to_lowercase().contains(&dev_q.to_lowercase())
                        })
                        .map(|d| d.uid.clone())
                };
                if let Some(app) = find_app(&snap.apps, &app_q) {
                    let id = app.id.clone();
                    let pid = app.pid;
                    if let Some(ref uid) = target_uid {
                        guard.settings.app_device_routing.insert(id, uid.clone());
                    } else {
                        guard.settings.app_device_routing.remove(&id);
                    }
                    guard.save();
                    drop(guard);
                    if pid > 0 {
                        let _ = policy_config::set_app_output_endpoint(pid, target_uid.as_deref());
                    }
                }
            }
        }
        "reset" => {
            let mut guard = engine.lock();
            for app_id in guard.settings.app_volumes.keys().cloned().collect::<Vec<_>>() {
                let _ = wasapi::set_app_volume(&app_id, 1.0);
                let _ = wasapi::set_app_mute(&app_id, false);
            }
            guard.settings.app_volumes.clear();
            guard.settings.app_mutes.clear();
            guard.settings.app_device_routing.clear();
            guard.save();
        }
        _ => {}
    }
}

fn find_param(params: &[(String, String)], key: &str) -> Option<String> {
    params
        .iter()
        .find(|(k, _)| k == key)
        .map(|(_, v)| v.clone())
}

fn find_app<'a>(apps: &'a [crate::models::AudioApp], query: &str) -> Option<&'a crate::models::AudioApp> {
    let q = query.to_lowercase();
    apps.iter().find(|a| {
        a.id.to_lowercase() == q
            || a.name.to_lowercase() == q
            || a.name.to_lowercase().contains(&q)
    })
}

fn set_matching_app_volume(engine: &SharedEngine, query: &str, gain: f32) {
    let mut guard = engine.lock();
    let snap = build_snapshot(&mut guard);
    if let Some(app) = find_app(&snap.apps, query) {
        let id = app.id.clone();
        guard.settings.app_volumes.insert(id.clone(), gain);
        guard.save();
        drop(guard);
        let _ = wasapi::set_app_volume(&id, gain);
    }
}
