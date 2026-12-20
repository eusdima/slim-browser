use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};

#[derive(Debug, Clone)]
pub struct Tier0Outcome {
    pub exit_code: i32,
    pub stdout: String,
    pub stderr: String,
    pub mutated_path: Option<String>,
    pub new_cwd: Option<String>,
}

impl Tier0Outcome {
    fn ok(stdout: String) -> Self {
        Self {
            exit_code: 0,
            stdout,
            stderr: String::new(),
            mutated_path: None,
            new_cwd: None,
        }
    }

    fn err(code: i32, stderr: impl Into<String>) -> Self {
        Self {
            exit_code: code,
            stdout: String::new(),
            stderr: stderr.into(),
            mutated_path: None,
            new_cwd: None,
        }
    }
}

pub fn is_tier0_builtin(cmd: &str) -> bool {
    matches!(
        cmd,
        "ls" | "cat"
            | "head"
            | "tail"
            | "wc"
            | "stat"
            | "pwd"
            | "cd"
            | "mkdir"
            | "rm"
            | "cp"
            | "mv"
            | "realpath"
            | "which"
            | "env"
            | "echo"
            | "true"
            | "false"
            | "tree"
    )
}

fn resolve_path(cwd: &str, p: &str) -> PathBuf {
    let path = Path::new(p);
    if path.is_absolute() {
        path.to_path_buf()
    } else if let Some(rest) = p.strip_prefix("~/") {
        let home = std::env::var("HOME").unwrap_or_else(|_| "/".to_string());
        PathBuf::from(home).join(rest)
    } else if p == "~" {
        PathBuf::from(std::env::var("HOME").unwrap_or_else(|_| "/".to_string()))
    } else {
        Path::new(cwd).join(path)
    }
}

/// Execute a zero-fork in-process builtin.
/// Returns `None` if an unsupported flag requires falling back to Tier 1.
pub fn run_tier0(
    op: &str,
    args: &[String],
    cwd: &str,
    session_env: &BTreeMap<String, String>,
) -> Option<Tier0Outcome> {
    match op {
        "true" => Some(Tier0Outcome::ok(String::new())),
        "false" => Some(Tier0Outcome::err(1, String::new())),
        "pwd" => Some(Tier0Outcome::ok(format!("{cwd}\n"))),
        "echo" => Some(cmd_echo(args)),
        "env" => Some(cmd_env(args, session_env)),
        "cd" => Some(cmd_cd(args, cwd, session_env)),
        "which" => Some(cmd_which(args, session_env)),
        "realpath" => Some(cmd_realpath(args, cwd)),
        "ls" => cmd_ls(args, cwd),
        "cat" => cmd_cat(args, cwd),
        "head" => cmd_head(args, cwd),
        "tail" => cmd_tail(args, cwd),
        "wc" => cmd_wc(args, cwd),
        "stat" => cmd_stat(args, cwd),
        "mkdir" => Some(cmd_mkdir(args, cwd)),
        "rm" => Some(cmd_rm(args, cwd)),
        "cp" => Some(cmd_cp(args, cwd)),
        "mv" => Some(cmd_mv(args, cwd)),
        "tree" => Some(cmd_tree(args, cwd)),
        _ => None,
    }
}

fn cmd_echo(args: &[String]) -> Tier0Outcome {
    let (no_newline, rest) = if args.first().map(String::as_str) == Some("-n") {
        (true, &args[1..])
    } else {
        (false, args)
    };
    let mut out = rest.join(" ");
    if !no_newline {
        out.push('\n');
    }
    Tier0Outcome::ok(out)
}

fn cmd_env(args: &[String], session_env: &BTreeMap<String, String>) -> Tier0Outcome {
    if !args.is_empty() {
        return Tier0Outcome::err(1, "tier0 env does not accept command arguments\n");
    }
    let mut merged: BTreeMap<String, String> = std::env::vars().collect();
    for (k, v) in session_env {
        merged.insert(k.clone(), v.clone());
    }
    let mut out = String::new();
    for (k, v) in merged {
        out.push_str(&k);
        out.push('=');
        out.push_str(&v);
        out.push('\n');
    }
    Tier0Outcome::ok(out)
}

