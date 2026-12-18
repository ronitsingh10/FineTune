# FineTune for Windows (Tauri v2 + React + Rust)

This directory contains the standalone Windows port of **FineTune**, built without modifying any of the macOS Swift files in `../FineTune`.

## Implemented Features (User-Space v1)

- **System Tray & Popup UI** (`src/components/PopupView.tsx`, `src-tauri/src/lib.rs`)
  - Output & Input device tabs, Edit Mode (device priority reordering, hide/show devices, pin/ignore apps), Device Inspector (transport, sample rate, PCM format, UID copy), and keyboard navigation (`↑/↓`, `←/→`, `Shift+←/→`, `M`, `Tab`, `Esc`).
  - Popup density presets (`Compact`, `Comfortable`, `Spacious`) and Light / Dark / System themes.
- **WASAPI Per-App & Device Audio** (`src-tauri/src/audio/wasapi.rs`, `src-tauri/src/engine.rs`)
  - Active app session enumeration (`IAudioSessionManager2`), per-app volume (`ISimpleAudioVolume`) with FineTune's square-law perceptual curve, mute, and live VU meters (`IAudioMeterInformation`).
  - System default output/input switching (`IPolicyConfig`) and per-app endpoint routing (`Windows.Media.Internal.AudioPolicyConfig`).
  - Priority auto-switching on device connect/disconnect and input device lock.
- **Monitor DDC Volume** (`src-tauri/src/audio/ddc.rs`)
  - External monitor speaker volume control over DDC/CI (`dxva2.dll` VCP `0x62`).
- **Media Keys, Global Hotkeys & On-Screen HUD** (`src-tauri/src/keys.rs`, `src/components/HudView.tsx`)
  - Low-level keyboard hook (`WH_KEYBOARD_LL`) for `VK_VOLUME_UP` / `VK_VOLUME_DOWN` / `VK_VOLUME_MUTE`.
  - Global hotkeys (`Toggle Popup`, `App Volume Up`, `App Volume Down`, `App Mute`) targeting the currently audible app or foreground window.
  - Both **Tahoe Pill** and **Classic 16-Tile** volume HUDs.
- **URL Scheme Automation** (`src-tauri/src/url_handler.rs`)
  - Supports `finetune://set-volumes`, `step-volume`, `set-mute`, `toggle-mute`, `set-device`, and `reset`.
- **Settings & Persistence** (`src-tauri/src/settings.rs`, `src/components/SettingsView.tsx`)
  - Persists preferences in `%APPDATA%\FineTune\settings.json`.

## Features Deferred to v2 (Require Virtual Audio Driver)

Per-app **4× boost (>100%)**, **10-band EQ**, **AutoEQ**, **ISO 226 loudness compensation**, and **simultaneous multi-device output** require a signed Windows Virtual Audio Driver (WDM/WaveRT via C++ WDK) so FineTune can intercept and replace each app's PCM stream.

## Prerequisites & Build

1. Install **Rust** (`rustup`):
   ```powershell
   winget install Rustlang.Rustup
   ```
2. Install **Visual Studio Build Tools** with the **Desktop development with C++** workload (required by `rustc` / MSVC linker on Windows):
   ```powershell
   winget install Microsoft.VisualStudio.2022.BuildTools
   ```
3. Install frontend dependencies and run/build:
   ```powershell
   cd windows
   npm install
   npm run tauri dev     # run in development
   npm run tauri build   # build .exe / NSIS & MSI installers
   ```
