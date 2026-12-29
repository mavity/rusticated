//! Myers O(ND) line diff, unified & side-by-side row builders, hunk indexing,
//! and word-level intraline diff ranges ported from Go `kabibi/ui/editor/diff.go`.

const MAX_MYERS_EDIT_DISTANCE: usize = 4000;

/// Kind of a diff row.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DiffRowKind {
    Equal,
    Delete,
    Add,
    Filler,
}

/// A single row in Unified Diff view.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct UnifiedDiffRow {
    pub kind: DiffRowKind,
    pub old_line: Option<usize>, // 1-based
    pub new_line: Option<usize>, // 1-based
    pub text: String,
    pub intra_ranges: Vec<(usize, usize)>, // char ranges [start, end)
}

/// One half (left or right) of a Side-by-Side Diff row.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SideCell {
    pub kind: DiffRowKind,
    pub line_no: Option<usize>, // 1-based
    pub text: String,
    pub intra_ranges: Vec<(usize, usize)>,
}

/// A paired row in Side-by-Side Diff view.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SideBySideDiffRow {
    pub left: SideCell,
    pub right: SideCell,
}

/// Computed diff result containing both Unified and Side-by-Side projections.
#[derive(Clone, Debug, Default)]
pub struct DiffResult {
    pub unified: Vec<UnifiedDiffRow>,
    pub sbs: Vec<SideBySideDiffRow>,
    pub hunks_uni: Vec<usize>,
    pub hunks_sbs: Vec<usize>,
    pub added: usize,
    pub deleted: usize,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum EditOp {
    Equal(usize, usize),
    Delete(usize),
    Add(usize),
}

/// Computes Myers O(ND) line diff between `old_lines` and `new_lines`.
pub fn compute_diff(old_lines: &[String], new_lines: &[String]) -> DiffResult {
    let ops = myers_diff_ops(old_lines, new_lines);
    let mut res = DiffResult::default();

    // Group consecutive Delete/Add runs so we can compute intraline word diffs
    // and pair them cleanly for Side-by-Side view.
    let mut i = 0usize;
    let mut prev_was_change_uni = false;
    let mut prev_was_change_sbs = false;

    while i < ops.len() {
        match ops[i] {
            EditOp::Equal(oi, ni) => {
                let text = new_lines[ni].clone();
                res.unified.push(UnifiedDiffRow {
                    kind: DiffRowKind::Equal,
                    old_line: Some(oi + 1),
                    new_line: Some(ni + 1),
                    text: text.clone(),
                    intra_ranges: Vec::new(),
                });
                res.sbs.push(SideBySideDiffRow {
                    left: SideCell {
                        kind: DiffRowKind::Equal,
                        line_no: Some(oi + 1),
                        text: old_lines[oi].clone(),
                        intra_ranges: Vec::new(),
                    },
                    right: SideCell {
                        kind: DiffRowKind::Equal,
                        line_no: Some(ni + 1),
                        text,
                        intra_ranges: Vec::new(),
                    },
                });
                prev_was_change_uni = false;
                prev_was_change_sbs = false;
                i += 1;
            }
            EditOp::Delete(_) | EditOp::Add(_) => {
                let mut dels = Vec::new();
                let mut adds = Vec::new();
                while i < ops.len() {
                    match ops[i] {
                        EditOp::Delete(oi) => {
                            dels.push(oi);
                            i += 1;
                        }
                        EditOp::Add(ni) => {
                            adds.push(ni);
                            i += 1;
                        }
                        EditOp::Equal(_, _) => break,
                    }
                }
                res.deleted += dels.len();
                res.added += adds.len();

                if !prev_was_change_uni {
                    res.hunks_uni.push(res.unified.len());
                    prev_was_change_uni = true;
                }
                if !prev_was_change_sbs {
                    res.hunks_sbs.push(res.sbs.len());
                    prev_was_change_sbs = true;
                }

                let pair_count = dels.len().min(adds.len());
                let mut del_intras = vec![Vec::new(); dels.len()];
                let mut add_intras = vec![Vec::new(); adds.len()];
                for k in 0..pair_count {
                    let (di, ai) = compute_intraline_ranges(&old_lines[dels[k]], &new_lines[adds[k]]);
                    del_intras[k] = di;
                    add_intras[k] = ai;
                }

                for (k, &oi) in dels.iter().enumerate() {
                    res.unified.push(UnifiedDiffRow {
                        kind: DiffRowKind::Delete,
                        old_line: Some(oi + 1),
                        new_line: None,
                        text: old_lines[oi].clone(),
                        intra_ranges: del_intras[k].clone(),
                    });
                }
                for (k, &ni) in adds.iter().enumerate() {
                    res.unified.push(UnifiedDiffRow {
                        kind: DiffRowKind::Add,
                        old_line: None,
                        new_line: Some(ni + 1),
                        text: new_lines[ni].clone(),
                        intra_ranges: add_intras[k].clone(),
                    });
                }

                let sbs_rows = dels.len().max(adds.len());
                for k in 0..sbs_rows {
                    let left = if k < dels.len() {
                        let oi = dels[k];
                        SideCell {
                            kind: DiffRowKind::Delete,
                            line_no: Some(oi + 1),
                            text: old_lines[oi].clone(),
                            intra_ranges: del_intras[k].clone(),
                        }
                    } else {
                        SideCell {
                            kind: DiffRowKind::Filler,
                            line_no: None,
                            text: String::new(),
                            intra_ranges: Vec::new(),
                        }
                    };
                    let right = if k < adds.len() {
                        let ni = adds[k];
                        SideCell {
                            kind: DiffRowKind::Add,
                            line_no: Some(ni + 1),
                            text: new_lines[ni].clone(),
                            intra_ranges: add_intras[k].clone(),
                        }
                    } else {
                        SideCell {
                            kind: DiffRowKind::Filler,
                            line_no: None,
                            text: String::new(),
                            intra_ranges: Vec::new(),
                        }
                    };
                    res.sbs.push(SideBySideDiffRow { left, right });
                }
            }
        }
    }

    res
}

fn myers_diff_ops(a: &[String], b: &[String]) -> Vec<EditOp> {
    // Strip identical leading/trailing lines first (matching Go `editor/diff.go`)
    // so small edits in large files execute in O(changed) time.
    let mut prefix = 0usize;
    let min_len = a.len().min(b.len());
    while prefix < min_len && a[prefix] == b[prefix] {
        prefix += 1;
    }
    let mut suffix = 0usize;
    while suffix + prefix < min_len && a[a.len() - 1 - suffix] == b[b.len() - 1 - suffix] {
        suffix += 1;
    }

    let a_mid = &a[prefix..a.len() - suffix];
    let b_mid = &b[prefix..b.len() - suffix];
    let mut out = Vec::with_capacity(a.len() + b.len());
    for i in 0..prefix {
        out.push(EditOp::Equal(i, i));
    }
    for op in myers_diff_core(a_mid, b_mid) {
        match op {
            EditOp::Equal(oi, ni) => out.push(EditOp::Equal(oi + prefix, ni + prefix)),
            EditOp::Delete(oi) => out.push(EditOp::Delete(oi + prefix)),
            EditOp::Add(ni) => out.push(EditOp::Add(ni + prefix)),
        }
    }
    for s in 0..suffix {
        out.push(EditOp::Equal(
            a.len() - suffix + s,
            b.len() - suffix + s,
        ));
    }
    out
}

fn myers_diff_core(a: &[String], b: &[String]) -> Vec<EditOp> {
    let n = a.len();
    let m = b.len();
    if n == 0 {
        return (0..m).map(EditOp::Add).collect();
    }
    if m == 0 {
        return (0..n).map(EditOp::Delete).collect();
    }
    let max_d = (n + m).min(MAX_MYERS_EDIT_DISTANCE);
    let offset = max_d as isize;
    let mut v = vec![0isize; 2 * max_d + 1];
    let mut trace: Vec<Vec<isize>> = Vec::new();

    let mut found_d = None;
    'outer: for d in 0..=max_d {
        trace.push(v.clone());
        let d_i = d as isize;
        let mut k = -d_i;
        while k <= d_i {
            let ki = (k + offset) as usize;
            let mut x = if k == -d_i || (k != d_i && v[ki - 1] < v[ki + 1]) {
                v[ki + 1]
            } else {
                v[ki - 1] + 1
            };
            let mut y = x - k;
            while (x as usize) < n && (y as usize) < m && a[x as usize] == b[y as usize] {
                x += 1;
                y += 1;
            }
            v[ki] = x;
            if (x as usize) >= n && (y as usize) >= m {
                found_d = Some(d);
                break 'outer;
            }
            k += 2;
        }
    }