fn cmd_cd(args: &[String], cwd: &str, session_env: &BTreeMap<String, String>) -> Tier0Outcome {
    let target_str = args
        .first()
        .map(String::as_str)
        .unwrap_or_else(|| {
            session_env
                .get("HOME")
                .map(String::as_str)
                .unwrap_or("~")
        });
    let resolved = resolve_path(cwd, target_str);
    match fs::canonicalize(&resolved) {
        Ok(canon) if canon.is_dir() => {
            let new_cwd = canon.to_string_lossy().into_owned();
            Tier0Outcome {
                exit_code: 0,
                stdout: format!("{new_cwd}\n"),
                stderr: String::new(),
                mutated_path: None,
                new_cwd: Some(new_cwd),
            }
        }
        Ok(_) => Tier0Outcome::err(1, format!("cd: not a directory: {target_str}\n")),
        Err(e) => Tier0Outcome::err(1, format!("cd: {target_str}: {e}\n")),
    }
}

fn cmd_which(args: &[String], session_env: &BTreeMap<String, String>) -> Tier0Outcome {
    if args.is_empty() {
        return Tier0Outcome::err(1, "which: missing command name\n");
    }
    let path_var = session_env
        .get("PATH")
        .cloned()
        .or_else(|| std::env::var("PATH").ok())
        .unwrap_or_default();
    let mut out = String::new();
    let mut all_found = true;

    for name in args {
        if name.starts_with('-') {
            continue;
        }
        let mut found = None;
        if name.contains('/') {
            let p = Path::new(name);
            if is_executable(p) {
                found = Some(p.to_path_buf());
            }
        } else {
            for dir in path_var.split(':') {
                if dir.is_empty() {
                    continue;
                }
                let candidate = Path::new(dir).join(name);
                if is_executable(&candidate) {
                    found = Some(candidate);
                    break;
                }
            }
        }
        match found {
            Some(p) => {
                out.push_str(&p.to_string_lossy());
                out.push('\n');
            }
            None => {
                all_found = false;
            }
        }
    }

    Tier0Outcome {
        exit_code: if all_found { 0 } else { 1 },
        stdout: out,
        stderr: String::new(),
        mutated_path: None,
        new_cwd: None,
    }
}

fn is_executable(p: &Path) -> bool {
    fs::metadata(p)
        .map(|m| m.is_file() && (m.permissions().mode() & 0o111 != 0))
        .unwrap_or(false)
}

fn cmd_realpath(args: &[String], cwd: &str) -> Tier0Outcome {
    if args.is_empty() {
        return match fs::canonicalize(cwd) {
            Ok(p) => Tier0Outcome::ok(format!("{}\n", p.display())),
            Err(e) => Tier0Outcome::err(1, format!("realpath: {e}\n")),
        };
    }
    let mut out = String::new();
    let mut err = String::new();
    let mut code = 0;
    for arg in args {
        if arg.starts_with('-') {
            continue;
        }
        let p = resolve_path(cwd, arg);
        match fs::canonicalize(&p) {
            Ok(c) => {
                out.push_str(&c.to_string_lossy());
                out.push('\n');
            }
            Err(e) => {
                code = 1;
                err.push_str(&format!("realpath: {arg}: {e}\n"));
            }
        }
    }
    Tier0Outcome {
        exit_code: code,
        stdout: out,
        stderr: err,
        mutated_path: None,
        new_cwd: None,
    }
}

fn cmd_ls(args: &[String], cwd: &str) -> Option<Tier0Outcome> {
    let mut show_all = false;
    let mut long_fmt = false;
    let mut paths: Vec<String> = Vec::new();

    for arg in args {
        if arg.starts_with('-') && arg.len() > 1 {
            for ch in arg[1..].chars() {
                match ch {
                    'a' | 'A' => show_all = true,
                    'l' => long_fmt = true,
                    '1' | 'h' | 'F' => {}
                    _ => return None, // Fallback to Tier 1 for exotic flags
                }
            }
        } else {
            paths.push(arg.clone());
        }
    }
    if paths.is_empty() {
        paths.push(".".to_string());
    }

    let mut out = String::new();
    let mut err = String::new();
    let mut code = 0;
    let multi = paths.len() > 1;

    for (i, raw_p) in paths.iter().enumerate() {
        let p = resolve_path(cwd, raw_p);
        let meta = match fs::symlink_metadata(&p) {
            Ok(m) => m,
            Err(e) => {
                code = 1;
                err.push_str(&format!("ls: {raw_p}: {e}\n"));
                continue;
            }
        };

        if !meta.is_dir() {
            format_ls_entry(&mut out, raw_p, &meta, long_fmt);
            continue;
        }

        if multi {
            if i > 0 {
                out.push('\n');
            }
            out.push_str(raw_p);
            out.push_str(":\n");
        }

        let rd = match fs::read_dir(&p) {
            Ok(r) => r,
            Err(e) => {
                code = 1;
                err.push_str(&format!("ls: {raw_p}: {e}\n"));
                continue;
            }
        };

        let mut entries: Vec<(String, Option<fs::Metadata>)> = Vec::new();
        for entry in rd.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if !show_all && name.starts_with('.') {
                continue;
            }
            let m = if long_fmt { entry.metadata().ok() } else { None };
            entries.push((name, m));
        }
        entries.sort_by(|a, b| a.0.cmp(&b.0));

        for (name, m) in entries {
            if let Some(meta) = m {
                format_ls_entry(&mut out, &name, &meta, true);
            } else {
                out.push_str(&name);
                out.push('\n');
            }
        }
    }

    Some(Tier0Outcome {
        exit_code: code,
        stdout: out,
        stderr: err,
        mutated_path: None,
        new_cwd: None,
    })
}

