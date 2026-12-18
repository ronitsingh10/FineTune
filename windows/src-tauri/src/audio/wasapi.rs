#[cfg(windows)]
mod imp {
    use crate::models::{AudioApp, AudioDevice, DeviceInspectorInfo, VolumeControlTier};
    use std::collections::HashMap;
    use std::path::Path;
    use windows::core::{Interface, GUID, PWSTR};
    use windows::Win32::Devices::FunctionDiscovery::PKEY_Device_FriendlyName;
    use windows::Win32::Foundation::{CloseHandle, MAX_PATH};
    use windows::Win32::Media::Audio::Endpoints::{
        IAudioEndpointVolume, IAudioMeterInformation,
    };
    use windows::Win32::Media::Audio::{
        eCapture, eCommunications, eConsole, eRender, AudioSessionStateActive, EDataFlow,
        IMMDevice, IMMDeviceEnumerator, IAudioSessionControl2, IAudioSessionManager2,
        ISimpleAudioVolume, MMDeviceEnumerator, DEVICE_STATE_ACTIVE, PKEY_AudioEngine_DeviceFormat,
        WAVEFORMATEX,
    };
    use windows::Win32::System::Com::{
        CoCreateInstance, CoInitializeEx, CoTaskMemFree, CLSCTX_ALL, COINIT_MULTITHREADED,
        STGM_READ,
    };
    use windows::Win32::System::Threading::{
        OpenProcess, QueryFullProcessImageNameW, PROCESS_NAME_WIN32,
        PROCESS_QUERY_LIMITED_INFORMATION,
    };
    use windows::Win32::UI::Shell::PropertiesSystem::IPropertyStore;

    fn ensure_com() {
        unsafe {
            let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
        }
    }

    fn pwstr_to_string(ptr: PWSTR) -> String {
        if ptr.is_null() {
            return String::new();
        }
        unsafe {
            let mut len = 0usize;
            while *ptr.0.add(len) != 0 {
                len += 1;
            }
            let slice = std::slice::from_raw_parts(ptr.0, len);
            let s = String::from_utf16_lossy(slice);
            CoTaskMemFree(Some(ptr.0 as _));
            s
        }
    }

    fn read_friendly_name(store: &IPropertyStore) -> String {
        unsafe {
            if let Ok(pv) = store.GetValue(&PKEY_Device_FriendlyName) {
                let result = pv.to_string();
                if !result.is_empty() {
                    return result;
                }
            }
        }
        "Audio Device".to_string()
    }

    fn read_device_format(store: &IPropertyStore) -> (f64, Option<String>) {
        unsafe {
            if let Ok(pv) = store.GetValue(&PKEY_AudioEngine_DeviceFormat) {
                let blob = pv.as_raw().Anonymous.Anonymous.Anonymous.blob;
                let mut sample_rate = 48000.0;
                let mut fmt_label = None;
                if blob.cbSize as usize >= std::mem::size_of::<WAVEFORMATEX>()
                    && !blob.pBlobData.is_null()
                {
                    let wf = blob.pBlobData as *const WAVEFORMATEX;
                    let sr = std::ptr::read_unaligned(std::ptr::addr_of!((*wf).nSamplesPerSec));
                    let bits = std::ptr::read_unaligned(std::ptr::addr_of!((*wf).wBitsPerSample));
                    sample_rate = sr as f64;
                    if bits > 0 {
                        fmt_label = Some(format!("{bits}-bit PCM"));
                    }
                }
                return (sample_rate, fmt_label);
            }
        }
        (48000.0, None)
    }

    fn infer_transport_and_icon(name: &str, is_input: bool) -> (String, String) {
        let lower = name.to_lowercase();
        if lower.contains("bluetooth") || lower.contains("airpods") || lower.contains("hands-free")
        {
            return (
                "Bluetooth".to_string(),
                if is_input { "mic" } else { "headphones" }.to_string(),
            );
        }
        if lower.contains("hdmi")
            || lower.contains("displayport")
            || lower.contains("nvidia")
            || lower.contains("amd")
            || lower.contains("monitor")
        {
            return ("HDMI / DisplayPort".to_string(), "monitor".to_string());
        }
        if lower.contains("usb") || lower.contains("dac") || lower.contains("scarlett") {
            return (
                "USB".to_string(),
                if is_input { "mic" } else { "usb" }.to_string(),
            );
        }
        if lower.contains("headphone") || lower.contains("headset") {
            return ("Analog / Built-in".to_string(), "headphones".to_string());
        }
        (
            "Built-in".to_string(),
            if is_input { "mic" } else { "speaker" }.to_string(),
        )
    }

