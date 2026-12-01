//! AMD AMF Frame Rate Conversion (`amf_frc`) 设置读写与运行时同步。
//!
//! 持久化到 `%APPDATA%/com.anibox.app/anibox-amf-frc.conf`（普通用户可写，升级不覆盖），
//! 与 `tools/mpv-scripts/fntv_interp.lua` 共用完全相同的键值格式。

use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use tauri::{AppHandle, Manager};

use crate::AppState;

const CONFIG_FILE_NAME: &str = "anibox-amf-frc.conf";

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AmfFrcConfig {
    pub use_amf_frc: bool,
    pub default_on: bool,
    pub profile: String,
    pub mv_search: String,
    pub fallback: bool,
    pub future_frame: bool,
    pub indicator: bool,
    pub max_fps_4k: u32,
    pub max_fps_2k: u32,
    pub max_fps_1080p: u32,
    pub max_fps_720p: u32,
}

impl Default for AmfFrcConfig {
    fn default() -> Self {
        Self {
            use_amf_frc: false,
            default_on: false,
            profile: "high".to_string(),
            mv_search: "native".to_string(),
            fallback: false,
            future_frame: true,
            indicator: false,
            max_fps_4k: 31,
            max_fps_2k: 31,
            max_fps_1080p: 61,
            max_fps_720p: 61,
        }
    }
}

fn config_path(app: &AppHandle) -> Option<PathBuf> {
    app.path()
        .app_data_dir()
        .ok()
        .map(|d| d.join(CONFIG_FILE_NAME))
}

fn parse_bool(raw: &str, default_val: bool) -> bool {
    match raw.trim().to_ascii_lowercase().as_str() {
        "yes" | "true" | "1" | "on" => true,
        "no" | "false" | "0" | "off" => false,
        _ => default_val,
    }
}

fn sanitize_config(mut cfg: AmfFrcConfig) -> AmfFrcConfig {
    cfg.profile = match cfg.profile.trim().to_ascii_lowercase().as_str() {
        "auto" | "low" | "high" | "super" => cfg.profile.trim().to_ascii_lowercase(),
        _ => "high".to_string(),
    };
    cfg.mv_search = match cfg.mv_search.trim().to_ascii_lowercase().as_str() {
        "native" | "performance" => cfg.mv_search.trim().to_ascii_lowercase(),
        _ => "native".to_string(),
    };
    cfg
}

pub fn read_config(app: &AppHandle) -> AmfFrcConfig {
    let mut cfg = AmfFrcConfig::default();
    let Some(path) = config_path(app) else {
        return cfg;
    };
    let Ok(text) = std::fs::read_to_string(&path) else {
        return cfg;
    };
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let Some((k, v)) = trimmed.split_once('=') else {
            continue;
        };
        let key = k.trim();
        let val = v.trim();
        match key {
            "use_amf_frc" => cfg.use_amf_frc = parse_bool(val, cfg.use_amf_frc),
            "default_on" => cfg.default_on = parse_bool(val, cfg.default_on),
            "profile" => cfg.profile = val.to_string(),
            "mv_search" => cfg.mv_search = val.to_string(),
            "fallback" => cfg.fallback = parse_bool(val, cfg.fallback),
            "future_frame" => cfg.future_frame = parse_bool(val, cfg.future_frame),
            "indicator" => cfg.indicator = parse_bool(val, cfg.indicator),
            "max_fps_4k" => {
                if let Ok(n) = val.parse::<u32>() {
                    cfg.max_fps_4k = n;
                }
            }
            "max_fps_2k" => {
                if let Ok(n) = val.parse::<u32>() {
                    cfg.max_fps_2k = n;
                }
            }
            "max_fps_1080p" => {
                if let Ok(n) = val.parse::<u32>() {
                    cfg.max_fps_1080p = n;
                }
            }
            "max_fps_720p" => {
                if let Ok(n) = val.parse::<u32>() {
                    cfg.max_fps_720p = n;
                }
            }
            _ => {}
        }
    }
    sanitize_config(cfg)
}

pub fn write_config(app: &AppHandle, raw: &AmfFrcConfig) -> Result<AmfFrcConfig, String> {
    let cfg = sanitize_config(raw.clone());
    let Some(path) = config_path(app) else {
        return Err("无法定位应用数据目录".to_string());
    };
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| format!("创建配置目录失败: {e}"))?;
    }
    let yn = |b: bool| if b { "yes" } else { "no" };
    let body = format!(
        "# AniBox AMD amf_frc 硬件补帧持久化配置（请勿手动删除，升级不覆盖）\n\
         use_amf_frc={}\n\
         default_on={}\n\
         profile={}\n\
         mv_search={}\n\
         fallback={}\n\
         future_frame={}\n\
         indicator={}\n\
         max_fps_4k={}\n\
         max_fps_2k={}\n\
         max_fps_1080p={}\n\
         max_fps_720p={}\n",
        yn(cfg.use_amf_frc),
        yn(cfg.default_on),
        cfg.profile,
        cfg.mv_search,
        yn(cfg.fallback),
        yn(cfg.future_frame),
        yn(cfg.indicator),
        cfg.max_fps_4k,
        cfg.max_fps_2k,
        cfg.max_fps_1080p,
        cfg.max_fps_720p
    );
    std::fs::write(&path, body).map_err(|e| format!("写入 AMD 补帧配置失败: {e}"))?;
    Ok(cfg)
}

pub fn sync_engine_choice(app: &AppHandle, engine: &str, default_on: bool) -> Result<(), String> {
    let mut cfg = read_config(app);
    let is_amf = engine.eq_ignore_ascii_case("amf_frc");
    cfg.use_amf_frc = is_amf;
    if is_amf {
        cfg.default_on = default_on;
    }
    write_config(app, &cfg).map(|_| ())
}

#[tauri::command]
pub async fn amf_frc_get_config(app: AppHandle) -> Result<AmfFrcConfig, String> {
    Ok(read_config(&app))
}

#[tauri::command]
pub async fn amf_frc_set_config(
    state: tauri::State<'_, AppState>,
    app: AppHandle,
    cfg: AmfFrcConfig,
) -> Result<AmfFrcConfig, String> {
    let saved = write_config(&app, &cfg)?;
    crate::enhance::push_to_live_mpv(&state, &["fntv-amf-reload"]).await;
    Ok(saved)
}
