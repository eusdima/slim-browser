pub mod compact;
pub mod tier0;

use regex::Regex;
use rustc_hash::FxHashMap;
use slim_term_index::WorkspaceManager;
use slim_term_proto::{
    DaemonStats, ExecBatchParams, ExecBatchResult, ExecResult, ExecRunParams, FileLeaseConflict,
    FileLeaseParams, FileLeaseResult, FsBuiltinParams, JobSummary, ProcCtlParams, ProcWaitParams,
    SessionPolicyParams, SessionSummary, StreamEvent, TmuxPane, TmuxSendParams,
};
use std::collections::BTreeMap;
use std::ffi::CString;
use std::os::fd::RawFd;
use std::path::{Component, Path, PathBuf};
use std::ptr;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, RwLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const MAX_PTYS: usize = 64;
const MAX_CACHE_ENTRIES: usize = 256;
const CACHE_TTL_SECS: u64 = 60;
const MAX_HEAVY_BUILDS: usize = 3;
const POSIX_SPAWN_CLOEXEC_DEFAULT_MAC: libc::c_short = 0x4000;

// MARK: - Virtual Session

#[derive(Debug, Clone)]
pub struct VirtualSession {
    pub cwd: String,
    pub env: BTreeMap<String, String>,
    pub command_count: u64,
    pub last_exit_code: Option<i32>,
    pub policy: SessionPolicyParams,
}

impl VirtualSession {
    fn new(session_id: &str, cwd: String) -> Self {
        Self {
            cwd,
            env: BTreeMap::new(),
            command_count: 0,
            last_exit_code: None,
            policy: SessionPolicyParams {
                session_id: session_id.to_string(),
                ..SessionPolicyParams::default()
            },
        }
    }

    /// Scrub secret-looking keys before any persistence or export.
    pub fn scrubbed_env(&self) -> BTreeMap<String, String> {
        self.env
            .iter()
            .filter(|(k, _)| !is_secret_key(k))
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect()
    }
}

fn is_secret_key(key: &str) -> bool {
    let upper = key.to_ascii_uppercase();
    const SENSITIVE: &[&str] = &[
        "SECRET",
        "TOKEN",
        "API_KEY",
        "APIKEY",
        "PASSWORD",
        "PASSWD",
        "PASSPHRASE",
        "CREDENTIAL",
        "PRIVATE_KEY",
        "AUTH",
        "AWS_ACCESS_KEY",
    ];
    SENSITIVE.iter().any(|s| upper.contains(s))
}

// MARK: - Cache & Semaphores

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct CacheKey {
    cwd: String,
    fs_gen: u64,
    cmd: String,
    args: Vec<String>,
}

struct CacheEntry {
    result: ExecResult,
    inserted_at: Instant,
    last_used: u64,
}

struct HeavyBuildSemaphore {
    active: Mutex<usize>,
    cvar: Condvar,
    max: usize,
}

impl HeavyBuildSemaphore {
    fn new(max: usize) -> Self {
        Self {
            active: Mutex::new(0),
            cvar: Condvar::new(),
            max,
        }
    }

    fn acquire(self: &Arc<Self>) -> HeavyBuildGuard {
        let mut guard = self.active.lock().unwrap();
        while *guard >= self.max {
            guard = self.cvar.wait(guard).unwrap();
        }
        *guard += 1;
        HeavyBuildGuard {
            sem: Arc::clone(self),
        }
    }
}

struct HeavyBuildGuard {
    sem: Arc<HeavyBuildSemaphore>,
}

impl Drop for HeavyBuildGuard {
    fn drop(&mut self) {
        let mut guard = self.sem.active.lock().unwrap();
        *guard = guard.saturating_sub(1);
        self.sem.cvar.notify_one();
    }
}

struct PtySlotGuard {
    active_ptys: Arc<AtomicUsize>,
}

impl Drop for PtySlotGuard {
    fn drop(&mut self) {
        self.active_ptys.fetch_sub(1, Ordering::AcqRel);
    }
}

// MARK: - Background Job Handle

struct JobState {
    stdout: Vec<u8>,
    stderr: Vec<u8>,
    running: bool,
    exit_code: Option<i32>,
}

pub struct JobHandle {
    pub job_id: String,
    pub session_id: String,
    pub label: Option<String>,
    pub agent_kind: Option<String>,
    pub role: Option<String>,
    pub pid: libc::pid_t,
    pub cwd: String,
    pub tier: String,
    pub is_pty: bool,
    pub started_at: u64,
    started_instant: Instant,
    stdin_fd: Mutex<Option<RawFd>>,
    state: Mutex<JobState>,
    cvar: Condvar,
    notifier: (Mutex<u64>, Condvar),
}

impl JobHandle {
    fn notify_update(&self) {
        let (lock, cvar) = &self.notifier;
        let mut ver = lock.lock().unwrap();
        *ver = ver.wrapping_add(1);
        cvar.notify_all();
    }

    fn resize_pty(&self, cols: u16, rows: u16) -> Result<(), String> {
        if !self.is_pty {
            return Err(format!("job {} is not a PTY", self.job_id));
        }
        let guard = self.stdin_fd.lock().unwrap();
        let Some(fd) = *guard else {
            return Err("PTY master fd is closed".to_string());
        };
        let ws = libc::winsize {
            ws_row: rows,
            ws_col: cols,
            ws_xpixel: 0,
            ws_ypixel: 0,
        };
        let rc = unsafe { libc::ioctl(fd, libc::TIOCSWINSZ, &ws) };
        if rc != 0 {
            Err(format!(
                "TIOCSWINSZ failed: {}",
                std::io::Error::last_os_error()
            ))
        } else {
            Ok(())
        }
    }

    fn close_stdin(&self) {
        if let Some(fd) = self.stdin_fd.lock().unwrap().take() {
            unsafe {
                libc::close(fd);
            }
        }
    }

    fn write_stdin(&self, data: &[u8]) -> Result<usize, String> {
        let guard = self.stdin_fd.lock().unwrap();
        let Some(fd) = *guard else {
            return Err("job stdin is closed".to_string());
        };
        let n = unsafe { libc::write(fd, data.as_ptr().cast(), data.len()) };
        if n < 0 {
            Err(format!("stdin write failed: {}", std::io::Error::last_os_error()))
        } else {
            Ok(n as usize)
        }
    }

    fn send_signal(&self, sig: i32) -> Result<(), String> {
        let rc = unsafe { libc::kill(-self.pid, sig) };
        if rc == 0 {
            Ok(())
        } else {
            let err = std::io::Error::last_os_error();
            if err.raw_os_error() == Some(libc::ESRCH) {
                Ok(())
            } else {
                Err(format!("kill(-{}, {}) failed: {err}", self.pid, sig))
            }
        }
    }
}

impl Drop for JobHandle {
    fn drop(&mut self) {
        self.close_stdin();
    }
}

// MARK: - ExecEngine

pub struct ExecEngine {
    index: Arc<WorkspaceManager>,
    sessions: RwLock<FxHashMap<String, VirtualSession>>,
    leases: RwLock<FxHashMap<String, String>>,
    jobs: RwLock<FxHashMap<String, Arc<JobHandle>>>,
    cache: Mutex<FxHashMap<CacheKey, CacheEntry>>,
    cache_clock: AtomicU64,
    job_seq: AtomicU64,
    active_ptys: Arc<AtomicUsize>,
    heavy_builds: Arc<HeavyBuildSemaphore>,
    cache_hits: AtomicU64,
    cache_misses: AtomicU64,
    tier0_calls: AtomicU64,
    tier1_calls: AtomicU64,
    tier2_calls: AtomicU64,
}

impl ExecEngine {
    pub fn new(index: Arc<WorkspaceManager>) -> Self {
        Self {
            index,
            sessions: RwLock::new(FxHashMap::default()),
            leases: RwLock::new(FxHashMap::default()),
            jobs: RwLock::new(FxHashMap::default()),
            cache: Mutex::new(FxHashMap::default()),
            cache_clock: AtomicU64::new(1),
            job_seq: AtomicU64::new(1),
            active_ptys: Arc::new(AtomicUsize::new(0)),
            heavy_builds: Arc::new(HeavyBuildSemaphore::new(MAX_HEAVY_BUILDS)),
            cache_hits: AtomicU64::new(0),
            cache_misses: AtomicU64::new(0),
            tier0_calls: AtomicU64::new(0),
            tier1_calls: AtomicU64::new(0),
            tier2_calls: AtomicU64::new(0),
        }
    }

    /// Raise RLIMIT_NOFILE to 16384 (clamped to rlim_max) and ignore SIGPIPE.
    pub fn raise_fd_limit() {
        unsafe {
            libc::signal(libc::SIGPIPE, libc::SIG_IGN);
            let mut rl: libc::rlimit = std::mem::zeroed();
            if libc::getrlimit(libc::RLIMIT_NOFILE, &mut rl) == 0 {
                let target: libc::rlim_t = 16384;
                let desired = if rl.rlim_max == libc::RLIM_INFINITY {
                    target
                } else {
                    target.min(rl.rlim_max)
                };
                if rl.rlim_cur < desired {
                    rl.rlim_cur = desired;
                    let _ = libc::setrlimit(libc::RLIMIT_NOFILE, &rl);
                }
            }
        }
    }

    fn next_job_id(&self) -> String {
        let id = self.job_seq.fetch_add(1, Ordering::Relaxed);
        format!("j{id}")
    }

    fn default_cwd() -> String {
        std::env::current_dir()
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_else(|_| "/".to_string())
    }

    fn resolve_session(
        &self,
        session_id: &str,
        cwd_override: Option<&str>,
        extra_env: &BTreeMap<String, String>,
    ) -> (String, BTreeMap<String, String>, SessionPolicyParams) {
        let mut sessions = self.sessions.write().unwrap();
        let sess = sessions
            .entry(session_id.to_string())
            .or_insert_with(|| VirtualSession::new(session_id, Self::default_cwd()));

        let effective_cwd = if let Some(c) = cwd_override {
            let p = std::path::Path::new(c);
            let resolved = if p.is_absolute() {
                p.to_path_buf()
            } else {
                std::path::Path::new(&sess.cwd).join(p)
            };
            std::fs::canonicalize(&resolved)
                .unwrap_or(resolved)
                .to_string_lossy()
                .into_owned()
        } else {
            sess.cwd.clone()
        };

        let mut env = sess.env.clone();
        for (k, v) in extra_env {
            env.insert(k.clone(), v.clone());
        }
        (effective_cwd, env, sess.policy.clone())
    }

    fn record_session_outcome(
        &self,
        session_id: &str,
        exit_code: Option<i32>,
        new_cwd: Option<&str>,
    ) {
        let mut sessions = self.sessions.write().unwrap();
        let sess = sessions
            .entry(session_id.to_string())
            .or_insert_with(|| VirtualSession::new(session_id, Self::default_cwd()));
        sess.command_count += 1;
        if exit_code.is_some() {
            sess.last_exit_code = exit_code;
        }
        if let Some(c) = new_cwd {
            sess.cwd = c.to_string();
        }
    }

    // MARK: - Session Policies & File-Lease Broker

