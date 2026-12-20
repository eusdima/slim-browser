use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

pub fn default_socket_path() -> String {
    for var in ["SLIM_TERM_SOCKET", "SLIM_TERM_SOCK"] {
        if let Ok(sock) = std::env::var(var) {
            let trimmed = sock.trim();
            if !trimmed.is_empty() {
                return trimmed.to_string();
            }
        }
    }
    if let Ok(home) = std::env::var("HOME") {
        let trimmed = home.trim();
        if !trimmed.is_empty() {
            return format!("{trimmed}/.local/state/slim-term/daemon.sock");
        }
    }
    let uid = unsafe { getuid_fallback() };
    format!("/tmp/slim-term-{uid}.sock")
}

unsafe fn getuid_fallback() -> u32 {
    unsafe extern "C" {
        fn getuid() -> u32;
    }
    unsafe { getuid() }
}

// MARK: - Wire Request / Response Envelope (NDJSON over Unix Domain Socket)

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "method", content = "params", rename_all = "snake_case")]
pub enum DaemonRequest {
    Health,
    Stats,
    Shutdown,
    IndexWorkspace(IndexWorkspaceParams),
    FsFind(FsFindParams),
    FsGrep(FsGrepParams),
    FsSymbols(FsSymbolsParams),
    FsBuiltin(FsBuiltinParams),
    CtxBundle(CtxBundleParams),
    ExecRun(ExecRunParams),
    ExecBatch(ExecBatchParams),
    ProcWait(ProcWaitParams),
    ProcCtl(ProcCtlParams),
    ProcSubscribe(ProcSubscribeParams),
    JobsList,
    TmuxList,
    TmuxAttach {
        target: String,
        #[serde(default)]
        label: Option<String>,
        #[serde(default)]
        cols: Option<u16>,
        #[serde(default)]
        rows: Option<u16>,
    },
    TmuxSend(TmuxSendParams),
    SessionsList,
    SetSessionPolicy(SessionPolicyParams),
    GetSessionPolicy { session_id: String },
    FileLease(FileLeaseParams),
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonResponse {
    pub ok: bool,
    pub duration_us: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub data: Option<serde_json::Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

impl DaemonResponse {
    pub fn success<T: Serialize>(duration_us: u64, value: &T) -> Self {
        Self {
            ok: true,
            duration_us,
            data: serde_json::to_value(value).ok(),
            error: None,
        }
    }

    pub fn err(duration_us: u64, msg: impl Into<String>) -> Self {
        Self {
            ok: false,
            duration_us,
            data: None,
            error: Some(msg.into()),
        }
    }
}

// MARK: - Tool Parameter Structs

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct IndexWorkspaceParams {
    pub workspace: String,
    #[serde(default)]
    pub force: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FsFindParams {
    pub workspace: String,
    #[serde(default)]
    pub query: String,
    #[serde(default)]
    pub glob: Option<String>,
    #[serde(default = "default_50")]
    pub limit: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FsGrepParams {
    pub workspace: String,
    pub pattern: String,
    #[serde(default)]
    pub glob: Option<String>,
    #[serde(default)]
    pub regex: bool,
    #[serde(default)]
    pub case_insensitive: bool,
    #[serde(default)]
    pub context_lines: usize,
    #[serde(default = "default_100")]
    pub limit: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FsSymbolsParams {
    pub workspace: String,
    #[serde(default)]
    pub query: Option<String>,
    #[serde(default)]
    pub file: Option<String>,
    #[serde(default)]
    pub kind: Option<String>,
    #[serde(default = "default_100")]
    pub limit: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FsBuiltinParams {
    #[serde(default = "default_session")]
    pub session_id: String,
    pub op: String, // ls, cat, head, tail, wc, stat, mkdir, rm, cp, mv, realpath, pwd, env, tree
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub cwd: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CtxBundleParams {
    pub workspace: String,
    #[serde(default)]
    pub query: Option<String>,
    #[serde(default)]
    pub grep: Option<String>,
    #[serde(default)]
    pub symbol_query: Option<String>,
    #[serde(default = "default_true")]
    pub include_git: bool,
    #[serde(default = "default_4000")]
    pub max_tokens: usize,
    #[serde(default)]
    pub session_id: Option<String>,
    #[serde(default)]
    pub context_paths: Vec<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct SessionPolicyParams {
    #[serde(default = "default_session")]
    pub session_id: String,
    #[serde(default)]
    pub read_roots: Vec<String>,
    #[serde(default)]
    pub write_roots: Vec<String>,
    #[serde(default)]
    pub deny_cmds: Vec<String>,
    #[serde(default)]
    pub context_paths: Vec<String>,
    #[serde(default)]
    pub qos: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FileLeaseParams {
    pub action: String, // acquire | release | list | check
    #[serde(default = "default_session")]
    pub session_id: String,
    #[serde(default)]
    pub paths: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct FileLeaseConflict {
    pub path: String,
    pub owner: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct FileLeaseResult {
    pub ok: bool,
    pub acquired: Vec<String>,
    pub conflicts: Vec<FileLeaseConflict>,
    pub leases: Vec<FileLeaseConflict>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExecRunParams {
    #[serde(default = "default_session")]
    pub session_id: String,
    pub cmd: String,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub cwd: Option<String>,
    #[serde(default)]
    pub env: BTreeMap<String, String>,
    #[serde(default = "default_mode")]
    pub mode: String, // auto | tier0 | pipe | pty
    #[serde(default = "default_30000")]
    pub timeout_ms: u64,
    #[serde(default = "default_true")]
    pub cache: bool,
    #[serde(default = "default_true")]
    pub compact: bool,
    #[serde(default)]
    pub background: bool,
    #[serde(default)]
    pub label: Option<String>,
    #[serde(default)]
    pub agent_kind: Option<String>,
    #[serde(default)]
    pub role: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExecBatchParams {
    pub jobs: Vec<ExecRunParams>,
    #[serde(default = "default_16")]
    pub concurrency: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProcWaitParams {
    pub job_id: String,
    #[serde(default)]
    pub until_regex: Option<String>,
    #[serde(default = "default_30000")]
    pub timeout_ms: u64,
    #[serde(default = "default_true")]
    pub detect_prompts: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProcCtlParams {
    pub job_id: String,
    pub action: String, // status | stdin | signal | kill | tail | resize
    #[serde(default)]
    pub data: Option<String>,
    #[serde(default)]
    pub signal: Option<i32>,
    #[serde(default)]
    pub cursor: Option<usize>,
    #[serde(default)]
    pub cols: Option<u16>,
    #[serde(default)]
    pub rows: Option<u16>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProcSubscribeParams {
    pub job_id: String,
    #[serde(default)]
    pub cursor: Option<usize>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "event", rename_all = "snake_case")]
pub enum StreamEvent {
    Chunk {
        job_id: String,
        data: String,
        cursor: usize,
    },
    PromptDetected {
        job_id: String,
        prompt: String,
    },
    Exit {
        job_id: String,
        code: Option<i32>,
        duration_us: u64,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct JobSummary {
    pub job_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub agent_kind: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub role: Option<String>,
    pub pid: i32,
    pub cwd: String,
    pub status: String,
    pub exit_code: Option<i32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub waiting_for_prompt: Option<String>,
    pub started_at: u64,
    pub is_pty: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TmuxSendParams {
    pub target: String,
    pub text: String,
    #[serde(default = "default_true")]
    pub enter: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TmuxPane {
    pub target: String,
    pub session: String,
    pub window: String,
    pub pane: String,
    pub command: String,
    pub cwd: String,
    pub pid: u32,
    pub title: String,
}

// MARK: - Result Structs

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct IndexWorkspaceResult {
    pub workspace: String,
    pub file_count: usize,
    pub trigram_files: usize,
    pub symbol_count: usize,
    pub fs_gen: u64,
    pub index_time_us: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FileMatch {
    pub path: String,
    pub score: u32,
    pub size: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FsFindResult {
    pub workspace: String,
    pub total_indexed: usize,
    pub fs_gen: u64,
    pub matches: Vec<FileMatch>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GrepHit {
    pub path: String,
    pub line: usize,
    pub text: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FsGrepResult {
    pub workspace: String,
    pub candidates_checked: usize,
    pub total_indexed: usize,
    pub used_trigram_index: bool,
    pub hits: Vec<GrepHit>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SymbolEntry {
    pub path: String,
    pub line: usize,
    pub kind: String,
    pub name: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FsSymbolsResult {
    pub workspace: String,
    pub total_symbols: usize,
    pub symbols: Vec<SymbolEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CtxBundleResult {
    pub workspace: String,
    pub fs_gen: u64,
    pub files: Vec<FileMatch>,
    pub symbols: Vec<SymbolEntry>,
    pub grep_hits: Vec<GrepHit>,
    pub git_status: Option<String>,
    pub compact_text: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExecResult {
    pub session_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub job_id: Option<String>,
    pub tier: String, // T0 | T1 | T2 | CACHE
    pub exit_code: Option<i32>,
    pub running: bool,
    pub prompt_detected: Option<String>,
    pub cached: bool,
    pub duration_us: u64,
    pub stdout: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub stderr: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub spill_path: Option<String>,
    pub cwd: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExecBatchResult {
    pub results: Vec<ExecResult>,
    pub total_wall_us: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SessionSummary {
    pub session_id: String,
    pub cwd: String,
    pub command_count: u64,
    pub last_exit_code: Option<i32>,
    pub active_jobs: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonStats {
    pub pid: u32,
    pub phys_footprint_bytes: u64,
    pub resident_bytes: u64,
    pub sessions_count: usize,
    pub active_jobs: usize,
    pub active_ptys: usize,
    pub max_ptys: usize,
    pub indexed_workspaces: usize,
    pub total_indexed_files: usize,
    pub total_indexed_symbols: usize,
    pub cache_hits: u64,
    pub cache_misses: u64,
    pub tier0_calls: u64,
    pub tier1_calls: u64,
    pub tier2_calls: u64,
}

fn default_50() -> usize { 50 }
fn default_100() -> usize { 100 }
fn default_16() -> usize { 16 }
fn default_4000() -> usize { 4000 }
fn default_30000() -> u64 { 30_000 }
fn default_true() -> bool { true }
fn default_session() -> String { "default".to_string() }
fn default_mode() -> String { "auto".to_string() }

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    static ENV_LOCK: Mutex<()> = Mutex::new(());

    #[test]
    fn default_socket_path_prefers_slim_term_socket_over_sock() {
        let _guard = ENV_LOCK.lock().unwrap();
        let orig_socket = std::env::var("SLIM_TERM_SOCKET").ok();
        let orig_sock = std::env::var("SLIM_TERM_SOCK").ok();

        unsafe {
            std::env::set_var("SLIM_TERM_SOCKET", "/tmp/preferred.sock");
            std::env::set_var("SLIM_TERM_SOCK", "/tmp/fallback.sock");
        }
        assert_eq!(default_socket_path(), "/tmp/preferred.sock");

        unsafe {
            std::env::remove_var("SLIM_TERM_SOCKET");
        }
        assert_eq!(default_socket_path(), "/tmp/fallback.sock");

        unsafe {
            std::env::remove_var("SLIM_TERM_SOCK");
        }
        let home_default = default_socket_path();
        assert!(
            home_default.ends_with("/.local/state/slim-term/daemon.sock")
                || home_default.starts_with("/tmp/slim-term-"),
            "unexpected default socket path: {home_default}"
        );

        unsafe {
            match orig_socket {
                Some(v) => std::env::set_var("SLIM_TERM_SOCKET", v),
                None => std::env::remove_var("SLIM_TERM_SOCKET"),
            }
            match orig_sock {
                Some(v) => std::env::set_var("SLIM_TERM_SOCK", v),
                None => std::env::remove_var("SLIM_TERM_SOCK"),
            }
        }
    }

    #[test]
    fn stream_event_exit_serializes_code_and_duration_us() {
        let ev = StreamEvent::Exit {
            job_id: "j7".to_string(),
            code: Some(0),
            duration_us: 1234,
        };
        let v = serde_json::to_value(&ev).unwrap();
        assert_eq!(v["event"], "exit");
        assert_eq!(v["job_id"], "j7");
        assert_eq!(v["code"], 0);
        assert_eq!(v["duration_us"], 1234);
    }

    #[test]
    fn tmux_send_params_defaults_enter_true() {
        let req: DaemonRequest = serde_json::from_str(
            r#"{"method":"tmux_send","params":{"target":"dev:0.0","text":"echo hi"}}"#,
        )
        .unwrap();
        match req {
            DaemonRequest::TmuxSend(p) => {
                assert_eq!(p.target, "dev:0.0");
                assert_eq!(p.text, "echo hi");
                assert!(p.enter);
            }
            other => panic!("expected TmuxSend, got {other:?}"),
        }

        let req_no_enter: DaemonRequest = serde_json::from_str(
            r#"{"method":"tmux_send","params":{"target":"dev:0.0","text":"ls","enter":false}}"#,
        )
        .unwrap();
        match req_no_enter {
            DaemonRequest::TmuxSend(p) => assert!(!p.enter),
            other => panic!("expected TmuxSend, got {other:?}"),
        }
    }
}
