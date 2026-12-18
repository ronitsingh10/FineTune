#[cfg(windows)]
mod imp {
    use std::ffi::c_void;
    use windows::core::{GUID, HRESULT, HSTRING, IUnknown, Interface, PCWSTR};
    use windows::Win32::Media::Audio::{eCommunications, eConsole, eMultimedia, eRender, EDataFlow, ERole};
    use windows::Win32::System::Com::{
        CoCreateInstance, CoInitializeEx, CLSCTX_ALL, COINIT_MULTITHREADED,
    };
    use windows::Win32::System::WinRT::RoGetActivationFactory;

    // CLSID_CPolicyConfigClient = {870af99c-171d-4f9e-af0d-e63df40c2bc9}
    const CLSID_POLICY_CONFIG_CLIENT: GUID = GUID::from_u128(0x870af99c_171d_4f9e_af0d_e63df40c2bc9);
    // IID_IPolicyConfig = {f8679f50-850a-41cf-9c72-430f290290c8}
    const IID_POLICY_CONFIG: GUID = GUID::from_u128(0xf8679f50_850a_41cf_9c72_430f290290c8);

    // Windows.Media.Internal.AudioPolicyConfig WinRT factory IIDs across Win10/Win11 builds
    const IID_AUDIO_POLICY_CONFIG_FACTORY_V2: GUID =
        GUID::from_u128(0xab3d4648_e242_459f_b02f_541c70306324);
    const IID_AUDIO_POLICY_CONFIG_FACTORY_V1: GUID =
        GUID::from_u128(0x2a59116d_6c4f_45e8_a74f_707e3ef7efc8);

    #[repr(C)]
    struct IUnknownVtbl {
        query_interface: unsafe extern "system" fn(*mut c_void, *const GUID, *mut *mut c_void) -> HRESULT,
        add_ref: unsafe extern "system" fn(*mut c_void) -> u32,
        release: unsafe extern "system" fn(*mut c_void) -> u32,
    }

    #[repr(C)]
    struct IPolicyConfigVtbl {
        base: IUnknownVtbl,
        get_mix_format: *const c_void,
        get_device_format: *const c_void,
        reset_device_format: *const c_void,
        set_device_format: *const c_void,
        get_processing_period: *const c_void,
        set_processing_period: *const c_void,
        get_share_mode: *const c_void,
        set_share_mode: *const c_void,
        get_property_value: *const c_void,
        set_property_value: *const c_void,
        set_default_endpoint:
            unsafe extern "system" fn(*mut c_void, PCWSTR, ERole) -> HRESULT,
        set_endpoint_visibility: *const c_void,
    }

    /// WinRT IAudioPolicyConfigFactory vtable (after IInspectable 0..5).
    /// Note: method slots vary by Windows build; slot 25 is SetPersistedDefaultAudioEndpoint on Win10 1809+/Win11.
    #[repr(C)]
    struct IAudioPolicyConfigFactoryVtbl {
        // IUnknown (0..2) + IInspectable (3..5)
        reserved_inspectable: [*const c_void; 6],
        // 6..24 internal policy methods
        reserved_methods: [*const c_void; 19],
        // 25: SetPersistedDefaultAudioEndpoint(u32 processId, EDataFlow flow, ERole role, HSTRING deviceId)
        set_persisted_default_audio_endpoint:
            unsafe extern "system" fn(*mut c_void, u32, EDataFlow, ERole, *mut c_void) -> HRESULT,
        // 26: GetPersistedDefaultAudioEndpoint(u32 processId, EDataFlow flow, ERole role, *mut HSTRING)
        get_persisted_default_audio_endpoint:
            unsafe extern "system" fn(*mut c_void, u32, EDataFlow, ERole, *mut *mut c_void) -> HRESULT,
    }

    fn ensure_com() {
        unsafe {
            let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
        }
    }

