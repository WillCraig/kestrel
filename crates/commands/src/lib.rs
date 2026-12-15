//! Commands and keymap: keystroke parsing, bindings, contexts, the palette.

use std::fmt;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash)]
pub struct Modifiers {
    pub cmd: bool,
    pub ctrl: bool,
    pub alt: bool,
    pub shift: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Keystroke {
    pub modifiers: Modifiers,
    pub key: String,
}

#[derive(Debug, PartialEq, Eq)]
pub struct ParseError(pub String);

impl fmt::Display for ParseError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "invalid keystroke: {}", self.0)
    }
}

impl std::error::Error for ParseError {}

impl Keystroke {
    /// Parses "cmd-shift-p" style keystrokes.
    pub fn parse(s: &str) -> Result<Self, ParseError> {
        let mut modifiers = Modifiers::default();
        let parts: Vec<&str> = s.split('-').collect();
        let (key, mods) = parts.split_last().ok_or_else(|| ParseError(s.into()))?;
        if key.is_empty() {
            return Err(ParseError(s.into()));
        }
        for m in mods {
            match *m {
                "cmd" => modifiers.cmd = true,
                "ctrl" => modifiers.ctrl = true,
                "alt" | "opt" => modifiers.alt = true,
                "shift" => modifiers.shift = true,
                _ => return Err(ParseError(s.into())),
            }
        }
        Ok(Self {
            modifiers,
            key: key.to_string(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_keystrokes() {
        let k = Keystroke::parse("cmd-shift-p").unwrap();
        assert!(k.modifiers.cmd && k.modifiers.shift && !k.modifiers.ctrl);
        assert_eq!(k.key, "p");
        assert!(Keystroke::parse("hyper-p").is_err());
        assert!(Keystroke::parse("").is_err());
    }
}