    pub fn set_session_policy(&self, params: SessionPolicyParams) -> SessionPolicyParams {
        let mut sessions = self.sessions.write().unwrap();
        let sess = sessions
            .entry(params.session_id.clone())
            .or_insert_with(|| VirtualSession::new(&params.session_id, Self::default_cwd()));
        sess.policy = params.clone();
        params
    }

    pub fn get_session_policy(&self, session_id: &str) -> SessionPolicyParams {
        let sessions = self.sessions.read().unwrap();
        sessions
            .get(session_id)
            .map(|s| s.policy.clone())
            .unwrap_or_else(|| SessionPolicyParams {
                session_id: session_id.to_string(),
                ..SessionPolicyParams::default()
            })
    }

    pub fn file_lease(&self, params: &FileLeaseParams) -> FileLeaseResult {
        match params.action.as_str() {
            "acquire" => {
                let mut norm_paths = Vec::with_capacity(params.paths.len());
                for p in &params.paths {
                    let norm = normalize_lease_path(p);
                    if !norm_paths.contains(&norm) {
                        norm_paths.push(norm);
                    }
                }
                let mut leases = self.leases.write().unwrap();
                let mut conflicts = Vec::new();
                for path in &norm_paths {
                    if let Some(owner) = leases.get(path) {
                        if owner != &params.session_id {
                            conflicts.push(FileLeaseConflict {
                                path: path.clone(),
                                owner: owner.clone(),
                            });
                        }
                    }
                }
                if !conflicts.is_empty() {
                    return FileLeaseResult {
                        ok: false,
                        acquired: Vec::new(),
                        conflicts,
                        leases: Vec::new(),
                    };
                }
                for path in &norm_paths {
                    leases.insert(path.clone(), params.session_id.clone());
                }
                FileLeaseResult {
                    ok: true,
                    acquired: norm_paths,
                    conflicts: Vec::new(),
                    leases: Vec::new(),
                }
            }
            "release" => {
                let mut leases = self.leases.write().unwrap();
                if params.paths.is_empty() {
                    leases.retain(|_, owner| owner != &params.session_id);
                } else {
                    for p in &params.paths {
                        let norm = normalize_lease_path(p);
                        if leases.get(&norm).map(String::as_str) == Some(params.session_id.as_str())
                        {
                            leases.remove(&norm);
                        }
                    }
                }
                FileLeaseResult {
                    ok: true,
                    acquired: Vec::new(),
                    conflicts: Vec::new(),
                    leases: Vec::new(),
                }
            }
            "list" => {
                let leases = self.leases.read().unwrap();
                let mut out: Vec<FileLeaseConflict> = leases
                    .iter()
                    .map(|(path, owner)| FileLeaseConflict {
                        path: path.clone(),
                        owner: owner.clone(),
                    })
                    .collect();
                out.sort_by(|a, b| a.path.cmp(&b.path));
                FileLeaseResult {
                    ok: true,
                    acquired: Vec::new(),
                    conflicts: Vec::new(),
                    leases: out,
                }
            }
            "check" => {
                let leases = self.leases.read().unwrap();
                let mut conflicts = Vec::new();
                for p in &params.paths {
                    let norm = normalize_lease_path(p);
                    if let Some(owner) = leases.get(&norm) {
                        if owner != &params.session_id {
                            conflicts.push(FileLeaseConflict {
                                path: norm,
                                owner: owner.clone(),
                            });
                        }
                    }
                }
                FileLeaseResult {
                    ok: conflicts.is_empty(),
                    acquired: Vec::new(),
                    conflicts,
                    leases: Vec::new(),
                }
            }
            _ => FileLeaseResult {
                ok: false,
                acquired: Vec::new(),
                conflicts: Vec::new(),
                leases: Vec::new(),
            },
        }
    }

    fn try_acquire_pty_slot(&self) -> Result<PtySlotGuard, String> {
        loop {
            let cur = self.active_ptys.load(Ordering::Acquire);
            if cur >= MAX_PTYS {
                return Err(format!("PTY pool exhausted ({cur}/{MAX_PTYS} active)"));
            }
            if self
                .active_ptys
                .compare_exchange(cur, cur + 1, Ordering::AcqRel, Ordering::Acquire)
                .is_ok()
            {
                return Ok(PtySlotGuard {
                    active_ptys: Arc::clone(&self.active_ptys),
                });
            }
        }
    }

    // MARK: - Tier 0 Builtin Entrypoint

    pub fn run_builtin(&self, params: &FsBuiltinParams) -> ExecResult {
        let start = Instant::now();
        let (cwd, env, policy) =
            self.resolve_session(&params.session_id, params.cwd.as_deref(), &BTreeMap::new());
        let _qos_guard = apply_qos_guard(policy.qos.as_deref());

        if let Err(msg) = check_builtin_policy(&params.op, &params.args, &cwd, &env, &policy) {
            self.record_session_outcome(&params.session_id, Some(126), None);
            return ExecResult {
                session_id: params.session_id.clone(),
                job_id: None,
                tier: "T0".to_string(),
                exit_code: Some(126),
                running: false,
                prompt_detected: None,
                cached: false,
                duration_us: start.elapsed().as_micros() as u64,
                stdout: String::new(),
                stderr: Some(msg.to_string()),
                spill_path: None,
                cwd,
            };
        }

        let job_id = self.next_job_id();

        self.tier0_calls.fetch_add(1, Ordering::Relaxed);

        match tier0::run_tier0(&params.op, &params.args, &cwd, &env) {
            Some(outcome) => {
                if let Some(ref mutated) = outcome.mutated_path {
                    self.index.bump_fs_gen(mutated);
                    self.index.bump_fs_gen(&cwd);
                }
                let final_cwd = outcome.new_cwd.clone().unwrap_or_else(|| cwd.clone());
                self.record_session_outcome(
                    &params.session_id,
                    Some(outcome.exit_code),
                    outcome.new_cwd.as_deref(),
                );
                let compacted = compact::compact_output(&outcome.stdout, &job_id, true);
                let stderr = if outcome.stderr.is_empty() {
                    None
                } else {
                    Some(outcome.stderr)
                };
                ExecResult {
                    session_id: params.session_id.clone(),
                    job_id: None,
                    tier: "T0".to_string(),
                    exit_code: Some(outcome.exit_code),
                    running: false,
                    prompt_detected: None,
                    cached: false,
                    duration_us: start.elapsed().as_micros() as u64,
                    stdout: compacted.text,
                    stderr,
                    spill_path: compacted.spill_path,
                    cwd: final_cwd,
                }
            }
            None => ExecResult {
                session_id: params.session_id.clone(),
                job_id: None,
                tier: "T0".to_string(),
                exit_code: Some(2),
                running: false,
                prompt_detected: None,
                cached: false,
                duration_us: start.elapsed().as_micros() as u64,
                stdout: String::new(),
                stderr: Some(format!("unsupported tier0 builtin or flags: {}", params.op)),
                spill_path: None,
                cwd,
            },
        }
    }

    // MARK: - Main Exec Entrypoint

    pub fn exec_run(&self, params: &ExecRunParams) -> ExecResult {
        let start = Instant::now();
        let (cwd, env, policy) =
            self.resolve_session(&params.session_id, params.cwd.as_deref(), &params.env);
        let _qos_guard = apply_qos_guard(policy.qos.as_deref());
        let mode = params.mode.as_str();

        // Parse direct invocation if args is empty and no shell metacharacters
        let (parsed_prog, parsed_args, needs_shell) = parse_command(&params.cmd, &params.args);

        // 0. Enforce session deny_cmds policy
        if is_cmd_denied(&params.cmd, &parsed_prog, &parsed_args, &policy) {
            self.record_session_outcome(&params.session_id, Some(126), None);
            return ExecResult {
                session_id: params.session_id.clone(),
                job_id: None,
                tier: "T0".to_string(),
                exit_code: Some(126),
                running: false,
                prompt_detected: None,
                cached: false,
                duration_us: start.elapsed().as_micros() as u64,
                stdout: String::new(),
                stderr: Some("Permission denied: command blocked by session policy".to_string()),
                spill_path: None,
                cwd,
            };
        }

        // 1. Check read-only memoization cache (non-background, cache enabled, non-pty)
        let cacheable = params.cache
            && !params.background
            && mode != "pty"
            && !needs_shell
            && is_pure_readonly_cmd(&parsed_prog, &parsed_args);

        let fs_gen = self.index.fs_gen(&cwd);
        let cache_key = if cacheable {
            Some(CacheKey {
                cwd: cwd.clone(),
                fs_gen,
                cmd: parsed_prog.clone(),
                args: parsed_args.clone(),
            })
        } else {
            None
        };

        if let Some(ref key) = cache_key {
            if let Some(mut hit) = self.cache_get(key) {
                self.cache_hits.fetch_add(1, Ordering::Relaxed);
                hit.session_id = params.session_id.clone();
                hit.tier = "CACHE".to_string();
                hit.cached = true;
                hit.duration_us = start.elapsed().as_micros() as u64;
                self.record_session_outcome(&params.session_id, hit.exit_code, None);
                return hit;
            }
            self.cache_misses.fetch_add(1, Ordering::Relaxed);
        }

        // 2. Try Tier 0 in-process builtins when mode is auto or tier0 and not background
        if !params.background
            && (mode == "auto" || mode == "tier0")
            && !needs_shell
            && tier0::is_tier0_builtin(&parsed_prog)
        {
            if let Err(msg) = check_builtin_policy(&parsed_prog, &parsed_args, &cwd, &env, &policy)
            {
                self.record_session_outcome(&params.session_id, Some(126), None);
                return ExecResult {
                    session_id: params.session_id.clone(),
                    job_id: None,
                    tier: "T0".to_string(),
                    exit_code: Some(126),
                    running: false,
                    prompt_detected: None,
                    cached: false,
                    duration_us: start.elapsed().as_micros() as u64,
                    stdout: String::new(),
                    stderr: Some(msg.to_string()),
                    spill_path: None,
                    cwd,
                };
            }
            if let Some(outcome) = tier0::run_tier0(&parsed_prog, &parsed_args, &cwd, &env) {
                self.tier0_calls.fetch_add(1, Ordering::Relaxed);
                if let Some(ref mutated) = outcome.mutated_path {
                    self.index.bump_fs_gen(mutated);
                    self.index.bump_fs_gen(&cwd);
                }
                let final_cwd = outcome.new_cwd.clone().unwrap_or_else(|| cwd.clone());
                self.record_session_outcome(
                    &params.session_id,
                    Some(outcome.exit_code),
                    outcome.new_cwd.as_deref(),
                );
                let job_id = self.next_job_id();
                let compacted = compact::compact_output(&outcome.stdout, &job_id, params.compact);
                let res = ExecResult {
                    session_id: params.session_id.clone(),
                    job_id: None,
                    tier: "T0".to_string(),
                    exit_code: Some(outcome.exit_code),
                    running: false,
                    prompt_detected: None,
                    cached: false,
                    duration_us: start.elapsed().as_micros() as u64,
                    stdout: compacted.text,
                    stderr: if outcome.stderr.is_empty() {
                        None
                    } else {
                        Some(outcome.stderr)
                    },
                    spill_path: compacted.spill_path,
                    cwd: final_cwd,
                };
                if let Some(key) = cache_key {
                    if outcome.exit_code == 0 {
                        self.cache_put(key, res.clone());
                    }
                }
                return res;
            } else if mode == "tier0" {
                return ExecResult {
                    session_id: params.session_id.clone(),
                    job_id: None,
                    tier: "T0".to_string(),
                    exit_code: Some(2),
                    running: false,
                    prompt_detected: None,
                    cached: false,
                    duration_us: start.elapsed().as_micros() as u64,
                    stdout: String::new(),
                    stderr: Some(format!("tier0 does not support flags for {}", parsed_prog)),
                    spill_path: None,
                    cwd,
                };
            }
        }

        // 3. Heavy-build concurrency limiter
        let heavy_guard = if is_heavy_build(&parsed_prog, &params.cmd) {
            Some(self.heavy_builds.acquire())
        } else {
            None
        };

        // 4. Prepare argv and envp
        let argv = build_argv(&params.cmd, &parsed_prog, &parsed_args, needs_shell);
        let envp = build_envp(&env);

        // 5. Tier 2 (PTY) vs Tier 1 (pipe + posix_spawn + kqueue)
        let use_pty = mode == "pty";
        let job_id = self.next_job_id();

        let result = if use_pty {
            self.tier2_calls.fetch_add(1, Ordering::Relaxed);
            self.exec_tier2_pty(
                params,
                &job_id,
                &cwd,
                &argv,
                &envp,
                start,
                heavy_guard,
            )
        } else {
            self.tier1_calls.fetch_add(1, Ordering::Relaxed);
            self.exec_tier1_pipe(
                params,
                &job_id,
                &cwd,
                &argv,
                &envp,
                start,
                heavy_guard,
            )
        };

        // 6. Write-bump fs_gen if not a pure read-only command
        if !cacheable {
            self.index.bump_fs_gen(&cwd);
        } else if let Some(key) = cache_key {
            if !result.running && result.exit_code == Some(0) {
                self.cache_put(key, result.clone());
            }
        }

        self.record_session_outcome(&params.session_id, result.exit_code, None);
        result
    }

