//! Syntax: language registry, tree-sitter highlighting, folding and indentation.

use std::path::Path;

/// Languages Kestrel supports at launch.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Language {
    Swift,
    /// Kit Langton's Blood (blood-lang.org). Compiler not public yet; the
    /// grammar and LSP slots are reserved.
    Blood,
    Rust,
    Cpp,
    C,
    Python,
    TypeScript,
}

/// Whether a grammar is wired up.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GrammarStatus {
    /// Grammar crate chosen, integration pending.
    Planned,
    /// No upstream grammar exists yet.
    AwaitingUpstream,
}

impl Language {
    pub const ALL: [Language; 7] = [
        Language::Swift,
        Language::Blood,
        Language::Rust,
        Language::Cpp,
        Language::C,
        Language::Python,
        Language::TypeScript,
    ];

    /// Detects a language from a file extension (case-insensitive).
    pub fn from_extension(ext: &str) -> Option<Self> {
        Some(match ext.to_ascii_lowercase().as_str() {
            "swift" => Language::Swift,
            // TODO: confirm Blood's file extension once the compiler ships.
            "blood" => Language::Blood,
            "rs" => Language::Rust,
            "cc" | "cpp" | "cxx" | "c++" | "hpp" | "hh" | "hxx" => Language::Cpp,
            "c" | "h" => Language::C,
            "py" | "pyi" => Language::Python,
            "ts" | "tsx" | "mts" | "cts" => Language::TypeScript,
            _ => return None,
        })
    }

    /// Detects a language from a path's extension.
    pub fn from_path(path: &Path) -> Option<Self> {
        path.extension()
            .and_then(|e| e.to_str())
            .and_then(Self::from_extension)
    }

    pub fn name(self) -> &'static str {
        match self {
            Language::Swift => "Swift",
            Language::Blood => "Blood",
            Language::Rust => "Rust",
            Language::Cpp => "C++",
            Language::C => "C",
            Language::Python => "Python",
            Language::TypeScript => "TypeScript",
        }
    }

    pub fn grammar_status(self) -> GrammarStatus {
        match self {
            Language::Blood => GrammarStatus::AwaitingUpstream,
            _ => GrammarStatus::Planned,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detects_all_seven_languages() {
        let cases = [
            ("a.swift", Language::Swift),
            ("a.blood", Language::Blood),
            ("a.rs", Language::Rust),
            ("a.cpp", Language::Cpp),
            ("a.h", Language::C),
            ("a.py", Language::Python),
            ("a.TSX", Language::TypeScript),
        ];
        for (p, l) in cases {
            assert_eq!(Language::from_path(Path::new(p)), Some(l), "{p}");
        }
        assert_eq!(Language::from_path(Path::new("README")), None);
        assert_eq!(Language::ALL.len(), 7);
    }
}