fn format_ls_entry(out: &mut String, name: &str, meta: &fs::Metadata, long_fmt: bool) {
    if !long_fmt {
        out.push_str(name);
        out.push('\n');
        return;
    }
    let kind = if meta.is_dir() {
        'd'
    } else if meta.file_type().is_symlink() {
        'l'
    } else {
        '-'
    };
    let mode = meta.permissions().mode() & 0o7777;
    let size = meta.len();
    out.push_str(&format!("{kind}{mode:04o} {size:>10} {name}\n"));
}

fn cmd_cat(args: &[String], cwd: &str) -> Option<Tier0Outcome> {
    let mut numbered = false;
    let mut files: Vec<String> = Vec::new();
    for arg in args {
        if arg == "-n" {
            numbered = true;
        } else if arg.starts_with('-') && arg.len() > 1 {
            return None;
        } else {
            files.push(arg.clone());
        }
    }
    if files.is_empty() {
        return None;
    }
    let mut out = String::new();
    let mut err = String::new();
    let mut code = 0;
    let mut lineno = 1usize;

    for f in &files {
        let p = resolve_path(cwd, f);
        match fs::read_to_string(&p) {
            Ok(content) => {
                if numbered {
                    for line in content.lines() {
                        out.push_str(&format!("{lineno:>6}\t{line}\n"));
                        lineno += 1;
                    }
                } else {
                    out.push_str(&content);
                }
            }
            Err(e) => {
                code = 1;
                err.push_str(&format!("cat: {f}: {e}\n"));
            }
        }
    }

    Some(Tier0Outcome {
        exit_code: code,
        stdout: out,
        stderr: err,
        mutated_path: None,
        new_cwd: None,
    })
}

fn parse_head_tail_args(args: &[String]) -> Option<(usize, Vec<String>)> {
    let mut count = 10usize;
    let mut files = Vec::new();
    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        if arg == "-n" {
            i += 1;
            count = args.get(i)?.parse().ok()?;
        } else if let Some(rest) = arg.strip_prefix("-n") {
            count = rest.parse().ok()?;
        } else if let Some(rest) = arg.strip_prefix('-') {
            if let Ok(n) = rest.parse::<usize>() {
                count = n;
            } else {
                return None;
            }
        } else {
            files.push(arg.clone());
        }
        i += 1;
    }
    if files.is_empty() {
        return None;
    }
    Some((count, files))
}

fn cmd_head(args: &[String], cwd: &str) -> Option<Tier0Outcome> {
    let (count, files) = parse_head_tail_args(args)?;
    let mut out = String::new();
    let mut err = String::new();
    let mut code = 0;
    let multi = files.len() > 1;

    for (idx, f) in files.iter().enumerate() {
        let p = resolve_path(cwd, f);
        match fs::read_to_string(&p) {
            Ok(content) => {
                if multi {
                    if idx > 0 {
                        out.push('\n');
                    }
                    out.push_str(&format!("==> {f} <==\n"));
                }
                for line in content.lines().take(count) {
                    out.push_str(line);
                    out.push('\n');
                }
            }
            Err(e) => {
                code = 1;
                err.push_str(&format!("head: {f}: {e}\n"));
            }
        }
    }
    Some(Tier0Outcome {
        exit_code: code,
        stdout: out,
        stderr: err,
        mutated_path: None,
        new_cwd: None,
    })
}

