//! `regast`-like structural search-and-replace DSL backed by `ra_ap_ide_ssr`.

use std::collections::BTreeMap;
use std::fmt;

use ra_ap_ide_db::FilePosition;
use ra_ap_ide_ssr::{MatchFinder, SsrRule};
use ra_ap_syntax::TextSize;
use ra_ap_vfs::FileId;

use crate::edit::SpanEdit;
use crate::workspace::WorkspaceSession;

/// A declarative Rust structural rewrite rule (`pattern ==>> replacement`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PatternRule {
    /// Structural search pattern (e.g. `std::process::exit($code)`).
    pub pattern: String,
    /// Structural replacement template (e.g. `return $code`).
    pub replacement: String,
}

/// Error returned when parsing or executing a structural rewrite rule fails.
#[derive(Clone, Debug)]
pub struct SsrError(pub String);

impl fmt::Display for SsrError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for SsrError {}

impl PatternRule {
    /// Creates a rule from separate pattern and replacement strings.
    pub fn new(pattern: impl Into<String>, replacement: impl Into<String>) -> Self {
        Self {
            pattern: pattern.into(),
            replacement: replacement.into(),
        }
    }

    /// Parses a rule written in `pattern ==>> replacement` syntax.
    pub fn parse(spec: &str) -> Result<Self, SsrError> {
        let Some((pat, repl)) = spec.split_once("==>>") else {
            return Err(SsrError(format!(
                "invalid SSR rule {spec:?}: expected `pattern ==>> replacement`"
            )));
        };
        Ok(Self {
            pattern: pat.trim().to_string(),
            replacement: repl.trim().to_string(),
        })
    }

    /// Formats the rule as an `ra_ap_ide_ssr` `SsrRule` string.
    pub fn as_ssr_str(&self) -> String {
        format!("{} ==>> {}", self.pattern, self.replacement)
    }
}

/// Runs all `rules` across the loaded workspace and collects non-mutating [`SpanEdit`]s
/// for workspace files.
pub fn run_ssr_rules(
    session: &WorkspaceSession,
    rules: &[PatternRule],
) -> Result<BTreeMap<FileId, Vec<SpanEdit>>, SsrError> {
    ra_ap_hir::attach_db(&session.db, || run_ssr_rules_attached(session, rules))
}

fn run_ssr_rules_attached(
    session: &WorkspaceSession,
    rules: &[PatternRule],
) -> Result<BTreeMap<FileId, Vec<SpanEdit>>, SsrError> {
    if rules.is_empty() {
        return Ok(BTreeMap::new());
    }

    let Some(ctx_file) = session
        .vfs
        .iter()
        .map(|(fid, _)| fid)
        .find(|&fid| session.is_workspace_file(fid))
    else {
        return Ok(BTreeMap::new());
    };

    let resolution_context = FilePosition {
        file_id: ctx_file,
        offset: TextSize::new(0),
    };
    let mut finder = MatchFinder::in_context(&session.db, resolution_context, vec![])
        .map_err(|e| SsrError(format!("init SSR MatchFinder: {e}")))?;
    for rule in rules {
        let parsed: SsrRule = rule
            .as_ssr_str()
            .parse()
            .map_err(|e| SsrError(format!("parse SSR rule `{}`: {e}", rule.as_ssr_str())))?;
        finder
            .add_rule(parsed)
            .map_err(|e| SsrError(format!("register SSR rule `{}`: {e}", rule.as_ssr_str())))?;
    }

    let edits_by_file = finder.edits();
    let mut out: BTreeMap<FileId, Vec<SpanEdit>> = BTreeMap::new();

    for (file_id, text_edit) in edits_by_file {
        if !session.is_workspace_file(file_id) {
            continue;
        }
        let entry = out.entry(file_id).or_default();
        for indel in text_edit.iter() {
            entry.push(SpanEdit {
                start: usize::from(indel.delete.start()),
                end: usize::from(indel.delete.end()),
                replacement: indel.insert.clone(),
                reason: String::from("ssr rule"),
            });
        }
    }

    Ok(out)
}