    /// Sets the system default audio endpoint for Console, Multimedia, and Communications roles.
    pub fn set_default_endpoint(device_uid: &str) -> Result<(), String> {
        ensure_com();
        let wide: Vec<u16> = device_uid.encode_utf16().chain(std::iter::once(0)).collect();

        unsafe {
            let unk: IUnknown = CoCreateInstance(
                &CLSID_POLICY_CONFIG_CLIENT,
                None,
                CLSCTX_ALL,
            )
            .map_err(|e| format!("CoCreateInstance(CPolicyConfigClient) failed: {e}"))?;

            let mut raw: *mut c_void = std::ptr::null_mut();
            let hr = unk.query(&IID_POLICY_CONFIG, &mut raw);
            if hr.is_err() || raw.is_null() {
                return Err(format!("QueryInterface(IPolicyConfig) failed: {hr:?}"));
            }

            let vtbl = &*(*(raw as *const *const IPolicyConfigVtbl));
            let mut last_hr = HRESULT(0);
            for role in [eConsole, eMultimedia, eCommunications] {
                let r = (vtbl.set_default_endpoint)(raw, PCWSTR(wide.as_ptr()), role);
                if r.is_err() {
                    last_hr = r;
                }
            }
            (vtbl.base.release)(raw);

            if last_hr.is_err() {
                return Err(format!("SetDefaultEndpoint failed: {last_hr:?}"));
            }
        }
        Ok(())
    }

    unsafe fn acquire_audio_policy_factory() -> Result<*mut c_void, String> {
        let class_name = HSTRING::from("Windows.Media.Internal.AudioPolicyConfig");
        let factory: windows::core::IInspectable = RoGetActivationFactory(&class_name)
            .map_err(|e| format!("AudioPolicyConfig factory unavailable: {e}"))?;

        let mut raw: *mut c_void = std::ptr::null_mut();
        if factory
            .query(&IID_AUDIO_POLICY_CONFIG_FACTORY_V2, &mut raw)
            .is_ok()
            && !raw.is_null()
        {
            return Ok(raw);
        }
        if factory
            .query(&IID_AUDIO_POLICY_CONFIG_FACTORY_V1, &mut raw)
            .is_ok()
            && !raw.is_null()
        {
            return Ok(raw);
        }
        Err("No compatible IAudioPolicyConfigFactory IID found on this Windows build".into())
    }

    pub fn is_per_app_routing_supported() -> bool {
        ensure_com();
        unsafe {
            match acquire_audio_policy_factory() {
                Ok(ptr) => {
                    let vtbl = &*(*(ptr as *const *const IUnknownVtbl));
                    (vtbl.release)(ptr);
                    true
                }
                Err(_) => false,
            }
        }
    }

    /// Routes an individual process (by PID) to a specific output endpoint (or clears to follow system default).
    pub fn set_app_output_endpoint(pid: u32, device_uid: Option<&str>) -> Result<(), String> {
        ensure_com();

        unsafe {
            let ptr = acquire_audio_policy_factory()?;
            let vtbl = &*(*(ptr as *const *const IAudioPolicyConfigFactoryVtbl));
            let unk_vtbl = &*(*(ptr as *const *const IUnknownVtbl));
            let hstr = match device_uid {
                Some(uid) if !uid.is_empty() => HSTRING::from(uid),
                _ => HSTRING::new(),
            };
            let abi_hstr = std::mem::transmute_copy::<HSTRING, *mut c_void>(&hstr);

            let mut result = Ok(());
            for role in [eConsole, eMultimedia, eCommunications] {
                let r = (vtbl.set_persisted_default_audio_endpoint)(
                    ptr,
                    pid,
                    eRender,
                    role,
                    abi_hstr,
                );
                if r.is_err() {
                    result = Err(format!(
                        "SetPersistedDefaultAudioEndpoint(pid={pid}) failed: {r:?}"
                    ));
                    break;
                }
            }
            (unk_vtbl.release)(ptr);
            result
        }
    }
}

#[cfg(not(windows))]
mod imp {
    pub fn set_default_endpoint(_device_uid: &str) -> Result<(), String> {
        Err("Not running on Windows".into())
    }

    pub fn is_per_app_routing_supported() -> bool {
        false
    }

    pub fn set_app_output_endpoint(_pid: u32, _device_uid: Option<&str>) -> Result<(), String> {
        Err("Not running on Windows".into())
    }
}

pub use imp::{is_per_app_routing_supported, set_app_output_endpoint, set_default_endpoint};