fn cmd_tail(args: &[String], cwd: &str) -> Option<Tier0Outcome> {
    let (count, files) = parse_head_tail_args(args)?;
    let mut out = String::new();
    let mut err = String::new();
    let mut code = 0;
    let multi = files.len() > 1;

    for (idx, f) in files.iter().enumerate() {
        let p = resolve_path(cwd, f);
        match fs::read_to_string(&p) {
            Ok(content) => {
                if multi {
                    if idx > 0 {
                        out.push('\n');
                    }
                    out.push_str(&format!("==> {f} <==\n"));
                }
                let lines: Vec<&str> = content.lines().collect();
                let start = lines.len().saturating_sub(count);
                for line in &lines[start..] {
                    out.push_str(line);
                    out.push('\n');
                }
            }
            Err(e) => {
                code = 1;
                err.push_str(&format!("tail: {f}: {e}\n"));
            }
        }
    }
    Some(Tier0Outcome {
        exit_code: code,
        stdout: out,
        stderr: err,
        mutated_path: None,
        new_cwd: None,
    })
}

fn cmd_wc(args: &[String], cwd: &str) -> Option<Tier0Outcome> {
    let mut lines_only = false;
    let mut words_only = false;
    let mut bytes_only = false;
    let mut files = Vec::new();

    for arg in args {
        if arg.starts_with('-') && arg.len() > 1 {
            for ch in arg[1..].chars() {
                match ch {
                    'l' => lines_only = true,
                    'w' => words_only = true,
                    'c' | 'm' => bytes_only = true,
                    _ => return None,
                }
            }
        } else {
            files.push(arg.clone());
        }
    }
    if files.is_empty() {
        return None;
    }
    let show_all = !lines_only && !words_only && !bytes_only;
    let mut out = String::new();
    let mut err = String::new();
    let mut code = 0;
    let (mut tot_l, mut tot_w, mut tot_b) = (0usize, 0usize, 0usize);

    for f in &files {
        let p = resolve_path(cwd, f);
        match fs::read(&p) {
            Ok(bytes) => {
                let l = memchr::memchr_iter(b'\n', &bytes).count();
                let w = String::from_utf8_lossy(&bytes).split_whitespace().count();
                let b = bytes.len();
                tot_l += l;
                tot_w += w;
                tot_b += b;
                format_wc_line(&mut out, l, w, b, f, show_all, lines_only, words_only, bytes_only);
            }
            Err(e) => {
                code = 1;
                err.push_str(&format!("wc: {f}: {e}\n"));
            }
        }
    }
    if files.len() > 1 {
        format_wc_line(&mut out, tot_l, tot_w, tot_b, "total", show_all, lines_only, words_only, bytes_only);
    }

    Some(Tier0Outcome {
        exit_code: code,
        stdout: out,
        stderr: err,
        mutated_path: None,
        new_cwd: None,
    })
}

#[allow(clippy::too_many_arguments)]
fn format_wc_line(
    out: &mut String,
    l: usize,
    w: usize,
    b: usize,
    name: &str,
    show_all: bool,
    lines_only: bool,
    words_only: bool,
    bytes_only: bool,
) {
    if show_all || lines_only {
        out.push_str(&format!("{l:>8} "));
    }
    if show_all || words_only {
        out.push_str(&format!("{w:>8} "));
    }
    if show_all || bytes_only {
        out.push_str(&format!("{b:>8} "));
    }
    out.push_str(name);
    out.push('\n');
}

fn cmd_stat(args: &[String], cwd: &str) -> Option<Tier0Outcome> {
    let mut files = Vec::new();
    for arg in args {
        if arg.starts_with('-') {
            return None;
        }
        files.push(arg.clone());
    }
    if files.is_empty() {
        return None;
    }
    let mut out = String::new();
    let mut err = String::new();
    let mut code = 0;

    for f in &files {
        let p = resolve_path(cwd, f);
        match fs::symlink_metadata(&p) {
            Ok(m) => {
                let kind = if m.is_dir() {
                    "dir"
                } else if m.file_type().is_symlink() {
                    "symlink"
                } else {
                    "file"
                };
                out.push_str(&format!(
                    "{f}: type={kind} size={} mode={:04o} mtime={}\n",
                    m.len(),
                    m.permissions().mode() & 0o7777,
                    m.mtime()
                ));
            }
            Err(e) => {
                code = 1;
                err.push_str(&format!("stat: {f}: {e}\n"));
            }
        }
    }
    Some(Tier0Outcome {
        exit_code: code,
        stdout: out,
        stderr: err,
        mutated_path: None,
        new_cwd: None,
    })
}

