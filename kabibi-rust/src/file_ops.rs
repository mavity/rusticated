use std::io;

pub fn join_path(dir: &str, name: &str) -> String {
    if name.starts_with('/') || (name.len() >= 2 && name.as_bytes()[1] == b':') {
        return name.to_string();
    }
    if dir == "." || dir.is_empty() {
        return name.to_string();
    }
    if dir.ends_with('/') || dir.ends_with('\\') {
        format!("{}{}", dir, name)
    } else {
        format!("{}/{}", dir, name)
    }
}

pub fn base_name(path: &str) -> &str {
    let trimmed = path.trim_end_matches(['/', '\\']);
    match trimmed.rsplit_once(['/', '\\']) {
        Some((_, tail)) if !tail.is_empty() => tail,
        _ => trimmed,
    }
}

/// Summary returned by recursive checked copy operations.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct CopySummary {
    pub files_copied: usize,
    pub files_skipped: usize,
    pub bytes: u64,
}

/// Recursively copies a file or directory using strictly async `std::fs` operations,
/// honoring `overwrite` when a destination file already exists.
/// Uses an explicit stack to avoid recursive `async fn` boxing overhead.
pub async fn copy_entry_checked(src: &str, dst: &str, overwrite: bool) -> io::Result<CopySummary> {
    let mut stack = vec![(src.to_string(), dst.to_string())];
    let mut summary = CopySummary::default();

    while let Some((cur_src, cur_dst)) = stack.pop() {
        let meta = std::fs::metadata(&cur_src).await?;
        if meta.is_dir() {
            let _ = std::fs::create_dir(&cur_dst).await;
            let entries = std::fs::read_dir(&cur_src).await?;
            for entry in entries {
                if let Ok(entry) = entry {
                    let name = entry.file_name().to_string();
                    if name == "." || name == ".." {
                        continue;
                    }
                    stack.push((join_path(&cur_src, &name), join_path(&cur_dst, &name)));
                }
            }
        } else {
            if !overwrite && std::fs::metadata(&cur_dst).await.is_ok() {
                summary.files_skipped += 1;
                continue;
            }
            summary.bytes += std::fs::copy(&cur_src, &cur_dst).await?;
            summary.files_copied += 1;
        }
    }

    Ok(summary)
}

/// Recursively deletes a file or directory using strictly async `std::fs` operations.
pub async fn delete_entry(path: &str) -> io::Result<()> {
    let meta = std::fs::metadata(path).await?;
    if !meta.is_dir() {
        return std::fs::remove_file(path).await;
    }

    let mut visit = vec![path.to_string()];
    let mut dirs_to_remove = Vec::new();

    while let Some(dir) = visit.pop() {
        dirs_to_remove.push(dir.clone());
        let entries = std::fs::read_dir(&dir).await?;
        for entry in entries {
            if let Ok(entry) = entry {
                let name = entry.file_name().to_string();
                if name == "." || name == ".." {
                    continue;
                }
                let child = join_path(&dir, &name);
                let is_dir = entry.metadata().map(|m| m.is_dir()).unwrap_or(false);
                if is_dir {
                    visit.push(child);
                } else {
                    std::fs::remove_file(&child).await?;
                }
            }
        }
    }

    while let Some(dir) = dirs_to_remove.pop() {
        std::fs::remove_dir(&dir).await?;
    }
    Ok(())
}
