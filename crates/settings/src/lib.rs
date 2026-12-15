//! Settings: the user settings file, defaults, per-language overrides.

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Settings {
    pub tab_width: u32,
    pub font_size: f32,
    pub theme: String,
    pub vim_mode: bool,
    pub soft_wrap: bool,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            tab_width: 4,
            font_size: 14.0,
            theme: "Kestrel Night".to_string(),
            vim_mode: false,
            soft_wrap: true,
        }
    }
}

/// Parses a settings file. Missing keys fall back to defaults.
pub fn parse(json: &str) -> Result<Settings, serde_json::Error> {
    serde_json::from_str(json)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn partial_settings_use_defaults() {
        let s = parse(r#"{ "vim_mode": true, "tab_width": 2 }"#).unwrap();
        assert!(s.vim_mode);
        assert_eq!(s.tab_width, 2);
        assert_eq!(s.theme, Settings::default().theme);
    }
}