    // MARK: - Tier 1: posix_spawn + pipes + kqueue

    #[allow(clippy::too_many_arguments)]
    fn exec_tier1_pipe(
        &self,
        params: &ExecRunParams,
        job_id: &str,
        cwd: &str,
        argv: &[String],
        envp: &[String],
        start: Instant,
        heavy_guard: Option<HeavyBuildGuard>,
    ) -> ExecResult {
        let spawned = match spawn_piped(argv, envp, cwd) {
            Ok(s) => s,
            Err(e) => {
                return ExecResult {
                    session_id: params.session_id.clone(),
                    job_id: None,
                    tier: "T1".to_string(),
                    exit_code: Some(127),
                    running: false,
                    prompt_detected: None,
                    cached: false,
                    duration_us: start.elapsed().as_micros() as u64,
                    stdout: String::new(),
                    stderr: Some(e),
                    spill_path: None,
                    cwd: cwd.to_string(),
                };
            }
        };

        if params.background {
            return self.register_background_job(
                job_id.to_string(),
                params.session_id.clone(),
                "T1".to_string(),
                cwd.to_string(),
                spawned.pid,
                Some(spawned.stdin_wr),
                spawned.stdout_rd,
                Some(spawned.stderr_rd),
                start,
                false,
                params.label.clone(),
                params.agent_kind.clone(),
                params.role.clone(),
                None,
                heavy_guard,
            );
        }

        // Foreground: close stdin immediately so non-interactive children get EOF instead of hanging
        unsafe {
            libc::close(spawned.stdin_wr);
        }

        let drain = drain_with_kqueue(
            spawned.pid,
            spawned.stdout_rd,
            Some(spawned.stderr_rd),
            Duration::from_millis(params.timeout_ms),
        );
        drop(heavy_guard);

        let raw_stdout = String::from_utf8_lossy(&drain.stdout).into_owned();
        let raw_stderr = String::from_utf8_lossy(&drain.stderr).into_owned();
        let prompt = if drain.timed_out {
            compact::detect_prompt(&raw_stdout).or_else(|| compact::detect_prompt(&raw_stderr))
        } else {
            None
        };
        let compacted = compact::compact_output(&raw_stdout, job_id, params.compact);
        let cleaned_err = compact::clean_output(&raw_stderr);
        let stderr = if drain.timed_out {
            let msg = format!("command timed out after {}ms (killed pgid)", params.timeout_ms);
            if cleaned_err.is_empty() {
                Some(msg)
            } else {
                Some(format!("{cleaned_err}\n{msg}"))
            }
        } else if cleaned_err.is_empty() {
            None
        } else {
            Some(cleaned_err)
        };

        ExecResult {
            session_id: params.session_id.clone(),
            job_id: None,
            tier: "T1".to_string(),
            exit_code: drain.exit_code,
            running: false,
            prompt_detected: prompt,
            cached: false,
            duration_us: start.elapsed().as_micros() as u64,
            stdout: compacted.text,
            stderr,
            spill_path: compacted.spill_path,
            cwd: cwd.to_string(),
        }
    }

    // MARK: - Tier 2: capped openpty + posix_spawn + kqueue

    #[allow(clippy::too_many_arguments)]
    fn exec_tier2_pty(
        &self,
        params: &ExecRunParams,
        job_id: &str,
        cwd: &str,
        argv: &[String],
        envp: &[String],
        start: Instant,
        heavy_guard: Option<HeavyBuildGuard>,
    ) -> ExecResult {
        let pty_guard = match self.try_acquire_pty_slot() {
            Ok(g) => g,
            Err(e) => {
                return ExecResult {
                    session_id: params.session_id.clone(),
                    job_id: None,
                    tier: "T2".to_string(),
                    exit_code: Some(1),
                    running: false,
                    prompt_detected: None,
                    cached: false,
                    duration_us: start.elapsed().as_micros() as u64,
                    stdout: String::new(),
                    stderr: Some(e),
                    spill_path: None,
                    cwd: cwd.to_string(),
                };
            }
        };

        let (pid, master_fd) = match spawn_pty(argv, envp, cwd) {
            Ok(v) => v,
            Err(e) => {
                drop(pty_guard);
                return ExecResult {
                    session_id: params.session_id.clone(),
                    job_id: None,
                    tier: "T2".to_string(),
                    exit_code: Some(127),
                    running: false,
                    prompt_detected: None,
                    cached: false,
                    duration_us: start.elapsed().as_micros() as u64,
                    stdout: String::new(),
                    stderr: Some(e),
                    spill_path: None,
                    cwd: cwd.to_string(),
                };
            }
        };

        if params.background {
            // Duplicate master fd for stdin writes so reader owns original master_fd
            let stdin_dup = unsafe { libc::dup(master_fd) };
            let stdin_opt = if stdin_dup >= 0 {
                set_cloexec(stdin_dup);
                Some(stdin_dup)
            } else {
                None
            };
            return self.register_background_job(
                job_id.to_string(),
                params.session_id.clone(),
                "T2".to_string(),
                cwd.to_string(),
                pid,
                stdin_opt,
                master_fd,
                None,
                start,
                true,
                params.label.clone(),
                params.agent_kind.clone(),
                params.role.clone(),
                Some(pty_guard),
                heavy_guard,
            );
        }

        let drain = drain_with_kqueue(
            pid,
            master_fd,
            None,
            Duration::from_millis(params.timeout_ms),
        );
        drop(pty_guard);
        drop(heavy_guard);

        let raw_stdout = String::from_utf8_lossy(&drain.stdout).into_owned();
        let prompt = compact::detect_prompt(&raw_stdout);
        let compacted = compact::compact_output(&raw_stdout, job_id, params.compact);
        let stderr = if drain.timed_out {
            Some(format!("PTY command timed out after {}ms (killed pgid)", params.timeout_ms))
        } else {
            None
        };

        ExecResult {
            session_id: params.session_id.clone(),
            job_id: None,
            tier: "T2".to_string(),
            exit_code: drain.exit_code,
            running: false,
            prompt_detected: prompt,
            cached: false,
            duration_us: start.elapsed().as_micros() as u64,
            stdout: compacted.text,
            stderr,
            spill_path: compacted.spill_path,
            cwd: cwd.to_string(),
        }
    }

    // MARK: - Background Job Registration & Control

    #[allow(clippy::too_many_arguments)]
    fn register_background_job(
        &self,
        job_id: String,
        session_id: String,
        tier: String,
        cwd: String,
        pid: libc::pid_t,
        stdin_fd: Option<RawFd>,
        stdout_fd: RawFd,
        stderr_fd: Option<RawFd>,
        start: Instant,
        is_pty: bool,
        label: Option<String>,
        agent_kind: Option<String>,
        role: Option<String>,
        pty_guard: Option<PtySlotGuard>,
        heavy_guard: Option<HeavyBuildGuard>,
    ) -> ExecResult {
        let started_at = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let handle = Arc::new(JobHandle {
            job_id: job_id.clone(),
            session_id: session_id.clone(),
            label,
            agent_kind,
            role,
            pid,
            cwd: cwd.clone(),
            tier: tier.clone(),
            is_pty,
            started_at,
            started_instant: start,
            stdin_fd: Mutex::new(stdin_fd),
            state: Mutex::new(JobState {
                stdout: Vec::new(),
                stderr: Vec::new(),
                running: true,
                exit_code: None,
            }),
            cvar: Condvar::new(),
            notifier: (Mutex::new(0), Condvar::new()),
        });

        self.jobs
            .write()
            .unwrap()
            .insert(job_id.clone(), Arc::clone(&handle));

        let bg_handle = Arc::clone(&handle);
        std::thread::Builder::new()
            .name(format!("slim-job-{job_id}"))
            .spawn(move || {
                background_drain_loop(bg_handle, stdout_fd, stderr_fd);
                drop(pty_guard);
                drop(heavy_guard);
            })
            .ok();

        ExecResult {
            session_id,
            job_id: Some(job_id),
            tier,
            exit_code: None,
            running: true,
            prompt_detected: None,
            cached: false,
            duration_us: start.elapsed().as_micros() as u64,
            stdout: String::new(),
            stderr: None,
            spill_path: None,
            cwd,
        }
    }