fn cmd_mkdir(args: &[String], cwd: &str) -> Tier0Outcome {
    let mut parents = false;
    let mut dirs = Vec::new();
    for arg in args {
        if arg == "-p" {
            parents = true;
        } else if !arg.starts_with('-') {
            dirs.push(arg.clone());
        }
    }
    if dirs.is_empty() {
        return Tier0Outcome::err(1, "mkdir: missing operand\n");
    }
    let mut err = String::new();
    let mut code = 0;
    let mut mutated = None;
    for d in &dirs {
        let p = resolve_path(cwd, d);
        let res = if parents {
            fs::create_dir_all(&p)
        } else {
            fs::create_dir(&p)
        };
        match res {
            Ok(()) => mutated = Some(p.to_string_lossy().into_owned()),
            Err(e) => {
                code = 1;
                err.push_str(&format!("mkdir: {d}: {e}\n"));
            }
        }
    }
    Tier0Outcome {
        exit_code: code,
        stdout: String::new(),
        stderr: err,
        mutated_path: mutated,
        new_cwd: None,
    }
}

fn cmd_rm(args: &[String], cwd: &str) -> Tier0Outcome {
    let mut recursive = false;
    let mut force = false;
    let mut targets = Vec::new();
    for arg in args {
        if arg.starts_with('-') && arg.len() > 1 {
            for ch in arg[1..].chars() {
                match ch {
                    'r' | 'R' => recursive = true,
                    'f' => force = true,
                    _ => {}
                }
            }
        } else {
            targets.push(arg.clone());
        }
    }
    if targets.is_empty() {
        return Tier0Outcome::err(1, "rm: missing operand\n");
    }
    let mut err = String::new();
    let mut code = 0;
    let mut mutated = None;
    for t in &targets {
        let p = resolve_path(cwd, t);
        if !p.exists() && fs::symlink_metadata(&p).is_err() {
            if !force {
                code = 1;
                err.push_str(&format!("rm: {t}: No such file or directory\n"));
            }
            continue;
        }
        let is_dir = fs::symlink_metadata(&p).map(|m| m.is_dir()).unwrap_or(false);
        let res = if is_dir {
            if recursive {
                fs::remove_dir_all(&p)
            } else {
                Err(std::io::Error::other("is a directory (use -r)"))
            }
        } else {
            fs::remove_file(&p)
        };
        match res {
            Ok(()) => mutated = Some(p.to_string_lossy().into_owned()),
            Err(e) => {
                code = 1;
                err.push_str(&format!("rm: {t}: {e}\n"));
            }
        }
    }
    Tier0Outcome {
        exit_code: code,
        stdout: String::new(),
        stderr: err,
        mutated_path: mutated,
        new_cwd: None,
    }
}

fn cmd_cp(args: &[String], cwd: &str) -> Tier0Outcome {
    let mut recursive = false;
    let mut paths = Vec::new();
    for arg in args {
        if arg.starts_with('-') && arg.len() > 1 {
            if arg.contains('r') || arg.contains('R') {
                recursive = true;
            }
        } else {
            paths.push(arg.clone());
        }
    }
    if paths.len() < 2 {
        return Tier0Outcome::err(1, "cp: missing source or destination\n");
    }
    let dst = resolve_path(cwd, paths.last().unwrap());
    let srcs = &paths[..paths.len() - 1];
    let dst_is_dir = dst.is_dir();

    let mut err = String::new();
    let mut code = 0;
    let mut mutated = None;

    for s in srcs {
        let src = resolve_path(cwd, s);
        let target = if dst_is_dir {
            match src.file_name() {
                Some(name) => dst.join(name),
                None => dst.clone(),
            }
        } else {
            dst.clone()
        };
        let res = if src.is_dir() {
            if recursive {
                copy_dir_recursive(&src, &target)
            } else {
                Err(std::io::Error::other("is a directory (use -r)"))
            }
        } else {
            fs::copy(&src, &target).map(|_| ())
        };
        match res {
            Ok(()) => mutated = Some(target.to_string_lossy().into_owned()),
            Err(e) => {
                code = 1;
                err.push_str(&format!("cp: {s}: {e}\n"));
            }
        }
    }

    Tier0Outcome {
        exit_code: code,
        stdout: String::new(),
        stderr: err,
        mutated_path: mutated,
        new_cwd: None,
    }
}

