use crate::models::AudioDevice;
use std::collections::{HashMap, HashSet};

/// Sorts devices by user-defined priority order, appending new/unranked devices alphabetically.
/// Mirrors `AudioEngine.prioritySortedOutputDevices` / `prioritySortedInputDevices`.
pub fn sort_by_priority(devices: Vec<AudioDevice>, priority_order: &[String]) -> Vec<AudioDevice> {
    let by_uid: HashMap<String, AudioDevice> =
        devices.iter().cloned().map(|d| (d.uid.clone(), d)).collect();

    let mut sorted = Vec::with_capacity(devices.len());
    let mut seen = HashSet::new();

    for uid in priority_order {
        if let Some(dev) = by_uid.get(uid) {
            sorted.push(dev.clone());
            seen.insert(uid.clone());
        }
    }

    let mut remaining: Vec<AudioDevice> = devices
        .into_iter()
        .filter(|d| !seen.contains(&d.uid))
        .collect();
    remaining.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
    sorted.extend(remaining);
    sorted
}

/// Resolves the highest-priority connected device, optionally excluding one UID.
/// Mirrors `AudioEngine.resolveHighestPriority`.
pub fn resolve_highest_priority<'a>(
    priority_order: &[String],
    connected_devices: &'a [AudioDevice],
    excluding_uid: Option<&str>,
) -> Option<&'a AudioDevice> {
    let by_uid: HashMap<&str, &AudioDevice> = connected_devices
        .iter()
        .map(|d| (d.uid.as_str(), d))
        .collect();

    for uid in priority_order {
        if excluding_uid == Some(uid.as_str()) {
            continue;
        }
        if let Some(dev) = by_uid.get(uid.as_str()) {
            return Some(*dev);
        }
    }

    connected_devices
        .iter()
        .find(|d| excluding_uid != Some(d.uid.as_str()))
}