    pub fn proc_wait(&self, params: &ProcWaitParams) -> Result<ExecResult, String> {
        let handle = self
            .jobs
            .read()
            .unwrap()
            .get(&params.job_id)
            .cloned()
            .ok_or_else(|| format!("unknown job_id: {}", params.job_id))?;

        let until_re = match &params.until_regex {
            Some(pat) => Some(Regex::new(pat).map_err(|e| format!("invalid until_regex: {e}"))?),
            None => None,
        };

        let deadline = Instant::now() + Duration::from_millis(params.timeout_ms);
        let mut st = handle.state.lock().unwrap();
        let mut detected_prompt = None;

        loop {
            let out_str = String::from_utf8_lossy(&st.stdout);
            if params.detect_prompts && st.running {
                if let Some(p) = compact::detect_prompt(&out_str) {
                    detected_prompt = Some(p);
                    break;
                }
            }
            if let Some(ref re) = until_re {
                if re.is_match(&out_str) {
                    break;
                }
            }
            if !st.running {
                break;
            }
            let now = Instant::now();
            if now >= deadline {
                break;
            }
            let rem = deadline.saturating_duration_since(now);
            let (guard, timeout_res) = handle.cvar.wait_timeout(st, rem).unwrap();
            st = guard;
            if timeout_res.timed_out() {
                break;
            }
        }

        let raw_stdout = String::from_utf8_lossy(&st.stdout).into_owned();
        let raw_stderr = String::from_utf8_lossy(&st.stderr).into_owned();
        let running = st.running;
        let exit_code = st.exit_code;
        drop(st);

        let compacted = compact::compact_output(&raw_stdout, &handle.job_id, true);
        let cleaned_err = compact::clean_output(&raw_stderr);

        Ok(ExecResult {
            session_id: handle.session_id.clone(),
            job_id: Some(handle.job_id.clone()),
            tier: handle.tier.clone(),
            exit_code,
            running,
            prompt_detected: detected_prompt,
            cached: false,
            duration_us: handle.started_instant.elapsed().as_micros() as u64,
            stdout: compacted.text,
            stderr: if cleaned_err.is_empty() {
                None
            } else {
                Some(cleaned_err)
            },
            spill_path: compacted.spill_path,
            cwd: handle.cwd.clone(),
        })
    }

    pub fn proc_ctl(&self, params: &ProcCtlParams) -> Result<ExecResult, String> {
        let handle = self
            .jobs
            .read()
            .unwrap()
            .get(&params.job_id)
            .cloned()
            .ok_or_else(|| format!("unknown job_id: {}", params.job_id))?;

        match params.action.as_str() {
            "status" => {}
            "stdin" => {
                let data = params
                    .data
                    .as_deref()
                    .ok_or_else(|| "proc_ctl(stdin) requires data".to_string())?;
                handle.write_stdin(data.as_bytes())?;
            }
            "signal" => {
                let sig = params.signal.unwrap_or(libc::SIGINT);
                handle.send_signal(sig)?;
            }
            "kill" => {
                handle.send_signal(libc::SIGKILL)?;
                handle.close_stdin();
            }
            "tail" => {}
            "resize" => {
                let cols = params.cols.unwrap_or(120);
                let rows = params.rows.unwrap_or(40);
                handle.resize_pty(cols, rows)?;
            }
            other => return Err(format!("unknown proc_ctl action: {other}")),
        }

        let st = handle.state.lock().unwrap();
        let slice = if params.action == "tail" {
            let cursor = params.cursor.unwrap_or(0).min(st.stdout.len());
            &st.stdout[cursor..]
        } else {
            &st.stdout[..]
        };
        let raw_stdout = String::from_utf8_lossy(slice).into_owned();
        let raw_stderr = String::from_utf8_lossy(&st.stderr).into_owned();
        let running = st.running;
        let exit_code = st.exit_code;
        drop(st);

        let cleaned_out = compact::clean_output(&raw_stdout);
        let cleaned_err = compact::clean_output(&raw_stderr);

        Ok(ExecResult {
            session_id: handle.session_id.clone(),
            job_id: Some(handle.job_id.clone()),
            tier: handle.tier.clone(),
            exit_code,
            running,
            prompt_detected: if running {
                compact::detect_prompt(&cleaned_out)
            } else {
                None
            },
            cached: false,
            duration_us: handle.started_instant.elapsed().as_micros() as u64,
            stdout: cleaned_out,
            stderr: if cleaned_err.is_empty() {
                None
            } else {
                Some(cleaned_err)
            },
            spill_path: None,
            cwd: handle.cwd.clone(),
        })
    }

    pub fn subscribe_job(
        &self,
        job_id: &str,
        cursor: usize,
        mut on_event: impl FnMut(StreamEvent) -> bool,
    ) -> Result<(), String> {
        let handle = self
            .jobs
            .read()
            .unwrap()
            .get(job_id)
            .cloned()
            .ok_or_else(|| format!("unknown job_id: {job_id}"))?;

        let mut cur = cursor;
        let mut last_prompt: Option<String> = None;

        loop {
            let seen_ver = *handle.notifier.0.lock().unwrap();

            let (new_bytes, running, exit_code) = {
                let st = handle.state.lock().unwrap();
                let total_len = st.stdout.len();
                let bytes = if cur < total_len {
                    let slice = st.stdout[cur..].to_vec();
                    cur = total_len;
                    Some(slice)
                } else {
                    None
                };
                (bytes, st.running, st.exit_code)
            };

            if let Some(bytes) = new_bytes {
                let text = String::from_utf8_lossy(&bytes).into_owned();
                let keep_going = on_event(StreamEvent::Chunk {
                    job_id: handle.job_id.clone(),
                    data: text.clone(),
                    cursor: cur,
                });
                if !keep_going {
                    return Ok(());
                }
                if running {
                    if let Some(prompt) = compact::detect_prompt(&text) {
                        if last_prompt.as_deref() != Some(prompt.as_str()) {
                            last_prompt = Some(prompt.clone());
                            let keep_going = on_event(StreamEvent::PromptDetected {
                                job_id: handle.job_id.clone(),
                                prompt,
                            });
                            if !keep_going {
                                return Ok(());
                            }
                        }
                    }
                }
            }

            if !running {
                let _ = on_event(StreamEvent::Exit {
                    job_id: handle.job_id.clone(),
                    code: exit_code,
                    duration_us: handle.started_instant.elapsed().as_micros() as u64,
                });
                return Ok(());
            }

            let (lock, cvar) = &handle.notifier;
            let mut ver = lock.lock().unwrap();
            while *ver == seen_ver {
                ver = cvar.wait(ver).unwrap();
            }
        }
    }

    pub fn jobs_list(&self) -> Vec<JobSummary> {
        let jobs = self.jobs.read().unwrap();
        let mut out: Vec<JobSummary> = jobs
            .values()
            .map(|j| {
                let st = j.state.lock().unwrap();
                let status = if st.running {
                    "running".to_string()
                } else {
                    "exited".to_string()
                };
                let waiting_for_prompt = if st.running {
                    let raw = String::from_utf8_lossy(&st.stdout);
                    compact::detect_prompt(&raw)
                } else {
                    None
                };
                JobSummary {
                    job_id: j.job_id.clone(),
                    label: j.label.clone(),
                    agent_kind: j.agent_kind.clone(),
                    role: j.role.clone(),
                    pid: j.pid,
                    cwd: j.cwd.clone(),
                    status,
                    exit_code: st.exit_code,
                    waiting_for_prompt,
                    started_at: j.started_at,
                    is_pty: j.is_pty,
                }
            })
            .collect();
        out.sort_by(|a, b| a.started_at.cmp(&b.started_at).then_with(|| a.job_id.cmp(&b.job_id)));
        out
    }

    pub fn tmux_list(&self) -> Vec<TmuxPane> {
        let fmt = "#{session_name}:#{window_index}.#{pane_index}\t#{session_name}\t#{window_index}\t#{pane_index}\t#{pane_current_command}\t#{pane_current_path}\t#{pane_pid}\t#{pane_title}";
        let output = match std::process::Command::new("tmux")
            .args(["list-panes", "-a", "-F", fmt])
            .output()
        {
            Ok(out) if out.status.success() => out,
            _ => return Vec::new(),
        };

        let stdout = String::from_utf8_lossy(&output.stdout);
        let mut panes = Vec::new();
        for line in stdout.lines() {
            if line.trim().is_empty() {
                continue;
            }
            let parts: Vec<&str> = line.split('\t').collect();
            if parts.len() < 8 {
                continue;
            }
            panes.push(TmuxPane {
                target: parts[0].to_string(),
                session: parts[1].to_string(),
                window: parts[2].to_string(),
                pane: parts[3].to_string(),
                command: parts[4].to_string(),
                cwd: parts[5].to_string(),
                pid: parts[6].parse().unwrap_or(0),
                title: parts[7..].join("\t"),
            });
        }
        panes
    }

    pub fn tmux_attach(
        &self,
        target: &str,
        label: Option<String>,
        cols: Option<u16>,
        rows: Option<u16>,
    ) -> ExecResult {
        let params = ExecRunParams {
            session_id: "tmux".to_string(),
            cmd: "tmux".to_string(),
            args: vec![
                "attach-session".to_string(),
                "-t".to_string(),
                target.to_string(),
            ],
            cwd: None,
            env: BTreeMap::new(),
            mode: "pty".to_string(),
            timeout_ms: 30_000,
            cache: false,
            compact: false,
            background: true,
            label: label.or_else(|| Some(format!("tmux:{target}"))),
            agent_kind: Some("tmux".to_string()),
            role: None,
        };
        let res = self.exec_run(&params);
        if let Some(ref jid) = res.job_id {
            if cols.is_some() || rows.is_some() {
                let _ = self.proc_ctl(&ProcCtlParams {
                    job_id: jid.clone(),
                    action: "resize".to_string(),
                    data: None,
                    signal: None,
                    cursor: None,
                    cols,
                    rows,
                });
            }
        }
        res
    }

    pub fn tmux_send(&self, params: &TmuxSendParams) -> Result<(), String> {
        let out = std::process::Command::new("tmux")
            .args(["send-keys", "-t", &params.target, "-l", "--", &params.text])
            .output()
            .map_err(|e| format!("failed to run tmux send-keys: {e}"))?;
        if !out.status.success() {
            let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
            return Err(if err.is_empty() {
                format!("tmux send-keys failed with status {}", out.status)
            } else {
                format!("tmux send-keys failed: {err}")
            });
        }
        if params.enter {
            let enter_out = std::process::Command::new("tmux")
                .args(["send-keys", "-t", &params.target, "Enter"])
                .output()
                .map_err(|e| format!("failed to run tmux send-keys Enter: {e}"))?;
            if !enter_out.status.success() {
                let err = String::from_utf8_lossy(&enter_out.stderr).trim().to_string();
                return Err(if err.is_empty() {
                    format!("tmux send-keys Enter failed with status {}", enter_out.status)
                } else {
                    format!("tmux send-keys Enter failed: {err}")
                });
            }
        }
        Ok(())
    }

    // MARK: - Parallel Batch Execution

    pub fn exec_batch(&self, params: &ExecBatchParams) -> ExecBatchResult {
        let start = Instant::now();
        let total = params.jobs.len();
        if total == 0 {
            return ExecBatchResult {
                results: Vec::new(),
                total_wall_us: 0,
            };
        }

        let workers = params.concurrency.clamp(1, 32).min(total);
        let next_idx = AtomicUsize::new(0);
        let results: Mutex<Vec<Option<ExecResult>>> = Mutex::new(vec![None; total]);

        std::thread::scope(|s| {
            for _ in 0..workers {
                s.spawn(|| loop {
                    let idx = next_idx.fetch_add(1, Ordering::Relaxed);
                    if idx >= total {
                        break;
                    }
                    let res = self.exec_run(&params.jobs[idx]);
                    results.lock().unwrap()[idx] = Some(res);
                });
            }
        });

        let final_results = results
            .into_inner()
            .unwrap()
            .into_iter()
            .flatten()
            .collect();

        ExecBatchResult {
            results: final_results,
            total_wall_us: start.elapsed().as_micros() as u64,
        }
    }

