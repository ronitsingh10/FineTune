use crate::models::PersistedSettings;
use std::fs;
use std::path::PathBuf;

pub struct SettingsStore {
    path: PathBuf,
}

impl SettingsStore {
    pub fn new() -> Self {
        let base = dirs::config_dir().unwrap_or_else(|| PathBuf::from("."));
        let dir = base.join("FineTune");
        let _ = fs::create_dir_all(&dir);
        Self {
            path: dir.join("settings.json"),
        }
    }

    pub fn load(&self) -> PersistedSettings {
        match fs::read_to_string(&self.path) {
            Ok(raw) => serde_json::from_str::<PersistedSettings>(&raw).unwrap_or_default(),
            Err(_) => PersistedSettings::default(),
        }
    }

    pub fn save(&self, settings: &PersistedSettings) -> Result<(), String> {
        if let Some(parent) = self.path.parent() {
            fs::create_dir_all(parent).map_err(|e| e.to_string())?;
        }
        let json = serde_json::to_string_pretty(settings).map_err(|e| e.to_string())?;
        let tmp = self.path.with_extension("json.tmp");
        fs::write(&tmp, json).map_err(|e| e.to_string())?;
        fs::rename(&tmp, &self.path).map_err(|e| e.to_string())?;
        Ok(())
    }

    pub fn reset(&self) -> PersistedSettings {
        let fresh = PersistedSettings::default();
        let _ = self.save(&fresh);
        fresh
    }
}
