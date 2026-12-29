//! Minimal `.gitignore` / `.git/info/exclude` matcher.

#[derive(Clone, Debug)]
struct IgnorePattern {
    base_dir: String,
    pattern: String,
    negated: bool,
    dir_only: bool,
    anchored: bool,
}

/// Ordered collection of gitignore rules (later matching rules win).
#[derive(Clone, Debug, Default)]
pub struct IgnoreRules {
    patterns: Vec<IgnorePattern>,
}

impl IgnoreRules {
    pub fn new() -> Self {
        Self::default()
    }

    /// Parses rules from a `.gitignore` file scoped to repo-relative `base_dir` (`""` for root).
    pub fn add_file(&mut self, base_dir: &str, contents: &str) {
        let base = base_dir.trim_matches('/').to_string();
        for raw_line in contents.lines() {
            let line = raw_line.trim_end_matches('\r');
            let trimmed = line.trim_end();
            if trimmed.is_empty() || trimmed.starts_with('#') {
                continue;
            }
            let (negated, mut pat) = if trimmed.starts_with("\\#") || trimmed.starts_with("\\!") {
                (false, &trimmed[1..]) // keep `#` / `!` literal
            } else if let Some(rest) = trimmed.strip_prefix('!') {
                (true, rest)
            } else {
                (false, trimmed)
            };
            let dir_only = pat.ends_with('/');
            if dir_only {
                pat = pat.trim_end_matches('/');
            }
            let anchored = pat.starts_with('/') || pat.contains('/');
            if let Some(rest) = pat.strip_prefix('/') {
                pat = rest;
            }
            if pat.is_empty() {
                continue;
            }
            self.patterns.push(IgnorePattern {
                base_dir: base.clone(),
                pattern: pat.to_string(),
                negated,
                dir_only,
                anchored,
            });
        }
    }

    /// Reports whether repo-relative `rel_path` (forward slashes) is ignored.
    pub fn is_ignored(&self, rel_path: &str, is_dir: bool) -> bool {
        let p = rel_path.trim_matches('/');
        if p == ".git" || p.starts_with(".git/") {
            return true;
        }
        let mut ignored = false;
        for rule in &self.patterns {
            if rule.dir_only && !is_dir {
                continue;
            }
            let scoped = if rule.base_dir.is_empty() {
                p
            } else if let Some(rest) = p.strip_prefix(&rule.base_dir) {
                if let Some(after) = rest.strip_prefix('/') {
                    after
                } else {
                    continue;
                }
            } else {
                continue;
            };
            let matched = if rule.anchored {
                glob_match(&rule.pattern, scoped)
            } else {
                let name = scoped.rsplit('/').next().unwrap_or(scoped);
                glob_match(&rule.pattern, name) || glob_match(&rule.pattern, scoped)
            };
            if matched {
                ignored = !rule.negated;
            }
        }
        ignored
    }
}

/// Simple `*` / `**` / `?` glob matcher matching Git path conventions.
pub fn glob_match(pattern: &str, text: &str) -> bool {
    let p: Vec<char> = pattern.chars().collect();
    let t: Vec<char> = text.chars().collect();
    glob_match_inner(&p, &t)
}

fn glob_match_inner(p: &[char], t: &[char]) -> bool {
    let mut pi = 0usize;
    let mut ti = 0usize;
    let mut star_pi: Option<usize> = None;
    let mut star_ti = 0usize;

    while ti < t.len() {
        if pi < p.len() && p[pi] == '[' {
            if let Some((matched, next_pi)) = match_char_class(&p[pi..], t[ti]) {
                if matched {
                    pi += next_pi;
                    ti += 1;
                    continue;
                }
            }
        }
        if pi < p.len() && (p[pi] == '?' || p[pi] == t[ti]) && p[pi] != '*' && p[pi] != '[' {
            pi += 1;
            ti += 1;
        } else if pi < p.len() && p[pi] == '*' {
            if pi + 1 < p.len() && p[pi + 1] == '*' {
                // `**` matches across `/`
                let mut next_pi = pi + 2;
                if next_pi < p.len() && p[next_pi] == '/' {
                    next_pi += 1;
                }
                for k in ti..=t.len() {
                    if glob_match_inner(&p[next_pi..], &t[k..]) {
                        return true;
                    }
                }
                return false;
            }
            star_pi = Some(pi);
            star_ti = ti;
            pi += 1;
        } else if let Some(sp) = star_pi {
            if t[star_ti] == '/' {
                return false;
            }
            star_ti += 1;
            ti = star_ti;
            pi = sp + 1;
        } else {
            return false;
        }
    }

    while pi < p.len() && p[pi] == '*' {
        pi += 1;
    }
    pi == p.len()
}

/// Matches a gitignore `[abc]` / `[a-z]` / `[!a-z]` character class starting at `p[0] == '['`.
/// Returns `Some((matched, consumed_chars))` if a closing `]` is found.
fn match_char_class(p: &[char], ch: char) -> Option<(bool, usize)> {
    if p.first() != Some(&'[') || ch == '/' {
        return None;
    }
    let mut i = 1usize;
    let negate = matches!(p.get(i), Some('!' | '^'));
    if negate {
        i += 1;
    }
    let mut hit = false;
    while i < p.len() {
        if p[i] == ']' && i > 1 + usize::from(negate) {
            return Some((if negate { !hit } else { hit }, i + 1));
        }
        if i + 2 < p.len() && p[i + 1] == '-' && p[i + 2] != ']' {
            if ch >= p[i] && ch <= p[i + 2] {
                hit = true;
            }
            i += 3;
        } else {
            if ch == p[i] {
                hit = true;
            }
            i += 1;
        }
    }
    None
}