    // MARK: - Sessions, Stats, Shutdown

    pub fn sessions_list(&self) -> Vec<SessionSummary> {
        let jobs = self.jobs.read().unwrap();
        let mut active_by_session: FxHashMap<String, usize> = FxHashMap::default();
        for j in jobs.values() {
            if j.state.lock().unwrap().running {
                *active_by_session.entry(j.session_id.clone()).or_insert(0) += 1;
            }
        }
        drop(jobs);

        let sessions = self.sessions.read().unwrap();
        let mut out: Vec<SessionSummary> = sessions
            .iter()
            .map(|(id, s)| SessionSummary {
                session_id: id.clone(),
                cwd: s.cwd.clone(),
                command_count: s.command_count,
                last_exit_code: s.last_exit_code,
                active_jobs: active_by_session.get(id).copied().unwrap_or(0),
            })
            .collect();
        out.sort_by(|a, b| a.session_id.cmp(&b.session_id));
        out
    }

    pub fn stats(&self) -> DaemonStats {
        let (phys_footprint_bytes, resident_bytes) = query_darwin_rusage();
        let (indexed_workspaces, total_indexed_files, total_indexed_symbols) = self.index.stats();
        let sessions_count = self.sessions.read().unwrap().len();
        let active_jobs = self
            .jobs
            .read()
            .unwrap()
            .values()
            .filter(|j| j.state.lock().unwrap().running)
            .count();

        DaemonStats {
            pid: std::process::id(),
            phys_footprint_bytes,
            resident_bytes,
            sessions_count,
            active_jobs,
            active_ptys: self.active_ptys.load(Ordering::Acquire),
            max_ptys: MAX_PTYS,
            indexed_workspaces,
            total_indexed_files,
            total_indexed_symbols,
            cache_hits: self.cache_hits.load(Ordering::Relaxed),
            cache_misses: self.cache_misses.load(Ordering::Relaxed),
            tier0_calls: self.tier0_calls.load(Ordering::Relaxed),
            tier1_calls: self.tier1_calls.load(Ordering::Relaxed),
            tier2_calls: self.tier2_calls.load(Ordering::Relaxed),
        }
    }

    pub fn shutdown(&self) {
        let handles: Vec<Arc<JobHandle>> = self.jobs.read().unwrap().values().cloned().collect();
        for h in handles {
            if h.state.lock().unwrap().running {
                let _ = h.send_signal(libc::SIGKILL);
                h.close_stdin();
            }
        }
    }

    // MARK: - Cache Helpers

    fn cache_get(&self, key: &CacheKey) -> Option<ExecResult> {
        let mut map = self.cache.lock().unwrap();
        let now = Instant::now();
        if let Some(entry) = map.get_mut(key) {
            if now.duration_since(entry.inserted_at) <= Duration::from_secs(CACHE_TTL_SECS) {
                entry.last_used = self.cache_clock.fetch_add(1, Ordering::Relaxed);
                return Some(entry.result.clone());
            }
            map.remove(key);
        }
        None
    }

    fn cache_put(&self, key: CacheKey, result: ExecResult) {
        let mut map = self.cache.lock().unwrap();
        if map.len() >= MAX_CACHE_ENTRIES && !map.contains_key(&key) {
            if let Some(oldest_key) = map
                .iter()
                .min_by_key(|(_, v)| v.last_used)
                .map(|(k, _)| k.clone())
            {
                map.remove(&oldest_key);
            }
        }
        let tick = self.cache_clock.fetch_add(1, Ordering::Relaxed);
        map.insert(
            key,
            CacheEntry {
                result,
                inserted_at: Instant::now(),
                last_used: tick,
            },
        );
    }
}

// MARK: - Command Classification & Parsing

fn has_shell_syntax(cmd: &str) -> bool {
    cmd.bytes().any(|b| {
        matches!(
            b,
            b'|' | b'&' | b';' | b'>' | b'<' | b'$' | b'*' | b'?' | b'`' | b'(' | b')' | b'{'
                | b'}' | b'\'' | b'"' | b'\\' | b'\n' | b'~'
        )
    })
}

fn parse_command(cmd: &str, args: &[String]) -> (String, Vec<String>, bool) {
    if !args.is_empty() {
        return (cmd.to_string(), args.to_vec(), false);
    }
    let trimmed = cmd.trim();
    if has_shell_syntax(trimmed) {
        return (trimmed.to_string(), Vec::new(), true);
    }
    let mut parts = trimmed.split_whitespace();
    let Some(prog) = parts.next() else {
        return (String::new(), Vec::new(), false);
    };
    let rest: Vec<String> = parts.map(str::to_string).collect();
    (prog.to_string(), rest, false)
}

fn build_argv(raw_cmd: &str, prog: &str, args: &[String], needs_shell: bool) -> Vec<String> {
    if needs_shell || prog.is_empty() {
        vec![
            "/bin/zsh".to_string(),
            "--no-rcs".to_string(),
            "-c".to_string(),
            raw_cmd.to_string(),
        ]
    } else {
        let mut v = Vec::with_capacity(1 + args.len());
        v.push(prog.to_string());
        v.extend(args.iter().cloned());
        v
    }
}

fn build_envp(session_env: &BTreeMap<String, String>) -> Vec<String> {
    let mut merged: BTreeMap<String, String> = std::env::vars().collect();
    for (k, v) in session_env {
        merged.insert(k.clone(), v.clone());
    }
    merged.into_iter().map(|(k, v)| format!("{k}={v}")).collect()
}

fn is_pure_readonly_cmd(prog: &str, args: &[String]) -> bool {
    let base = std::path::Path::new(prog)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(prog);
    match base {
        "ls" | "wc" | "stat" | "pwd" | "realpath" | "which" | "tree" => true,
        "git" => match args.first().map(String::as_str) {
            Some("status" | "rev-parse" | "branch" | "log") => true,
            Some("diff") => args.iter().any(|a| a == "--stat" || a == "--name-only"),
            _ => false,
        },
        _ => false,
    }
}

fn is_heavy_build(prog: &str, raw_cmd: &str) -> bool {
    let base = std::path::Path::new(prog)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(prog);
    if matches!(
        base,
        "cargo" | "swift" | "swiftc" | "npm" | "yarn" | "pnpm" | "pytest" | "make" | "ninja"
            | "cmake" | "xcodebuild" | "gradle" | "mvn" | "rustc"
    ) {
        return true;
    }
    let first_word = raw_cmd.split_whitespace().next().unwrap_or("");
    matches!(
        first_word,
        "cargo" | "swift" | "npm" | "pytest" | "make" | "ninja" | "xcodebuild"
    )
}

// MARK: - Low-Level Darwin posix_spawn, openpty, kqueue, rusage

struct SpawnedPipe {
    pid: libc::pid_t,
    stdin_wr: RawFd,
    stdout_rd: RawFd,
    stderr_rd: RawFd,
}

fn set_cloexec(fd: RawFd) {
    unsafe {
        let flags = libc::fcntl(fd, libc::F_GETFD);
        if flags >= 0 {
            libc::fcntl(fd, libc::F_SETFD, flags | libc::FD_CLOEXEC);
        }
    }
}

fn set_nonblock(fd: RawFd) {
    unsafe {
        let flags = libc::fcntl(fd, libc::F_GETFL);
        if flags >= 0 {
            libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK);
        }
    }
}

fn make_pipe() -> Result<(RawFd, RawFd), String> {
    let mut fds = [0 as libc::c_int; 2];
    let rc = unsafe { libc::pipe(fds.as_mut_ptr()) };
    if rc != 0 {
        return Err(format!("pipe() failed: {}", std::io::Error::last_os_error()));
    }
    set_cloexec(fds[0]);
    set_cloexec(fds[1]);
    Ok((fds[0], fds[1]))
}

fn spawn_piped(argv: &[String], envp: &[String], cwd: &str) -> Result<SpawnedPipe, String> {
    let (in_rd, in_wr) = make_pipe()?;
    let (out_rd, out_wr) = match make_pipe() {
        Ok(p) => p,
        Err(e) => {
            unsafe {
                libc::close(in_rd);
                libc::close(in_wr);
            }
            return Err(e);
        }
    };
    let (err_rd, err_wr) = match make_pipe() {
        Ok(p) => p,
        Err(e) => {
            unsafe {
                libc::close(in_rd);
                libc::close(in_wr);
                libc::close(out_rd);
                libc::close(out_wr);
            }
            return Err(e);
        }
    };

    set_nonblock(out_rd);
    set_nonblock(err_rd);

    let pid_res = posix_spawn_impl(argv, envp, cwd, in_rd, out_wr, err_wr);

    // Parent closes child ends immediately
    unsafe {
        libc::close(in_rd);
        libc::close(out_wr);
        libc::close(err_wr);
    }

    match pid_res {
        Ok(pid) => Ok(SpawnedPipe {
            pid,
            stdin_wr: in_wr,
            stdout_rd: out_rd,
            stderr_rd: err_rd,
        }),
        Err(e) => {
            unsafe {
                libc::close(in_wr);
                libc::close(out_rd);
                libc::close(err_rd);
            }
            Err(e)
        }
    }
}

fn spawn_pty(argv: &[String], envp: &[String], cwd: &str) -> Result<(libc::pid_t, RawFd), String> {
    let mut master: libc::c_int = -1;
    let mut slave: libc::c_int = -1;
    let rc = unsafe {
        libc::openpty(
            &mut master,
            &mut slave,
            ptr::null_mut(),
            ptr::null_mut(),
            ptr::null_mut(),
        )
    };
    if rc != 0 {
        return Err(format!("openpty() failed: {}", std::io::Error::last_os_error()));
    }
    set_cloexec(master);
    set_cloexec(slave);
    set_nonblock(master);

    let pid_res = posix_spawn_impl(argv, envp, cwd, slave, slave, slave);

    // Parent closes slave fd immediately so EOF fires when child exits
    unsafe {
        libc::close(slave);
    }

    match pid_res {
        Ok(pid) => Ok((pid, master)),
        Err(e) => {
            unsafe {
                libc::close(master);
            }
            Err(e)
        }
    }
}