    let Some(final_d) = found_d else {
        // Fallback for giant edit distances: emit all deletes then all adds.
        let mut ops = Vec::with_capacity(n + m);
        for i in 0..n {
            ops.push(EditOp::Delete(i));
        }
        for j in 0..m {
            ops.push(EditOp::Add(j));
        }
        return ops;
    };

    // Backtrack shortest edit script.
    let mut ops = Vec::new();
    let mut x = n as isize;
    let mut y = m as isize;
    for d in (1..=final_d).rev() {
        let prev_v = &trace[d];
        let d_i = d as isize;
        let k = x - y;
        let ki = (k + offset) as usize;
        let prev_k = if k == -d_i || (k != d_i && prev_v[ki - 1] < prev_v[ki + 1]) {
            k + 1
        } else {
            k - 1
        };
        let prev_x = prev_v[(prev_k + offset) as usize];
        let prev_y = prev_x - prev_k;

        while x > prev_x && y > prev_y {
            x -= 1;
            y -= 1;
            ops.push(EditOp::Equal(x as usize, y as usize));
        }
        if x == prev_x {
            y -= 1;
            ops.push(EditOp::Add(y as usize));
        } else {
            x -= 1;
            ops.push(EditOp::Delete(x as usize));
        }
    }
    while x > 0 && y > 0 {
        x -= 1;
        y -= 1;
        ops.push(EditOp::Equal(x as usize, y as usize));
    }
    ops.reverse();
    ops
}

/// Computes common-prefix / common-suffix intraline changed char ranges `(del_ranges, add_ranges)`
/// for a paired deleted/added line (mirrors Go `computeIntralineRanges`).
pub fn compute_intraline_ranges(old_line: &str, new_line: &str) -> (Vec<(usize, usize)>, Vec<(usize, usize)>) {
    let a: Vec<char> = old_line.chars().collect();
    let b: Vec<char> = new_line.chars().collect();
    if a.is_empty() || b.is_empty() {
        return (
            if a.is_empty() { vec![] } else { vec![(0, a.len())] },
            if b.is_empty() { vec![] } else { vec![(0, b.len())] },
        );
    }
    let mut pre = 0usize;
    let min_len = a.len().min(b.len());
    while pre < min_len && a[pre] == b[pre] {
        pre += 1;
    }
    let mut suf = 0usize;
    while suf < (min_len - pre) && a[a.len() - 1 - suf] == b[b.len() - 1 - suf] {
        suf += 1;
    }
    let a_end = a.len().saturating_sub(suf);
    let b_end = b.len().saturating_sub(suf);
    let del_r = if pre < a_end { vec![(pre, a_end)] } else { vec![] };
    let add_r = if pre < b_end { vec![(pre, b_end)] } else { vec![] };
    (del_r, add_r)
}
