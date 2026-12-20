pub mod compact;
pub mod tier0;

use regex::Regex;
use rustc_hash::FxHashMap;
use slim_term_index::WorkspaceManager;
use slim_term_proto::{
    DaemonStats, ExecBatchParams, ExecBatchResult, ExecResult, ExecRunParams, FsBuiltinParams,
    ProcCtlParams, ProcWaitParams, SessionSummary,
};
use std::collections::BTreeMap;
use std::ffi::CString;
use std::os::fd::RawFd;
use std::ptr;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, RwLock};
use std::time::{Duration, Instant};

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
}

impl VirtualSession {
    fn new(cwd: String) -> Self {
        Self {
            cwd,
            env: BTreeMap::new(),
            command_count: 0,
            last_exit_code: None,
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
    pub pid: libc::pid_t,
    pub cwd: String,
    pub tier: String,
    pub started_at: Instant,
    stdin_fd: Mutex<Option<RawFd>>,
    state: Mutex<JobState>,
    cvar: Condvar,
}

impl JobHandle {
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
    ) -> (String, BTreeMap<String, String>) {
        let mut sessions = self.sessions.write().unwrap();
        let sess = sessions
            .entry(session_id.to_string())
            .or_insert_with(|| VirtualSession::new(Self::default_cwd()));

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
        (effective_cwd, env)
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
            .or_insert_with(|| VirtualSession::new(Self::default_cwd()));
        sess.command_count += 1;
        if exit_code.is_some() {
            sess.last_exit_code = exit_code;
        }
        if let Some(c) = new_cwd {
            sess.cwd = c.to_string();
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
        let (cwd, env) = self.resolve_session(&params.session_id, params.cwd.as_deref(), &BTreeMap::new());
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
        let (cwd, env) = self.resolve_session(&params.session_id, params.cwd.as_deref(), &params.env);
        let mode = params.mode.as_str();

        // Parse direct invocation if args is empty and no shell metacharacters
        let (parsed_prog, parsed_args, needs_shell) = parse_command(&params.cmd, &params.args);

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
        pty_guard: Option<PtySlotGuard>,
        heavy_guard: Option<HeavyBuildGuard>,
    ) -> ExecResult {
        let handle = Arc::new(JobHandle {
            job_id: job_id.clone(),
            session_id: session_id.clone(),
            pid,
            cwd: cwd.clone(),
            tier: tier.clone(),
            started_at: start,
            stdin_fd: Mutex::new(stdin_fd),
            state: Mutex::new(JobState {
                stdout: Vec::new(),
                stderr: Vec::new(),
                running: true,
                exit_code: None,
            }),
            cvar: Condvar::new(),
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
            duration_us: handle.started_at.elapsed().as_micros() as u64,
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
            duration_us: handle.started_at.elapsed().as_micros() as u64,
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
        let mut st = handle.state.lock().unwrap();
        st.running = false;
        st.exit_code = code;
        handle.cvar.notify_all();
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
                    let mut st = handle.state.lock().unwrap();
                    st.stdout.extend_from_slice(&chunk);
                    handle.cvar.notify_all();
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
                    let mut st = handle.state.lock().unwrap();
                    st.stderr.extend_from_slice(&chunk);
                    handle.cvar.notify_all();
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
    let mut st = handle.state.lock().unwrap();
    st.running = false;
    st.exit_code = code;
    handle.cvar.notify_all();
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