fn posix_spawn_impl(
    argv: &[String],
    envp: &[String],
    cwd: &str,
    stdin_fd: RawFd,
    stdout_fd: RawFd,
    stderr_fd: RawFd,
) -> Result<libc::pid_t, String> {
    if argv.is_empty() {
        return Err("empty argv".to_string());
    }

    let c_argv: Vec<CString> = argv
        .iter()
        .map(|s| CString::new(s.as_str()).map_err(|_| "argv contains NUL byte".to_string()))
        .collect::<Result<_, _>>()?;
    let mut argv_ptrs: Vec<*mut libc::c_char> =
        c_argv.iter().map(|s| s.as_ptr().cast_mut()).collect();
    argv_ptrs.push(ptr::null_mut());

    let c_envp: Vec<CString> = envp
        .iter()
        .filter_map(|s| CString::new(s.as_str()).ok())
        .collect();
    let mut envp_ptrs: Vec<*mut libc::c_char> =
        c_envp.iter().map(|s| s.as_ptr().cast_mut()).collect();
    envp_ptrs.push(ptr::null_mut());

    let c_cwd = CString::new(cwd).map_err(|_| "cwd contains NUL byte".to_string())?;

    unsafe {
        let mut actions: libc::posix_spawn_file_actions_t = ptr::null_mut();
        if libc::posix_spawn_file_actions_init(&mut actions) != 0 {
            return Err("posix_spawn_file_actions_init failed".to_string());
        }
        let mut attr: libc::posix_spawnattr_t = ptr::null_mut();
        if libc::posix_spawnattr_init(&mut attr) != 0 {
            libc::posix_spawn_file_actions_destroy(&mut actions);
            return Err("posix_spawnattr_init failed".to_string());
        }

        let flags: libc::c_short =
            POSIX_SPAWN_CLOEXEC_DEFAULT_MAC | (libc::POSIX_SPAWN_SETPGROUP as libc::c_short);
        libc::posix_spawnattr_setflags(&mut attr, flags);
        libc::posix_spawnattr_setpgroup(&mut attr, 0);

        libc::posix_spawn_file_actions_addchdir_np(&mut actions, c_cwd.as_ptr());
        libc::posix_spawn_file_actions_adddup2(&mut actions, stdin_fd, 0);
        libc::posix_spawn_file_actions_adddup2(&mut actions, stdout_fd, 1);
        libc::posix_spawn_file_actions_adddup2(&mut actions, stderr_fd, 2);

        let mut pid: libc::pid_t = 0;
        let rc = libc::posix_spawnp(
            &mut pid,
            c_argv[0].as_ptr(),
            &actions,
            &attr,
            argv_ptrs.as_ptr(),
            envp_ptrs.as_ptr(),
        );

        libc::posix_spawnattr_destroy(&mut attr);
        libc::posix_spawn_file_actions_destroy(&mut actions);

        if rc != 0 {
            Err(format!(
                "posix_spawnp({}) failed: {}",
                argv[0],
                std::io::Error::from_raw_os_error(rc)
            ))
        } else {
            Ok(pid)
        }
    }
}

struct DrainOutcome {
    stdout: Vec<u8>,
    stderr: Vec<u8>,
    exit_code: Option<i32>,
    timed_out: bool,
}

fn register_kqueue_fd(kq: RawFd, fd: RawFd) {
    let ev = libc::kevent {
        ident: fd as usize,
        filter: libc::EVFILT_READ,
        flags: libc::EV_ADD | libc::EV_ENABLE,
        fflags: 0,
        data: 0,
        udata: ptr::null_mut(),
    };
    unsafe {
        libc::kevent(kq, &ev, 1, ptr::null_mut(), 0, ptr::null());
    }
}

/// Non-blocking drain of `fd` until EWOULDBLOCK; returns `true` when EOF/closed.
fn read_nonblock_into(fd: RawFd, buf: &mut Vec<u8>) -> bool {
    let mut tmp = [0u8; 8192];
    loop {
        let n = unsafe { libc::read(fd, tmp.as_mut_ptr().cast(), tmp.len()) };
        if n > 0 {
            buf.extend_from_slice(&tmp[..n as usize]);
        } else if n == 0 {
            return true;
        } else {
            let err = std::io::Error::last_os_error();
            match err.raw_os_error() {
                Some(libc::EAGAIN) => return false,
                Some(libc::EINTR) => continue,
                // On macOS PTYs, slave close yields EIO on master
                Some(libc::EIO) => return true,
                _ => return true,
            }
        }
    }
}

fn reap_child(pid: libc::pid_t) -> Option<i32> {
    let mut status: libc::c_int = 0;
    loop {
        let rc = unsafe { libc::waitpid(pid, &mut status, 0) };
        if rc == pid {
            if libc::WIFEXITED(status) {
                return Some(libc::WEXITSTATUS(status));
            } else if libc::WIFSIGNALED(status) {
                return Some(128 + libc::WTERMSIG(status));
            }
            return Some(-1);
        } else if rc < 0 {
            if std::io::Error::last_os_error().raw_os_error() == Some(libc::EINTR) {
                continue;
            }
            return None;
        }
    }
}

fn drain_with_kqueue(
    pid: libc::pid_t,
    stdout_fd: RawFd,
    stderr_fd: Option<RawFd>,
    timeout: Duration,
) -> DrainOutcome {
    let kq = unsafe { libc::kqueue() };
    if kq < 0 {
        unsafe {
            libc::close(stdout_fd);
            if let Some(efd) = stderr_fd {
                libc::close(efd);
            }
            libc::kill(-pid, libc::SIGKILL);
        }
        return DrainOutcome {
            stdout: Vec::new(),
            stderr: b"kqueue() failed".to_vec(),
            exit_code: reap_child(pid),
            timed_out: false,
        };
    }

    register_kqueue_fd(kq, stdout_fd);
    if let Some(efd) = stderr_fd {
        register_kqueue_fd(kq, efd);
    }

    let mut out_open = Some(stdout_fd);
    let mut err_open = stderr_fd;
    let mut stdout = Vec::new();
    let mut stderr = Vec::new();
    let mut timed_out = false;
    let deadline = Instant::now() + timeout;
    let mut events: [libc::kevent; 4] = unsafe { std::mem::zeroed() };

    while out_open.is_some() || err_open.is_some() {
        let now = Instant::now();
        if now >= deadline {
            timed_out = true;
            unsafe {
                libc::kill(-pid, libc::SIGKILL);
            }
            break;
        }
        let rem = deadline.saturating_duration_since(now);
        let ts = libc::timespec {
            tv_sec: rem.as_secs() as libc::time_t,
            tv_nsec: rem.subsec_nanos() as libc::c_long,
        };

        let nev = unsafe {
            libc::kevent(
                kq,
                ptr::null(),
                0,
                events.as_mut_ptr(),
                events.len() as libc::c_int,
                &ts,
            )
        };
        if nev < 0 {
            if std::io::Error::last_os_error().raw_os_error() == Some(libc::EINTR) {
                continue;
            }
            break;
        }
        if nev == 0 {
            timed_out = true;
            unsafe {
                libc::kill(-pid, libc::SIGKILL);
            }
            break;
        }

        for ev in &events[..nev as usize] {
            let fd = ev.ident as RawFd;
            let eof_flag = (ev.flags & libc::EV_EOF) != 0;
            let err_flag = (ev.flags & libc::EV_ERROR) != 0;

            if out_open == Some(fd) {
                let done = read_nonblock_into(fd, &mut stdout) || eof_flag || err_flag;
                if done {
                    unsafe {
                        libc::close(fd);
                    }
                    out_open = None;
                }
            } else if err_open == Some(fd) {
                let done = read_nonblock_into(fd, &mut stderr) || eof_flag || err_flag;
                if done {
                    unsafe {
                        libc::close(fd);
                    }
                    err_open = None;
                }
            }
        }
    }

    // Close any remaining fds
    if let Some(fd) = out_open.take() {
        let _ = read_nonblock_into(fd, &mut stdout);
        unsafe {
            libc::close(fd);
        }
    }
    if let Some(fd) = err_open.take() {
        let _ = read_nonblock_into(fd, &mut stderr);
        unsafe {
            libc::close(fd);
        }
    }
    unsafe {
        libc::close(kq);
    }

    let exit_code = reap_child(pid);

    DrainOutcome {
        stdout,
        stderr,
        exit_code,
        timed_out,
    }
}

fn background_drain_loop(handle: Arc<JobHandle>, stdout_fd: RawFd, stderr_fd: Option<RawFd>) {
    let kq = unsafe { libc::kqueue() };
    if kq < 0 {
        unsafe {
            libc::close(stdout_fd);
            if let Some(efd) = stderr_fd {
                libc::close(efd);
            }
            libc::kill(-handle.pid, libc::SIGKILL);
        }
        let code = reap_child(handle.pid);
        {
            let mut st = handle.state.lock().unwrap();
            st.running = false;
            st.exit_code = code;
            handle.cvar.notify_all();
        }
        handle.notify_update();
        return;
    }

    register_kqueue_fd(kq, stdout_fd);
    if let Some(efd) = stderr_fd {
        register_kqueue_fd(kq, efd);
    }

    let mut out_open = Some(stdout_fd);
    let mut err_open = stderr_fd;
    let mut events: [libc::kevent; 4] = unsafe { std::mem::zeroed() };
    let mut chunk = Vec::new();

    while out_open.is_some() || err_open.is_some() {
        let nev = unsafe {
            libc::kevent(
                kq,
                ptr::null(),
                0,
                events.as_mut_ptr(),
                events.len() as libc::c_int,
                ptr::null(),
            )
        };
        if nev < 0 {
            if std::io::Error::last_os_error().raw_os_error() == Some(libc::EINTR) {
                continue;
            }
            break;
        }
        for ev in &events[..nev as usize] {
            let fd = ev.ident as RawFd;
            let eof_flag = (ev.flags & libc::EV_EOF) != 0;
            let err_flag = (ev.flags & libc::EV_ERROR) != 0;

            if out_open == Some(fd) {
                chunk.clear();
                let done = read_nonblock_into(fd, &mut chunk) || eof_flag || err_flag;
                if !chunk.is_empty() {
                    {
                        let mut st = handle.state.lock().unwrap();
                        st.stdout.extend_from_slice(&chunk);
                        handle.cvar.notify_all();
                    }
                    handle.notify_update();
                }
                if done {
                    unsafe {
                        libc::close(fd);
                    }
                    out_open = None;
                }
            } else if err_open == Some(fd) {
                chunk.clear();
                let done = read_nonblock_into(fd, &mut chunk) || eof_flag || err_flag;
                if !chunk.is_empty() {
                    {
                        let mut st = handle.state.lock().unwrap();
                        st.stderr.extend_from_slice(&chunk);
                        handle.cvar.notify_all();
                    }
                    handle.notify_update();
                }
                if done {
                    unsafe {
                        libc::close(fd);
                    }
                    err_open = None;
                }
            }
        }
    }

    if let Some(fd) = out_open.take() {
        unsafe {
            libc::close(fd);
        }
    }
    if let Some(fd) = err_open.take() {
        unsafe {
            libc::close(fd);
        }
    }
    unsafe {
        libc::close(kq);
    }

    handle.close_stdin();
    let code = reap_child(handle.pid);
    {
        let mut st = handle.state.lock().unwrap();
        st.running = false;
        st.exit_code = code;
        handle.cvar.notify_all();
    }
    handle.notify_update();
}

fn query_darwin_rusage() -> (u64, u64) {
    let mut info: libc::rusage_info_v4 = unsafe { std::mem::zeroed() };
    let rc = unsafe {
        libc::proc_pid_rusage(
            libc::getpid(),
            libc::RUSAGE_INFO_V4,
            (&mut info as *mut libc::rusage_info_v4).cast::<libc::rusage_info_t>(),
        )
    };
    if rc == 0 {
        (info.ri_phys_footprint, info.ri_resident_size)
    } else {
        (0, 0)
    }
}

// MARK: - Policy Enforcement, Path Normalization & QoS Helpers

struct QosGuard {
    #[cfg(target_os = "macos")]
    restore: bool,
}

impl Drop for QosGuard {
    fn drop(&mut self) {
        #[cfg(target_os = "macos")]
        if self.restore {
            unsafe {
                libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_DEFAULT, 0);
            }
        }
    }
}

