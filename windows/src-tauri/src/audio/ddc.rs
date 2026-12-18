#[cfg(windows)]
mod imp {
    use windows::Win32::Devices::Display::{
        DestroyPhysicalMonitors, GetNumberOfPhysicalMonitorsFromHMONITOR,
        GetPhysicalMonitorsFromHMONITOR, GetVCPFeatureAndVCPFeatureReply, SetVCPFeature,
        MC_VCP_CODE_TYPE, PHYSICAL_MONITOR,
    };
    use windows::Win32::Foundation::{BOOL, LPARAM, RECT};
    use windows::Win32::Graphics::Gdi::{EnumDisplayMonitors, HDC, HMONITOR};

    /// VCP Feature 0x62 = Audio Speaker Volume (MCCS standard)
    const VCP_AUDIO_SPEAKER_VOLUME: u8 = 0x62;

    #[derive(Debug, Clone)]
    #[allow(dead_code)]
    pub struct DdcMonitor {
        pub index: usize,
        pub description: String,
        pub current_volume: u32,
        pub max_volume: u32,
    }

    unsafe extern "system" fn enum_monitor_cb(
        hmonitor: HMONITOR,
        _hdc: HDC,
        _rect: *mut RECT,
        lparam: LPARAM,
    ) -> BOOL {
        let handles = &mut *(lparam.0 as *mut Vec<HMONITOR>);
        handles.push(hmonitor);
        BOOL(1)
    }

    fn collect_hmonitors() -> Vec<HMONITOR> {
        let mut handles: Vec<HMONITOR> = Vec::new();
        unsafe {
            let _ = EnumDisplayMonitors(
                HDC::default(),
                None,
                Some(enum_monitor_cb),
                LPARAM(&mut handles as *mut Vec<HMONITOR> as isize),
            );
        }
        handles
    }

    pub fn probe_monitors() -> Vec<DdcMonitor> {
        let mut results = Vec::new();
        let mut global_idx = 0usize;

        for hmon in collect_hmonitors() {
            let mut count: u32 = 0;
            unsafe {
                if GetNumberOfPhysicalMonitorsFromHMONITOR(hmon, &mut count).is_err() || count == 0
                {
                    continue;
                }
                let mut monitors = vec![PHYSICAL_MONITOR::default(); count as usize];
                if GetPhysicalMonitorsFromHMONITOR(hmon, &mut monitors).is_err() {
                    continue;
                }

                for pm in &monitors {
                    let mut vcp_type = MC_VCP_CODE_TYPE::default();
                    let mut current: u32 = 0;
                    let mut maximum: u32 = 0;
                    if GetVCPFeatureAndVCPFeatureReply(
                        pm.hPhysicalMonitor,
                        VCP_AUDIO_SPEAKER_VOLUME,
                        Some(&mut vcp_type),
                        &mut current,
                        Some(&mut maximum),
                    ) != 0
                        && maximum > 0
                    {
                        let desc_buf = pm.szPhysicalMonitorDescription;
                        let desc = String::from_utf16_lossy(
                            &desc_buf
                                .iter()
                                .copied()
                                .take_while(|&c| c != 0)
                                .collect::<Vec<u16>>(),
                        );
                        results.push(DdcMonitor {
                            index: global_idx,
                            description: desc,
                            current_volume: current,
                            max_volume: maximum,
                        });
                    }
                    global_idx += 1;
                }

                let _ = DestroyPhysicalMonitors(&monitors);
            }
        }
        results
    }

    pub fn set_monitor_volume(monitor_index: usize, percent: u32) -> bool {
        let target = percent.min(100);
        let mut global_idx = 0usize;

        for hmon in collect_hmonitors() {
            let mut count: u32 = 0;
            unsafe {
                if GetNumberOfPhysicalMonitorsFromHMONITOR(hmon, &mut count).is_err() || count == 0
                {
                    continue;
                }
                let mut monitors = vec![PHYSICAL_MONITOR::default(); count as usize];
                if GetPhysicalMonitorsFromHMONITOR(hmon, &mut monitors).is_err() {
                    continue;
                }

                let mut matched = false;
                for pm in &monitors {
                    if global_idx == monitor_index {
                        let mut vcp_type = MC_VCP_CODE_TYPE::default();
                        let mut current: u32 = 0;
                        let mut maximum: u32 = 100;
                        let _ = GetVCPFeatureAndVCPFeatureReply(
                            pm.hPhysicalMonitor,
                            VCP_AUDIO_SPEAKER_VOLUME,
                            Some(&mut vcp_type),
                            &mut current,
                            Some(&mut maximum),
                        );
                        let max_val = if maximum > 0 { maximum } else { 100 };
                        let scaled = (target * max_val + 50) / 100;
                        matched = SetVCPFeature(pm.hPhysicalMonitor, VCP_AUDIO_SPEAKER_VOLUME, scaled) != 0;
                        break;
                    }
                    global_idx += 1;
                }

                let _ = DestroyPhysicalMonitors(&monitors);
                if matched {
                    return true;
                }
            }
        }
        false
    }
}

#[cfg(not(windows))]
mod imp {
    #[derive(Debug, Clone)]
    #[allow(dead_code)]
    pub struct DdcMonitor {
        pub index: usize,
        pub description: String,
        pub current_volume: u32,
        pub max_volume: u32,
    }

    pub fn probe_monitors() -> Vec<DdcMonitor> {
        Vec::new()
    }

    pub fn set_monitor_volume(_monitor_index: usize, _percent: u32) -> bool {
        false
    }
}

pub use imp::{probe_monitors, set_monitor_volume};