fn copy_dir_recursive(src: &Path, dst: &Path) -> std::io::Result<()> {
    fs::create_dir_all(dst)?;
    for entry in fs::read_dir(src)? {
        let entry = entry?;
        let ty = entry.file_type()?;
        let dst_path = dst.join(entry.file_name());
        if ty.is_dir() {
            copy_dir_recursive(&entry.path(), &dst_path)?;
        } else {
            fs::copy(entry.path(), dst_path)?;
        }
    }
    Ok(())
}

fn cmd_mv(args: &[String], cwd: &str) -> Tier0Outcome {
    let paths: Vec<&String> = args.iter().filter(|a| !a.starts_with('-')).collect();
    if paths.len() < 2 {
        return Tier0Outcome::err(1, "mv: missing source or destination\n");
    }
    let dst = resolve_path(cwd, paths.last().unwrap());
    let dst_is_dir = dst.is_dir();
    let mut err = String::new();
    let mut code = 0;
    let mut mutated = None;

    for s in &paths[..paths.len() - 1] {
        let src = resolve_path(cwd, s);
        let target = if dst_is_dir {
            match src.file_name() {
                Some(name) => dst.join(name),
                None => dst.clone(),
            }
        } else {
            dst.clone()
        };
        match fs::rename(&src, &target) {
            Ok(()) => mutated = Some(target.to_string_lossy().into_owned()),
            Err(e) => {
                code = 1;
                err.push_str(&format!("mv: {s}: {e}\n"));
            }
        }
    }
    Tier0Outcome {
        exit_code: code,
        stdout: String::new(),
        stderr: err,
        mutated_path: mutated,
        new_cwd: None,
    }
}

fn cmd_tree(args: &[String], cwd: &str) -> Tier0Outcome {
    let mut max_depth = 3usize;
    let mut root_arg = ".";
    let mut i = 0;
    while i < args.len() {
        if args[i] == "-L" {
            i += 1;
            if let Some(v) = args.get(i).and_then(|s| s.parse().ok()) {
                max_depth = v;
            }
        } else if !args[i].starts_with('-') {
            root_arg = &args[i];
        }
        i += 1;
    }

    let root = resolve_path(cwd, root_arg);
    if !root.is_dir() {
        return Tier0Outcome::err(1, format!("tree: {root_arg}: not a directory\n"));
    }

    let mut out = format!("{root_arg}\n");
    let mut count = 0usize;
    const MAX_ENTRIES: usize = 500;
    walk_tree(&root, "", 0, max_depth, &mut count, MAX_ENTRIES, &mut out);
    if count >= MAX_ENTRIES {
        out.push_str("... [truncated at 500 entries]\n");
    }
    Tier0Outcome::ok(out)
}

fn walk_tree(
    dir: &Path,
    prefix: &str,
    depth: usize,
    max_depth: usize,
    count: &mut usize,
    max_entries: usize,
    out: &mut String,
) {
    if depth >= max_depth || *count >= max_entries {
        return;
    }
    let Ok(rd) = fs::read_dir(dir) else {
        return;
    };
    let mut entries: Vec<_> = rd
        .flatten()
        .filter(|e| {
            let name = e.file_name();
            let s = name.to_string_lossy();
            !s.starts_with('.') && s != "target" && s != "node_modules"
        })
        .collect();
    entries.sort_by_key(|e| e.file_name());

    let len = entries.len();
    for (idx, entry) in entries.into_iter().enumerate() {
        if *count >= max_entries {
            break;
        }
        *count += 1;
        let is_last = idx + 1 == len;
        let branch = if is_last { "└── " } else { "├── " };
        let name = entry.file_name().to_string_lossy().into_owned();
        let is_dir = entry.file_type().map(|t| t.is_dir()).unwrap_or(false);
        out.push_str(prefix);
        out.push_str(branch);
        out.push_str(&name);
        if is_dir {
            out.push('/');
        }
        out.push('\n');

        if is_dir {
            let next_prefix = format!("{prefix}{}", if is_last { "    " } else { "│   " });
            walk_tree(&entry.path(), &next_prefix, depth + 1, max_depth, count, max_entries, out);
        }
    }
}