fn apply_qos_guard(qos: Option<&str>) -> QosGuard {
    #[cfg(target_os = "macos")]
    {
        if qos == Some("background") {
            unsafe {
                libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_UTILITY, 0);
            }
            return QosGuard { restore: true };
        }
        QosGuard { restore: false }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = qos;
        QosGuard {}
    }
}

fn lexical_normalize(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            Component::CurDir => {}
            Component::ParentDir => {
                if !out.pop() {
                    out.push(comp.as_os_str());
                }
            }
            other => out.push(other.as_os_str()),
        }
    }
    if out.as_os_str().is_empty() {
        PathBuf::from(".")
    } else {
        out
    }
}

fn normalize_lease_path(raw: &str) -> String {
    let p = Path::new(raw);
    if p.is_absolute() {
        if let Ok(canon) = std::fs::canonicalize(p) {
            return canon.to_string_lossy().into_owned();
        }
        return lexical_normalize(p).to_string_lossy().into_owned();
    }
    lexical_normalize(p).to_string_lossy().into_owned()
}

fn resolve_policy_path(cwd: &str, raw: &str) -> PathBuf {
    let expanded = if let Some(rest) = raw.strip_prefix("~/") {
        let home = std::env::var("HOME").unwrap_or_else(|_| "/".to_string());
        PathBuf::from(home).join(rest)
    } else if raw == "~" {
        PathBuf::from(std::env::var("HOME").unwrap_or_else(|_| "/".to_string()))
    } else {
        let p = Path::new(raw);
        if p.is_absolute() {
            p.to_path_buf()
        } else {
            Path::new(cwd).join(p)
        }
    };

    if let Ok(canon) = std::fs::canonicalize(&expanded) {
        return canon;
    }
    let norm = lexical_normalize(&expanded);
    let mut tail = Vec::new();
    let mut cur = norm.as_path();
    while let Some(parent) = cur.parent() {
        if let Some(name) = cur.file_name() {
            tail.push(name.to_os_string());
        }
        if parent.exists() {
            let mut base = std::fs::canonicalize(parent).unwrap_or_else(|_| parent.to_path_buf());
            for seg in tail.into_iter().rev() {
                base.push(seg);
            }
            return base;
        }
        cur = parent;
    }
    norm
}

fn path_under_roots(target: &str, roots: &[String], cwd: &str) -> bool {
    let resolved_target = resolve_policy_path(cwd, target);
    for root in roots {
        let resolved_root = resolve_policy_path(cwd, root);
        if resolved_target.starts_with(&resolved_root) {
            return true;
        }
    }
    false
}

fn extract_non_flag_args<'a>(args: &'a [String]) -> Vec<&'a str> {
    args.iter()
        .filter(|a| !(a.starts_with('-') && a.len() > 1))
        .map(String::as_str)
        .collect()
}

fn extract_head_tail_files<'a>(args: &'a [String]) -> Vec<&'a str> {
    let mut files = Vec::new();
    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        if arg == "-n" {
            i += 2;
            continue;
        } else if arg.starts_with('-') && arg.len() > 1 {
            i += 1;
            continue;
        } else {
            files.push(arg.as_str());
        }
        i += 1;
    }
    files
}

fn check_builtin_policy(
    op: &str,
    args: &[String],
    cwd: &str,
    env: &BTreeMap<String, String>,
    policy: &SessionPolicyParams,
) -> Result<(), &'static str> {
    if policy.read_roots.is_empty() && policy.write_roots.is_empty() {
        return Ok(());
    }

    let mut read_targets: Vec<String> = Vec::new();
    let mut write_targets: Vec<String> = Vec::new();

    match op {
        "mkdir" | "rm" => {
            for a in extract_non_flag_args(args) {
                write_targets.push(a.to_string());
            }
        }
        "cp" => {
            let paths = extract_non_flag_args(args);
            if paths.len() >= 2 {
                for src in &paths[..paths.len() - 1] {
                    read_targets.push((*src).to_string());
                }
                write_targets.push(paths[paths.len() - 1].to_string());
            }
        }
        "mv" => {
            let paths = extract_non_flag_args(args);
            if paths.len() >= 2 {
                for src in &paths[..paths.len() - 1] {
                    read_targets.push((*src).to_string());
                    write_targets.push((*src).to_string());
                }
                write_targets.push(paths[paths.len() - 1].to_string());
            }
        }
        "ls" | "tree" | "realpath" => {
            let paths = extract_non_flag_args(args);
            if paths.is_empty() {
                read_targets.push(".".to_string());
            } else {
                for p in paths {
                    read_targets.push(p.to_string());
                }
            }
        }
        "cat" | "wc" | "stat" => {
            for p in extract_non_flag_args(args) {
                read_targets.push(p.to_string());
            }
        }
        "head" | "tail" => {
            for p in extract_head_tail_files(args) {
                read_targets.push(p.to_string());
            }
        }
        "cd" => {
            let target = args
                .first()
                .map(String::as_str)
                .unwrap_or_else(|| env.get("HOME").map(String::as_str).unwrap_or("~"));
            read_targets.push(target.to_string());
        }
        _ => {}
    }

    if !policy.write_roots.is_empty() {
        for t in &write_targets {
            if !path_under_roots(t, &policy.write_roots, cwd) {
                return Err("Permission denied: path outside session write_roots");
            }
        }
    }

    if !policy.read_roots.is_empty() {
        for t in &read_targets {
            if !path_under_roots(t, &policy.read_roots, cwd) {
                return Err("Permission denied: path outside session read_roots");
            }
        }
    }

    Ok(())
}

