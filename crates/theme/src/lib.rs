//! Themes. The default, "Kestrel Night", takes after Dracula Colorful's vivid
//! palette (Dracula is MIT-licensed; no theme files are copied).

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Rgba(pub u8, pub u8, pub u8, pub u8);

/// Parses "#rrggbb" or "#rrggbbaa".
pub fn parse_hex(s: &str) -> Option<Rgba> {
    let h = s.strip_prefix('#')?;
    let byte = |i: usize| u8::from_str_radix(h.get(i..i + 2)?, 16).ok();
    match h.len() {
        6 => Some(Rgba(byte(0)?, byte(2)?, byte(4)?, 255)),
        8 => Some(Rgba(byte(0)?, byte(2)?, byte(4)?, byte(6)?)),
        _ => None,
    }
}

/// Named palette slots of the default theme.
pub const KESTREL_NIGHT: &[(&str, &str)] = &[
    ("background", "#282a36"),
    ("current_line", "#44475a"),
    ("foreground", "#f8f8f2"),
    ("comment", "#6272a4"),
    ("cyan", "#8be9fd"),
    ("green", "#50fa7b"),
    ("orange", "#ffb86c"),
    ("pink", "#ff79c6"),
    ("purple", "#bd93f9"),
    ("red", "#ff5555"),
    ("yellow", "#f1fa8c"),
];

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_palette_parses() {
        for (name, hex) in KESTREL_NIGHT {
            assert!(parse_hex(hex).is_some(), "{name}");
        }
        assert_eq!(parse_hex("#ff79c680"), Some(Rgba(0xff, 0x79, 0xc6, 0x80)));
        assert_eq!(parse_hex("ff79c6"), None);
    }
}
