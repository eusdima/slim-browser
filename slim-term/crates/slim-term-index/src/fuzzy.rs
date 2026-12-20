use crate::scanner::{FileEntry, glob_matches};
use slim_term_proto::FileMatch;

/// ARM64 NEON SIMD fuzzy file finder powered by `frizbee`.
pub fn find_files(
    files: &[FileEntry],
    query: &str,
    glob: Option<&str>,
    limit: usize,
) -> Vec<FileMatch> {
    if limit == 0 || files.is_empty() {
        return Vec::new();
    }

    let glob_pat = glob.filter(|g| !g.is_empty());

    // Empty query: return first `limit` matching paths directly.
    if query.is_empty() {
        let mut out = Vec::with_capacity(limit.min(files.len()));
        for f in files {
            if let Some(g) = glob_pat {
                if !glob_matches(g, &f.rel_path) {
                    continue;
                }
            }
            out.push(FileMatch {
                path: f.rel_path.clone(),
                score: 0,
                size: f.size,
            });
            if out.len() >= limit {
                break;
            }
        }
        return out;
    }

    // Build haystack slice + index mapping when glob filtering is active.
    let mut haystacks: Vec<&str> = Vec::with_capacity(files.len());
    let mut file_indices: Vec<usize> = Vec::with_capacity(files.len());
    for (idx, f) in files.iter().enumerate() {
        if let Some(g) = glob_pat {
            if !glob_matches(g, &f.rel_path) {
                continue;
            }
        }
        haystacks.push(f.rel_path.as_str());
        file_indices.push(idx);
    }

    if haystacks.is_empty() {
        return Vec::new();
    }

    let config = frizbee::Config {
        max_typos: Some(0),
        ..Default::default()
    };

    let mut matcher = frizbee::Matcher::new(query, &config);
    let matches = matcher.match_list(&haystacks);
    let q_lower = query.to_ascii_lowercase();

    let mut ranked: Vec<FileMatch> = matches
        .into_iter()
        .map(|m| {
            let f = &files[file_indices[m.index as usize]];
            let boost = basename_boost(&f.rel_path, &q_lower);
            FileMatch {
                path: f.rel_path.clone(),
                score: (m.score as u32).saturating_add(boost),
                size: f.size,
            }
        })
        .collect();

    ranked.sort_unstable_by(|a, b| {
        b.score
            .cmp(&a.score)
            .then_with(|| {
                let a_base = a.path.rsplit('/').next().unwrap_or(&a.path);
                let b_base = b.path.rsplit('/').next().unwrap_or(&b.path);
                a_base.len().cmp(&b_base.len())
            })
            .then_with(|| a.path.len().cmp(&b.path.len()))
            .then_with(|| a.path.cmp(&b.path))
    });
    ranked.truncate(limit);
    ranked
}

fn basename_boost(rel_path: &str, q_lower: &str) -> u32 {
    if q_lower.contains('/') {
        let path_lower = rel_path.to_ascii_lowercase();
        if path_lower == q_lower {
            return 10_000;
        }
        if path_lower.ends_with(q_lower) {
            return 5_000;
        }
        if path_lower.contains(q_lower) {
            return 3_000;
        }
        return 0;
    }

    let basename = rel_path.rsplit('/').next().unwrap_or(rel_path);
    let base_lower = basename.to_ascii_lowercase();
    if base_lower == q_lower {
        return 10_000;
    }
    let stem_lower = base_lower
        .rsplit_once('.')
        .map(|(stem, _)| stem)
        .unwrap_or(&base_lower);
    if stem_lower == q_lower {
        return 8_000;
    }
    if base_lower.starts_with(q_lower) {
        return 5_000;
    }
    if base_lower.contains(q_lower) {
        return 3_000;
    }
    if rel_path.to_ascii_lowercase().contains(q_lower) {
        return 1_000;
    }
    0
}