fn is_cmd_denied(
    raw_cmd: &str,
    parsed_prog: &str,
    parsed_args: &[String],
    policy: &SessionPolicyParams,
) -> bool {
    if policy.deny_cmds.is_empty() {
        return false;
    }

    let prog_base = Path::new(parsed_prog)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(parsed_prog);

    let full_cmd = if parsed_args.is_empty() {
        raw_cmd.trim().to_string()
    } else {
        format!("{parsed_prog} {}", parsed_args.join(" "))
    };

    for denied in &policy.deny_cmds {
        let d = denied.trim();
        if d.is_empty() {
            continue;
        }
        if parsed_prog == d || prog_base == d {
            return true;
        }
        if full_cmd == d
            || full_cmd.starts_with(&format!("{d} "))
            || full_cmd.starts_with(&format!("{d}\t"))
        {
            return true;
        }
        for segment in raw_cmd.split([';', '|', '&', '\n']) {
            let seg = segment.trim();
            if seg.is_empty() {
                continue;
            }
            if seg == d || seg.starts_with(&format!("{d} ")) || seg.starts_with(&format!("{d}\t")) {
                return true;
            }
            if let Some(first_word) = seg.split_whitespace().next() {
                let first_base = Path::new(first_word)
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or(first_word);
                if first_word == d || first_base == d {
                    return true;
                }
            }
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    fn make_engine() -> ExecEngine {
        let index = Arc::new(WorkspaceManager::new());
        ExecEngine::new(index)
    }

    #[test]
    fn session_policy_roundtrip() {
        let engine = make_engine();
        let default_pol = engine.get_session_policy("agent-1");
        assert_eq!(default_pol.session_id, "agent-1");
        assert!(default_pol.read_roots.is_empty());
        assert!(default_pol.write_roots.is_empty());

        let pol = SessionPolicyParams {
            session_id: "agent-1".to_string(),
            read_roots: vec!["/tmp".to_string()],
            write_roots: vec!["/tmp/jail".to_string()],
            deny_cmds: vec!["rm".to_string(), "git push".to_string()],
            context_paths: vec!["README.md".to_string()],
            qos: Some("background".to_string()),
        };
        let saved = engine.set_session_policy(pol.clone());
        assert_eq!(saved, pol);
        assert_eq!(engine.get_session_policy("agent-1"), pol);
    }

    #[test]
    fn builtin_write_and_read_jails_enforced() {
        let engine = make_engine();
        let base = std::env::temp_dir().join(format!("slim_term_jail_{}", std::process::id()));
        let allowed_dir = base.join("allowed");
        let outside_dir = base.join("outside");
        let _ = std::fs::remove_dir_all(&base);
        std::fs::create_dir_all(&allowed_dir).unwrap();
        std::fs::create_dir_all(&outside_dir).unwrap();
        std::fs::write(allowed_dir.join("ok.txt"), "hello\n").unwrap();
        std::fs::write(outside_dir.join("secret.txt"), "secret\n").unwrap();

        engine.set_session_policy(SessionPolicyParams {
            session_id: "jailed".to_string(),
            read_roots: vec![allowed_dir.to_string_lossy().into_owned()],
            write_roots: vec![allowed_dir.to_string_lossy().into_owned()],
            deny_cmds: Vec::new(),
            context_paths: Vec::new(),
            qos: None,
        });

        // Allowed read
        let ok_read = engine.run_builtin(&FsBuiltinParams {
            session_id: "jailed".to_string(),
            op: "cat".to_string(),
            args: vec![allowed_dir.join("ok.txt").to_string_lossy().into_owned()],
            cwd: Some(allowed_dir.to_string_lossy().into_owned()),
        });
        assert_eq!(ok_read.exit_code, Some(0));
        assert_eq!(ok_read.stdout.trim(), "hello");

        // Blocked read outside read_roots
        let bad_read = engine.run_builtin(&FsBuiltinParams {
            session_id: "jailed".to_string(),
            op: "cat".to_string(),
            args: vec![outside_dir.join("secret.txt").to_string_lossy().into_owned()],
            cwd: Some(allowed_dir.to_string_lossy().into_owned()),
        });
        assert_eq!(bad_read.exit_code, Some(126));
        assert!(bad_read.stderr.unwrap_or_default().contains("read_roots"));

        // Allowed write
        let ok_mkdir = engine.run_builtin(&FsBuiltinParams {
            session_id: "jailed".to_string(),
            op: "mkdir".to_string(),
            args: vec!["sub".to_string()],
            cwd: Some(allowed_dir.to_string_lossy().into_owned()),
        });
        assert_eq!(ok_mkdir.exit_code, Some(0));

        // Blocked write outside write_roots
        let bad_mkdir = engine.run_builtin(&FsBuiltinParams {
            session_id: "jailed".to_string(),
            op: "mkdir".to_string(),
            args: vec![outside_dir.join("nope").to_string_lossy().into_owned()],
            cwd: Some(allowed_dir.to_string_lossy().into_owned()),
        });
        assert_eq!(bad_mkdir.exit_code, Some(126));
        assert!(
            bad_mkdir
                .stderr
                .unwrap_or_default()
                .contains("Permission denied: path outside session write_roots")
        );

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn exec_run_deny_cmds_and_background_qos() {
        let engine = make_engine();
        engine.set_session_policy(SessionPolicyParams {
            session_id: "s-deny".to_string(),
            read_roots: Vec::new(),
            write_roots: Vec::new(),
            deny_cmds: vec!["rm".to_string(), "git push".to_string()],
            context_paths: Vec::new(),
            qos: Some("background".to_string()),
        });

        let blocked = engine.exec_run(&ExecRunParams {
            session_id: "s-deny".to_string(),
            cmd: "/bin/rm".to_string(),
            args: vec!["-rf".to_string(), "/tmp/nonexistent".to_string()],
            cwd: None,
            env: BTreeMap::new(),
            mode: "auto".to_string(),
            timeout_ms: 5_000,
            cache: false,
            compact: true,
            background: false,
            label: None,
            agent_kind: None,
            role: None,
        });
        assert_eq!(blocked.exit_code, Some(126));
        assert_eq!(
            blocked.stderr.as_deref(),
            Some("Permission denied: command blocked by session policy")
        );

        let blocked_prefix = engine.exec_run(&ExecRunParams {
            session_id: "s-deny".to_string(),
            cmd: "git push --force".to_string(),
            args: Vec::new(),
            cwd: None,
            env: BTreeMap::new(),
            mode: "auto".to_string(),
            timeout_ms: 5_000,
            cache: false,
            compact: true,
            background: false,
            label: None,
            agent_kind: None,
            role: None,
        });
        assert_eq!(blocked_prefix.exit_code, Some(126));

        let allowed = engine.exec_run(&ExecRunParams {
            session_id: "s-deny".to_string(),
            cmd: "echo hello".to_string(),
            args: Vec::new(),
            cwd: None,
            env: BTreeMap::new(),
            mode: "auto".to_string(),
            timeout_ms: 5_000,
            cache: false,
            compact: true,
            background: false,
            label: None,
            agent_kind: None,
            role: None,
        });
        assert_eq!(allowed.exit_code, Some(0));
        assert_eq!(allowed.stdout.trim(), "hello");
    }

    #[test]
    fn file_lease_atomic_acquire_check_list_release() {
        let engine = make_engine();

        // Agent 1 acquires a.rs and b.rs
        let r1 = engine.file_lease(&FileLeaseParams {
            action: "acquire".to_string(),
            session_id: "a1".to_string(),
            paths: vec!["./src/a.rs".to_string(), "src/b.rs".to_string()],
        });
        assert!(r1.ok);
        assert_eq!(r1.acquired, vec!["src/a.rs", "src/b.rs"]);
        assert!(r1.conflicts.is_empty());

        // Agent 2 tries to acquire c.rs + a.rs -> must fail atomically (c.rs NOT acquired)
        let r2 = engine.file_lease(&FileLeaseParams {
            action: "acquire".to_string(),
            session_id: "a2".to_string(),
            paths: vec!["src/c.rs".to_string(), "src/a.rs".to_string()],
        });
        assert!(!r2.ok);
        assert!(r2.acquired.is_empty());
        assert_eq!(
            r2.conflicts,
            vec![FileLeaseConflict {
                path: "src/a.rs".to_string(),
                owner: "a1".to_string(),
            }]
        );

        // Verify c.rs was NOT leaked into leases
        let list = engine.file_lease(&FileLeaseParams {
            action: "list".to_string(),
            session_id: "a2".to_string(),
            paths: Vec::new(),
        });
        assert!(list.ok);
        assert_eq!(list.leases.len(), 2);

        // Check without acquiring
        let chk = engine.file_lease(&FileLeaseParams {
            action: "check".to_string(),
            session_id: "a2".to_string(),
            paths: vec!["src/c.rs".to_string(), "src/b.rs".to_string()],
        });
        assert!(!chk.ok);
        assert_eq!(chk.conflicts.len(), 1);
        assert_eq!(chk.conflicts[0].path, "src/b.rs");

        // Release all for a1
        let rel = engine.file_lease(&FileLeaseParams {
            action: "release".to_string(),
            session_id: "a1".to_string(),
            paths: Vec::new(),
        });
        assert!(rel.ok);

        // Now a2 can acquire a.rs
        let r3 = engine.file_lease(&FileLeaseParams {
            action: "acquire".to_string(),
            session_id: "a2".to_string(),
            paths: vec!["src/a.rs".to_string()],
        });
        assert!(r3.ok);
    }

    #[test]
    fn jobs_list_reports_agent_metadata_and_status() {
        let engine = make_engine();
        let started = engine.exec_run(&ExecRunParams {
            session_id: "agent-s1".to_string(),
            cmd: "/bin/sh".to_string(),
            args: vec!["-c".to_string(), "echo ready; sleep 0.2".to_string()],
            cwd: None,
            env: BTreeMap::new(),
            mode: "pipe".to_string(),
            timeout_ms: 5_000,
            cache: false,
            compact: false,
            background: true,
            label: Some("worker-alpha".to_string()),
            agent_kind: Some("claude".to_string()),
            role: Some("backend".to_string()),
        });
        let job_id = started.job_id.expect("background job_id");

        let jobs = engine.jobs_list();
        let entry = jobs.iter().find(|j| j.job_id == job_id).expect("job in jobs_list");
        assert_eq!(entry.label.as_deref(), Some("worker-alpha"));
        assert_eq!(entry.agent_kind.as_deref(), Some("claude"));
        assert_eq!(entry.role.as_deref(), Some("backend"));
        assert!(!entry.is_pty);
        assert!(entry.started_at > 0);
        assert!(entry.pid > 0);
        if entry.status == "running" {
            assert_eq!(entry.exit_code, None);
        }

        let waited = engine
            .proc_wait(&ProcWaitParams {
                job_id: job_id.clone(),
                until_regex: None,
                timeout_ms: 5_000,
                detect_prompts: false,
            })
            .expect("proc_wait");
        assert!(!waited.running);
        assert_eq!(waited.exit_code, Some(0));

        let jobs_after = engine.jobs_list();
        let after = jobs_after.iter().find(|j| j.job_id == job_id).unwrap();
        assert_eq!(after.status, "exited");
        assert_eq!(after.exit_code, Some(0));
        assert_eq!(after.waiting_for_prompt, None);
    }

    #[test]
    fn jobs_list_detects_waiting_for_prompt_and_nonzero_exit() {
        let engine = make_engine();
        let started = engine.exec_run(&ExecRunParams {
            session_id: "prompt-s1".to_string(),
            cmd: "/bin/sh".to_string(),
            args: vec![
                "-c".to_string(),
                "printf 'Proceed? [y/N] '; sleep 0.3; exit 7".to_string(),
            ],
            cwd: None,
            env: BTreeMap::new(),
            mode: "pipe".to_string(),
            timeout_ms: 5_000,
            cache: false,
            compact: false,
            background: true,
            label: Some("prompt-worker".to_string()),
            agent_kind: Some("codex".to_string()),
            role: Some("reviewer".to_string()),
        });
        let job_id = started.job_id.expect("job_id");

        let deadline = Instant::now() + Duration::from_secs(2);
        let mut saw_prompt = false;
        while Instant::now() < deadline {
            let jobs = engine.jobs_list();
            if let Some(j) = jobs.iter().find(|j| j.job_id == job_id) {
                if j.status == "running" && j.waiting_for_prompt.is_some() {
                    saw_prompt = true;
                    assert_eq!(j.exit_code, None);
                    break;
                }
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        assert!(saw_prompt, "expected jobs_list to report waiting_for_prompt while running");

        let _ = engine.proc_wait(&ProcWaitParams {
            job_id: job_id.clone(),
            until_regex: None,
            timeout_ms: 5_000,
            detect_prompts: false,
        });
        let jobs_after = engine.jobs_list();
        let after = jobs_after.iter().find(|j| j.job_id == job_id).unwrap();
        assert_eq!(after.status, "exited");
        assert_eq!(after.exit_code, Some(7));
        assert_eq!(after.waiting_for_prompt, None);
    }

    #[test]
    fn proc_ctl_resize_updates_pty_winsize() {
        let engine = make_engine();
        let started = engine.exec_run(&ExecRunParams {
            session_id: "pty-s1".to_string(),
            cmd: "/bin/sh".to_string(),
            args: vec![
                "-c".to_string(),
                "sleep 0.3; stty size; exit 0".to_string(),
            ],
            cwd: None,
            env: BTreeMap::new(),
            mode: "pty".to_string(),
            timeout_ms: 5_000,
            cache: false,
            compact: false,
            background: true,
            label: Some("pty-resize".to_string()),
            agent_kind: Some("shell".to_string()),
            role: None,
        });
        let job_id = started.job_id.expect("pty job_id");

        let jobs = engine.jobs_list();
        let entry = jobs.iter().find(|j| j.job_id == job_id).unwrap();
        assert!(entry.is_pty);

        let resized = engine
            .proc_ctl(&ProcCtlParams {
                job_id: job_id.clone(),
                action: "resize".to_string(),
                data: None,
                signal: None,
                cursor: None,
                cols: Some(132),
                rows: Some(42),
            })
            .expect("resize succeeds on PTY");
        assert!(resized.job_id.as_deref() == Some(job_id.as_str()));

        let waited = engine
            .proc_wait(&ProcWaitParams {
                job_id,
                until_regex: None,
                timeout_ms: 5_000,
                detect_prompts: false,
            })
            .expect("proc_wait");
        assert_eq!(waited.exit_code, Some(0));
        assert!(
            waited.stdout.contains("42 132"),
            "expected '42 132' from stty size, got: {:?}",
            waited.stdout
        );
    }

    #[test]
    fn subscribe_job_streams_chunks_prompt_and_exit() {
        let engine = make_engine();
        let started = engine.exec_run(&ExecRunParams {
            session_id: "sub-s1".to_string(),
            cmd: "/bin/sh".to_string(),
            args: vec![
                "-c".to_string(),
                "echo line1; printf 'Continue? [y/N] '; sleep 0.1; echo line2".to_string(),
            ],
            cwd: None,
            env: BTreeMap::new(),
            mode: "pipe".to_string(),
            timeout_ms: 5_000,
            cache: false,
            compact: false,
            background: true,
            label: None,
            agent_kind: None,
            role: None,
        });
        let job_id = started.job_id.expect("background job_id");

        let mut chunks = String::new();
        let mut saw_prompt = None;
        let mut saw_exit = None;
        let mut last_cursor = 0usize;

        engine
            .subscribe_job(&job_id, 0, |ev| {
                match ev {
                    StreamEvent::Chunk { data, cursor, .. } => {
                        chunks.push_str(&data);
                        assert!(cursor >= last_cursor);
                        last_cursor = cursor;
                    }
                    StreamEvent::PromptDetected { prompt, .. } => {
                        saw_prompt = Some(prompt);
                    }
                    StreamEvent::Exit { code, .. } => {
                        saw_exit = Some(code);
                    }
                }
                true
            })
            .expect("subscribe_job");

        assert!(chunks.contains("line1"), "chunks: {chunks:?}");
        assert!(chunks.contains("line2"), "chunks: {chunks:?}");
        assert!(saw_prompt.is_some(), "expected prompt_detected event");
        assert_eq!(saw_exit, Some(Some(0)));
        assert!(last_cursor > 0);
    }

    #[test]
    fn tmux_list_and_send_handle_missing_target_cleanly() {
        let engine = make_engine();
        let _panes = engine.tmux_list();
        let err = engine.tmux_send(&TmuxSendParams {
            target: "__slim_term_nonexistent_session_99999:0.0".to_string(),
            text: "echo hi".to_string(),
            enter: true,
        });
        assert!(err.is_err(), "expected tmux_send to fail on nonexistent target");
    }
}
