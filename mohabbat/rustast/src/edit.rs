//! Lossless byte-span text edits, overlap validation, and unified diff formatting.

use std::collections::BTreeSet;
use std::fmt;
use std::path::{Path, PathBuf};

/// A single byte-range replacement within a source file.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SpanEdit {
    /// Inclusive start byte offset in the original source text.
    pub start: usize,
    /// Exclusive end byte offset in the original source text.
    pub end: usize,
    /// Replacement UTF-8 text.
    pub replacement: String,
    /// Human-readable reason for auditability and dry-run reporting.
    pub reason: String,
}

/// Complete rewritten output for one workspace file.
#[derive(Clone, Debug)]
pub struct FileMigration {
    /// Path to the file on disk.
    pub path: PathBuf,
    /// Original file content before applying edits.
    pub original: String,
    /// Resulting file content after applying all edits.
    pub rewritten: String,
    /// Deduplicated edits applied to produce `rewritten`.
    pub edits: Vec<SpanEdit>,
}

/// Error returned when a set of `SpanEdit`s cannot be applied cleanly.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum EditError {
    /// An edit range fell outside the source string or was inverted.
    OutOfBounds {
        start: usize,
        end: usize,
        len: usize,
    },
    /// Two distinct edits overlapped or conflicted at the same offset.
    Overlap {
        first: SpanEdit,
        second: SpanEdit,
    },
}

impl fmt::Display for EditError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::OutOfBounds { start, end, len } => {
                write!(f, "edit range {start}..{end} out of bounds for length {len}")
            }
            Self::Overlap { first, second } => write!(
                f,
                "overlapping edits: {}..{} ({}) vs {}..{} ({})",
                first.start, first.end, first.reason, second.start, second.end, second.reason
            ),
        }
    }
}

impl std::error::Error for EditError {}

/// Deduplicates, validates, and applies a set of byte-span edits back-to-front.
///
/// Identical `(start, end, replacement)` edits are collapsed deterministically.
/// Non-identical overlapping edits fail with [`EditError::Overlap`].
pub fn apply_edits(original: &str, raw_edits: &[SpanEdit]) -> Result<(String, Vec<SpanEdit>), EditError> {
    let mut seen = BTreeSet::new();
    let mut edits = Vec::with_capacity(raw_edits.len());

    for edit in raw_edits {
        if edit.start > edit.end || edit.end > original.len() {
            return Err(EditError::OutOfBounds {
                start: edit.start,
                end: edit.end,
                len: original.len(),
            });
        }
        let key = (edit.start, edit.end, edit.replacement.clone());
        if seen.insert(key) {
            edits.push(edit.clone());
        }
    }

    // Sort ascending by (start, end) to validate non-overlap cleanly.
    edits.sort_by(|a, b| a.start.cmp(&b.start).then_with(|| a.end.cmp(&b.end)));

    for pair in edits.windows(2) {
        let prev = &pair[0];
        let curr = &pair[1];
        // Two non-identical zero-length insertions at the exact same offset also conflict
        // because ordering would be ambiguous.
        let overlaps = if prev.start == prev.end && curr.start == curr.end {
            prev.start == curr.start
        } else {
            curr.start < prev.end
        };
        if overlaps {
            return Err(EditError::Overlap {
                first: prev.clone(),
                second: curr.clone(),
            });
        }
    }

    // Apply back-to-front so earlier offsets remain valid.
    let mut out = original.to_string();
    for edit in edits.iter().rev() {
        out.replace_range(edit.start..edit.end, &edit.replacement);
    }

    Ok((out, edits))
}

/// Converts a byte offset in `text` into 1-based `(line, col)` coordinates.
pub fn line_col(text: &str, byte_offset: usize) -> (usize, usize) {
    let clamped = byte_offset.min(text.len());
    let prefix = &text[..clamped];
    let line = prefix.bytes().filter(|&b| b == b'\n').count() + 1;
    let col = match prefix.rfind('\n') {
        Some(pos) => prefix[pos + 1..].chars().count() + 1,
        None => prefix.chars().count() + 1,
    };
    (line, col)
}

/// Renders a compact line-by-line diff preview between `original` and `rewritten`.
pub fn unified_diff(path: &Path, original: &str, rewritten: &str) -> String {
    if original == rewritten {
        return String::new();
    }
    let orig_lines: Vec<&str> = original.lines().collect();
    let new_lines: Vec<&str> = rewritten.lines().collect();

    let mut out = String::new();
    out.push_str(&format!("--- {}\n+++ {}\n", path.display(), path.display()));

    let max_len = orig_lines.len().max(new_lines.len());
    for i in 0..max_len {
        let a = orig_lines.get(i).copied();
        let b = new_lines.get(i).copied();
        if a != b {
            out.push_str(&format!("@@ line {} @@\n", i + 1));
            if let Some(la) = a {
                out.push_str(&format!("-{la}\n"));
            }
            if let Some(lb) = b {
                out.push_str(&format!("+{lb}\n"));
            }
        }
    }
    out
}