    fn process_info(pid: u32) -> (String, Option<String>) {
        if pid == 0 {
            return ("System Sounds".to_string(), None);
        }
        unsafe {
            if let Ok(handle) = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) {
                let mut buf = [0u16; MAX_PATH as usize];
                let mut size = buf.len() as u32;
                let ok = QueryFullProcessImageNameW(
                    handle,
                    PROCESS_NAME_WIN32,
                    PWSTR(buf.as_mut_ptr()),
                    &mut size,
                )
                .is_ok();
                let _ = CloseHandle(handle);

                if ok && size > 0 {
                    let full_path = String::from_utf16_lossy(&buf[..size as usize]);
                    let stem = Path::new(&full_path)
                        .file_stem()
                        .and_then(|s| s.to_str())
                        .unwrap_or("Unknown App")
                        .to_string();
                    return (stem, Some(full_path));
                }
            }
        }
        (format!("PID {pid}"), None)
    }

    fn default_uid(enumerator: &IMMDeviceEnumerator, flow: EDataFlow, role: windows::Win32::Media::Audio::ERole) -> Option<String> {
        unsafe {
            enumerator
                .GetDefaultAudioEndpoint(flow, role)
                .ok()
                .and_then(|dev| dev.GetId().ok())
                .map(pwstr_to_string)
        }
    }

    pub fn enumerate_devices(is_input: bool) -> Vec<AudioDevice> {
        ensure_com();
        let flow = if is_input { eCapture } else { eRender };
        let mut out = Vec::new();

        unsafe {
            let Ok(enumerator): windows::core::Result<IMMDeviceEnumerator> =
                CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL)
            else {
                return out;
            };

            let def_uid = default_uid(&enumerator, flow, eConsole);
            let comm_uid = default_uid(&enumerator, flow, eCommunications);

            let Ok(collection) = enumerator.EnumAudioEndpoints(flow, DEVICE_STATE_ACTIVE) else {
                return out;
            };
            let count = collection.GetCount().unwrap_or(0);

            for idx in 0..count {
                let Ok(device) = collection.Item(idx) else {
                    continue;
                };
                let Ok(id_ptr) = device.GetId() else {
                    continue;
                };
                let uid = pwstr_to_string(id_ptr);

                let (name, sample_rate, format_label) = match device.OpenPropertyStore(STGM_READ) {
                    Ok(store) => {
                        let friendly = read_friendly_name(&store);
                        let (sr, fmt) = read_device_format(&store);
                        (friendly, sr, fmt)
                    }
                    Err(_) => ("Audio Device".to_string(), 48000.0, None),
                };

                let (volume, muted) = match device.Activate::<IAudioEndpointVolume>(CLSCTX_ALL, None)
                {
                    Ok(ep_vol) => {
                        let vol = ep_vol.GetMasterVolumeLevelScalar().unwrap_or(1.0);
                        let m = ep_vol.GetMute().map(|b| b.as_bool()).unwrap_or(false);
                        (vol, m)
                    }
                    Err(_) => (1.0, false),
                };

                let (transport_label, icon_name) = infer_transport_and_icon(&name, is_input);
                let has_ddc = !is_input && transport_label == "HDMI / DisplayPort";

                out.push(AudioDevice {
                    is_default: def_uid.as_deref() == Some(uid.as_str()),
                    is_communications_default: comm_uid.as_deref() == Some(uid.as_str()),
                    uid: uid.clone(),
                    name,
                    is_input,
                    volume,
                    muted,
                    control_tier: VolumeControlTier::Hardware,
                    has_ddc,
                    icon_name,
                    hidden: false,
                    inspector: DeviceInspectorInfo {
                        transport_label,
                        sample_rate,
                        format_label,
                        uid,
                    },
                });
            }
        }
        out
    }

    pub fn set_device_volume(device_uid: &str, volume: f32) -> Result<(), String> {
        ensure_com();
        let wide: Vec<u16> = device_uid.encode_utf16().chain(std::iter::once(0)).collect();
        unsafe {
            let enumerator: IMMDeviceEnumerator =
                CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL)
                    .map_err(|e| e.to_string())?;
            let device: IMMDevice = enumerator
                .GetDevice(windows::core::PCWSTR(wide.as_ptr()))
                .map_err(|e| e.to_string())?;
            let ep_vol: IAudioEndpointVolume = device
                .Activate(CLSCTX_ALL, None)
                .map_err(|e| e.to_string())?;
            ep_vol
                .SetMasterVolumeLevelScalar(volume.clamp(0.0, 1.0), &GUID::zeroed())
                .map_err(|e| e.to_string())
        }
    }

    pub fn set_device_mute(device_uid: &str, muted: bool) -> Result<(), String> {
        ensure_com();
        let wide: Vec<u16> = device_uid.encode_utf16().chain(std::iter::once(0)).collect();
        unsafe {
            let enumerator: IMMDeviceEnumerator =
                CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL)
                    .map_err(|e| e.to_string())?;
            let device: IMMDevice = enumerator
                .GetDevice(windows::core::PCWSTR(wide.as_ptr()))
                .map_err(|e| e.to_string())?;
            let ep_vol: IAudioEndpointVolume = device
                .Activate(CLSCTX_ALL, None)
                .map_err(|e| e.to_string())?;
            ep_vol
                .SetMute(muted, &GUID::zeroed())
                .map_err(|e| e.to_string())
        }
    }

    /// Enumerates active audio sessions across all active output devices, merged per app identifier.
    pub fn enumerate_active_apps() -> Vec<AudioApp> {
        ensure_com();
        let mut by_id: HashMap<String, AudioApp> = HashMap::new();

        unsafe {
            let Ok(enumerator): windows::core::Result<IMMDeviceEnumerator> =
                CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL)
            else {
                return Vec::new();
            };

            let Ok(collection) = enumerator.EnumAudioEndpoints(eRender, DEVICE_STATE_ACTIVE) else {
                return Vec::new();
            };
            let dev_count = collection.GetCount().unwrap_or(0);

            for d_idx in 0..dev_count {
                let Ok(device) = collection.Item(d_idx) else {
                    continue;
                };
                let dev_uid = device.GetId().map(pwstr_to_string).unwrap_or_default();
                let Ok(mgr): windows::core::Result<IAudioSessionManager2> =
                    device.Activate(CLSCTX_ALL, None)
                else {
                    continue;
                };
                let Ok(sessions) = mgr.GetSessionEnumerator() else {
                    continue;
                };
                let s_count = sessions.GetCount().unwrap_or(0);

                for s_idx in 0..s_count {
                    let Ok(ctrl) = sessions.GetSession(s_idx) else {
                        continue;
                    };
                    let Ok(ctrl2) = ctrl.cast::<IAudioSessionControl2>() else {
                        continue;
                    };
                    let state = ctrl.GetState().unwrap_or_default();
                    let is_sys_sounds = ctrl2.IsSystemSoundsSession().is_ok();
                    let pid = ctrl2.GetProcessId().unwrap_or(0);

                    if pid == std::process::id() {
                        continue;
                    }

                    let (name, exe_path) = if is_sys_sounds || pid == 0 {
                        ("System Sounds".to_string(), None)
                    } else {
                        process_info(pid)
                    };

                    let id = if is_sys_sounds || pid == 0 {
                        "windows.system.sounds".to_string()
                    } else if let Some(ref p) = exe_path {
                        p.to_lowercase()
                    } else {
                        format!("pid:{pid}")
                    };

                    let (volume, muted) = match ctrl.cast::<ISimpleAudioVolume>() {
                        Ok(sv) => (
                            sv.GetMasterVolume().unwrap_or(1.0),
                            sv.GetMute().map(|b| b.as_bool()).unwrap_or(false),
                        ),
                        Err(_) => (1.0, false),
                    };

                    let peak = match ctrl.cast::<IAudioMeterInformation>() {
                        Ok(meter) => meter.GetPeakValue().unwrap_or(0.0),
                        Err(_) => 0.0,
                    };

                    let active_now = state == AudioSessionStateActive || peak > 0.001;
                    if !active_now && is_sys_sounds {
                        continue;
                    }

                    by_id
                        .entry(id.clone())
                        .and_modify(|existing| {
                            if peak > existing.peak_level {
                                existing.peak_level = peak;
                            }
                            if active_now {
                                existing.is_active = true;
                            }
                        })
                        .or_insert(AudioApp {
                            id,
                            pid,
                            name,
                            executable_path: exe_path,
                            volume,
                            muted,
                            peak_level: peak,
                            is_active: active_now,
                            is_pinned: false,
                            is_ignored: false,
                            routed_device_uid: Some(dev_uid.clone()),
                        });
                }
            }
        }

        let mut list: Vec<AudioApp> = by_id.into_values().collect();
        list.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
        list
    }

    pub fn set_app_volume(app_id: &str, volume: f32) -> Result<(), String> {
        modify_matching_sessions(app_id, |sv| unsafe {
            sv.SetMasterVolume(volume.clamp(0.0, 1.0), &GUID::zeroed())
                .map_err(|e| e.to_string())
        })
    }

    pub fn set_app_mute(app_id: &str, muted: bool) -> Result<(), String> {
        modify_matching_sessions(app_id, |sv| unsafe {
            sv.SetMute(muted, &GUID::zeroed())
                .map_err(|e| e.to_string())
        })
    }

    fn modify_matching_sessions<F>(app_id: &str, mut op: F) -> Result<(), String>
    where
        F: FnMut(&ISimpleAudioVolume) -> Result<(), String>,
    {
        ensure_com();
        let target = app_id.to_lowercase();
        let mut touched = 0usize;

        unsafe {
            let enumerator: IMMDeviceEnumerator =
                CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL)
                    .map_err(|e| e.to_string())?;
            let collection = enumerator
                .EnumAudioEndpoints(eRender, DEVICE_STATE_ACTIVE)
                .map_err(|e| e.to_string())?;
            let dev_count = collection.GetCount().unwrap_or(0);

            for d_idx in 0..dev_count {
                let Ok(device) = collection.Item(d_idx) else {
                    continue;
                };
                let Ok(mgr): windows::core::Result<IAudioSessionManager2> =
                    device.Activate(CLSCTX_ALL, None)
                else {
                    continue;
                };
                let Ok(sessions) = mgr.GetSessionEnumerator() else {
                    continue;
                };
                let s_count = sessions.GetCount().unwrap_or(0);

                for s_idx in 0..s_count {
                    let Ok(ctrl) = sessions.GetSession(s_idx) else {
                        continue;
                    };
                    let Ok(ctrl2) = ctrl.cast::<IAudioSessionControl2>() else {
                        continue;
                    };
                    let is_sys = ctrl2.IsSystemSoundsSession().is_ok();
                    let pid = ctrl2.GetProcessId().unwrap_or(0);
                    let id = if is_sys || pid == 0 {
                        "windows.system.sounds".to_string()
                    } else {
                        let (_, exe_path) = process_info(pid);
                        exe_path
                            .map(|p| p.to_lowercase())
                            .unwrap_or_else(|| format!("pid:{pid}"))
                    };
                    if id == target {
                        if let Ok(sv) = ctrl.cast::<ISimpleAudioVolume>() {
                            op(&sv)?;
                            touched += 1;
                        }
                    }
                }
            }
        }

        if touched == 0 {
            // Session may not be active right now; caller also persists in settings.
            return Ok(());
        }
        Ok(())
    }
}

#[cfg(not(windows))]
mod imp {
    use crate::models::{AudioApp, AudioDevice};

    pub fn enumerate_devices(_is_input: bool) -> Vec<AudioDevice> {
        Vec::new()
    }

    pub fn set_device_volume(_device_uid: &str, _volume: f32) -> Result<(), String> {
        Ok(())
    }

    pub fn set_device_mute(_device_uid: &str, _muted: bool) -> Result<(), String> {
        Ok(())
    }

    pub fn enumerate_active_apps() -> Vec<AudioApp> {
        Vec::new()
    }

    pub fn set_app_volume(_app_id: &str, _volume: f32) -> Result<(), String> {
        Ok(())
    }

    pub fn set_app_mute(_app_id: &str, _muted: bool) -> Result<(), String> {
        Ok(())
    }
}

pub use imp::{
    enumerate_active_apps, enumerate_devices, set_app_mute, set_app_volume, set_device_mute,
    set_device_volume,
};
