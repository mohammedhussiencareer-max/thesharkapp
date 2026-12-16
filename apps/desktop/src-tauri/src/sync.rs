//! The "update sales" program: how it is started, how its lines are read, and
//! how the app keeps one of it at a time.
//!
//! The program is Node plus one bundled file (`apps/pos-sync`). It gets one
//! JSON line on stdin (mode, publishable key, access token) and writes one JSON
//! object per line on stdout. This module forwards a line only when it parses
//! into a known event; everything else is dropped. stderr is not read at all.
//! The process is behind small traits so that tests can use a fake or a
//! harmless program.

use serde::{Deserialize, Serialize};
use std::ffi::OsString;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread;

/// The lines of the program are short. A longer line is not an event.
const MAX_LINE_BYTES: u64 = 8 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum SyncMode {
    #[serde(rename = "period")]
    Period,
    #[serde(rename = "period-full")]
    PeriodFull,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Step {
    Starting,
    Reading,
    Sending,
    CheckingMissing,
    ApplyingScope,
    Finishing,
    Done,
}

/// The only mistakes the screen can tell apart.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ErrorCode {
    SyncRunning,
    RunLost,
    GcloudMissing,
    GcloudLogin,
    PosRefused,
    SessionInvalid,
    Network,
    Other,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct Counts {
    pub read: u64,
    pub inserted: u64,
    pub updated: u64,
    pub unchanged: u64,
    pub stale: u64,
    pub missing: u64,
    pub shifts_upserted: u64,
    pub shifts_skipped: u64,
    pub transactions: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(
    tag = "type",
    rename_all = "snake_case",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
pub enum SyncEvent {
    Progress {
        step: Step,
        pages_done: u64,
        pages_total: u64,
        shifts_sent: u64,
        orders_sent: u64,
        round: u64,
    },
    Result {
        mode: SyncMode,
        complete: bool,
        pages: u64,
        shifts_sent: u64,
        confirmed_missing: u64,
        missing_shifts: u64,
        counts: Counts,
    },
    Error {
        code: ErrorCode,
    },
}

impl SyncEvent {
    fn is_terminal(&self) -> bool {
        !matches!(self, SyncEvent::Progress { .. })
    }

    fn other_error() -> SyncEvent {
        SyncEvent::Error {
            code: ErrorCode::Other,
        }
    }
}

/// One line of the program into one event, or nothing. Unknown types, unknown
/// fields, values outside the fixed lists and anything that is not JSON give
/// nothing.
pub fn parse_event_line(line: &str) -> Option<SyncEvent> {
    serde_json::from_str::<SyncEvent>(line.trim_end_matches(['\r', '\n'])).ok()
}

pub enum LineRead {
    Text(String),
    TooLong,
}

/// Reads one line of at most `MAX_LINE_BYTES`. A longer line is skipped to its
/// end and reported as `TooLong`. `None` is the end of the stream.
pub fn read_line_bounded<R: BufRead>(reader: &mut R) -> io::Result<Option<LineRead>> {
    let mut buffer = Vec::new();
    let read = reader
        .by_ref()
        .take(MAX_LINE_BYTES + 1)
        .read_until(b'\n', &mut buffer)?;
    if read == 0 {
        return Ok(None);
    }
    if buffer.last() == Some(&b'\n') {
        if buffer.len() as u64 > MAX_LINE_BYTES {
            return Ok(Some(LineRead::TooLong));
        }
        return Ok(Some(LineRead::Text(
            String::from_utf8_lossy(&buffer).into_owned(),
        )));
    }
    if (buffer.len() as u64) <= MAX_LINE_BYTES {
        // The stream ended in the middle of a line.
        return Ok(Some(LineRead::Text(
            String::from_utf8_lossy(&buffer).into_owned(),
        )));
    }
    // Too long: drop the rest of the line.
    loop {
        buffer.clear();
        let more = reader
            .by_ref()
            .take(MAX_LINE_BYTES)
            .read_until(b'\n', &mut buffer)?;
        if more == 0 || buffer.last() == Some(&b'\n') {
            return Ok(Some(LineRead::TooLong));
        }
    }
}

const TOKEN_MIN: usize = 16;
const TOKEN_MAX: usize = 4096;

/// A key or token that can go into a header: no whitespace, no control
/// characters. The program checks the kind of key again.
fn is_header_safe(value: &str) -> bool {
    (TOKEN_MIN..=TOKEN_MAX).contains(&value.len())
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._~+/=-".contains(&b))
}

/// The one line that the program reads from stdin.
fn input_line(mode: SyncMode, publishable_key: &str, access_token: &str) -> String {
    serde_json::json!({
        "mode": mode,
        "publishableKey": publishable_key,
        "accessToken": access_token,
    })
    .to_string()
}

/// What to start: fixed paths, nothing from the page.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LaunchSpec {
    pub program: PathBuf,
    pub args: Vec<OsString>,
}

#[cfg(windows)]
const NODE_FILE: &str = "node.exe";
#[cfg(not(windows))]
const NODE_FILE: &str = "node";

/// Windows can give a path in the `\\?\` form. Node reads the plain form.
pub fn plain_path(path: &Path) -> PathBuf {
    let text = path.to_string_lossy();
    match text.strip_prefix(r"\\?\") {
        Some(rest) if !rest.starts_with("UNC\\") => PathBuf::from(rest),
        _ => path.to_path_buf(),
    }
}

/// The Node binary sits beside the app (Tauri's external binary). The bundled
/// program is a resource. The only argument is the path of that file.
pub fn launch_spec(exe_dir: &Path, resource_dir: &Path) -> LaunchSpec {
    LaunchSpec {
        program: plain_path(&exe_dir.join(NODE_FILE)),
        args: vec![
            plain_path(&resource_dir.join("pos-sync").join("pos-sync.mjs")).into_os_string(),
        ],
    }
}

pub trait Killer: Send {
    fn kill(&mut self);
    fn wait(&mut self);
}

pub struct Spawned {
    pub stdin: Box<dyn Write + Send>,
    pub stdout: Box<dyn Read + Send>,
    pub killer: Box<dyn Killer>,
}

pub trait Launcher: Send + Sync {
    fn launch(&self, spec: &LaunchSpec) -> io::Result<Spawned>;
}

pub trait Sink: Send + Sync {
    fn emit(&self, event: &SyncEvent);
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum StartError {
    AlreadyRunning,
    BadInput,
    CannotStart,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct SyncStatus {
    pub running: bool,
    pub last: Option<SyncEvent>,
}

type SharedKiller = Arc<Mutex<Box<dyn Killer>>>;

#[derive(Default)]
struct State {
    running: bool,
    stdin: Option<Box<dyn Write + Send>>,
    killer: Option<SharedKiller>,
    last: Option<SyncEvent>,
}

struct Inner {
    launcher: Box<dyn Launcher>,
    sink: Arc<dyn Sink>,
    state: Mutex<State>,
}

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// One program at a time inside the app.
#[derive(Clone)]
pub struct SyncController {
    inner: Arc<Inner>,
}

impl SyncController {
    pub fn new(launcher: Box<dyn Launcher>, sink: Arc<dyn Sink>) -> Self {
        SyncController {
            inner: Arc::new(Inner {
                launcher,
                sink,
                state: Mutex::new(State::default()),
            }),
        }
    }

    pub fn status(&self) -> SyncStatus {
        let state = locked(&self.inner.state);
        SyncStatus {
            running: state.running,
            last: state.last.clone(),
        }
    }

    pub fn start(
        &self,
        spec: &LaunchSpec,
        mode: SyncMode,
        publishable_key: &str,
        access_token: &str,
    ) -> Result<(), StartError> {
        if !is_header_safe(publishable_key) || !is_header_safe(access_token) {
            return Err(StartError::BadInput);
        }
        {
            let mut state = locked(&self.inner.state);
            if state.running {
                return Err(StartError::AlreadyRunning);
            }
            // Taken before the launch, so that two calls cannot both start.
            state.running = true;
            state.last = None;
        }
        match self.launch(spec, mode, publishable_key, access_token) {
            Ok(()) => Ok(()),
            Err(error) => {
                let mut state = locked(&self.inner.state);
                state.running = false;
                state.stdin = None;
                state.killer = None;
                Err(error)
            }
        }
    }

    fn launch(
        &self,
        spec: &LaunchSpec,
        mode: SyncMode,
        publishable_key: &str,
        access_token: &str,
    ) -> Result<(), StartError> {
        let Spawned {
            mut stdin,
            stdout,
            killer,
        } = self
            .inner
            .launcher
            .launch(spec)
            .map_err(|_| StartError::CannotStart)?;
        let killer: SharedKiller = Arc::new(Mutex::new(killer));
        let line = input_line(mode, publishable_key, access_token);
        // stdin stays open after the line: closing it is how the program is told
        // to stop.
        if writeln!(stdin, "{line}")
            .and_then(|()| stdin.flush())
            .is_err()
        {
            drop(stdin);
            end_process(&killer);
            return Err(StartError::CannotStart);
        }
        {
            let mut state = locked(&self.inner.state);
            state.stdin = Some(stdin);
            state.killer = Some(Arc::clone(&killer));
        }
        let inner = Arc::clone(&self.inner);
        let reader_killer = Arc::clone(&killer);
        let spawned = thread::Builder::new()
            .name("sync-reader".into())
            .spawn(move || read_events(&inner, stdout, &reader_killer));
        if spawned.is_err() {
            end_process(&killer);
            return Err(StartError::CannotStart);
        }
        Ok(())
    }

    /// Ends the program. The pipe is closed first, then the process is killed.
    pub fn stop(&self) {
        let killer = {
            let mut state = locked(&self.inner.state);
            state.stdin = None;
            state.killer.clone()
        };
        if let Some(killer) = killer {
            locked(&killer).kill();
        }
    }
}

fn end_process(killer: &SharedKiller) {
    let mut killer = locked(killer);
    killer.kill();
    killer.wait();
}

fn read_events(inner: &Inner, stdout: Box<dyn Read + Send>, killer: &SharedKiller) {
    let mut reader = BufReader::new(stdout);
    let mut terminal: Option<SyncEvent> = None;
    loop {
        match read_line_bounded(&mut reader) {
            Ok(Some(LineRead::Text(text))) => {
                let Some(event) = parse_event_line(&text) else {
                    continue;
                };
                if event.is_terminal() {
                    terminal = Some(event);
                    break;
                }
                locked(&inner.state).last = Some(event.clone());
                inner.sink.emit(&event);
            }
            Ok(Some(LineRead::TooLong)) => continue,
            Ok(None) | Err(_) => break,
        }
    }
    // The program is done or gone. Make sure it is gone, then say how it ended.
    // A program that ended without a result or an error gets an error.
    end_process(killer);
    let event = terminal.unwrap_or_else(SyncEvent::other_error);
    {
        let mut state = locked(&inner.state);
        state.running = false;
        state.stdin = None;
        state.killer = None;
        state.last = Some(event.clone());
        // Sent under the lock: nobody may see "not running" and start the next
        // program before the page was told how this one ended.
        inner.sink.emit(&event);
    }
}

/// The real process: started directly (no shell, no console window), stderr
/// thrown away, nothing secret in the arguments or the environment.
pub struct ProcessLauncher;

impl ProcessLauncher {
    pub fn command(spec: &LaunchSpec) -> std::process::Command {
        let mut command = std::process::Command::new(&spec.program);
        command
            .args(&spec.args)
            // A variable of the user must not change what the program runs or
            // which token it uses. Removing adds nothing to the environment.
            .env_remove("NODE_OPTIONS")
            .env_remove("NODE_PATH")
            .env_remove("POS_ACCESS_TOKEN")
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null());
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            // CREATE_NO_WINDOW
            command.creation_flags(0x0800_0000);
        }
        command
    }
}

struct ChildKiller(std::process::Child);

impl Killer for ChildKiller {
    fn kill(&mut self) {
        let _ = self.0.kill();
    }

    fn wait(&mut self) {
        let _ = self.0.wait();
    }
}

impl Launcher for ProcessLauncher {
    fn launch(&self, spec: &LaunchSpec) -> io::Result<Spawned> {
        let mut child = ProcessLauncher::command(spec).spawn()?;
        let (Some(stdin), Some(stdout)) = (child.stdin.take(), child.stdout.take()) else {
            let _ = child.kill();
            let _ = child.wait();
            return Err(io::Error::other("pipes are missing"));
        };
        Ok(Spawned {
            stdin: Box::new(stdin),
            stdout: Box::new(stdout),
            killer: Box::new(ChildKiller(child)),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::VecDeque;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::sync::mpsc::{self, Receiver, Sender};
    use std::time::Duration;

    const KEY: &str = "sb_publishable_syntheticKey0123456789abcdef";
    const TOKEN: &str = "eyJhbGciOiJIUzI1NiJ9.eyJyb2xlIjoiYXV0aGVudGljYXRlZCJ9.c2lnbmF0dXJl";

    // ----- parsing -----

    fn progress_line() -> String {
        r#"{"type":"progress","step":"sending","pagesDone":1,"pagesTotal":3,"shiftsSent":2,"ordersSent":40,"round":0}"#
            .to_string()
    }

    fn result_line(complete: bool) -> String {
        format!(
            r#"{{"type":"result","mode":"period","complete":{complete},"pages":3,"shiftsSent":2,"confirmedMissing":0,"missingShifts":0,"counts":{{"read":40,"inserted":40,"updated":0,"unchanged":0,"stale":0,"missing":0,"shiftsUpserted":2,"shiftsSkipped":0,"transactions":9}}}}"#
        )
    }

    #[test]
    fn parses_the_three_known_lines() {
        assert_eq!(
            parse_event_line(&progress_line()),
            Some(SyncEvent::Progress {
                step: Step::Sending,
                pages_done: 1,
                pages_total: 3,
                shifts_sent: 2,
                orders_sent: 40,
                round: 0,
            })
        );
        match parse_event_line(&result_line(false)) {
            Some(SyncEvent::Result {
                complete: false,
                pages: 3,
                counts,
                ..
            }) => assert_eq!(counts.shifts_upserted, 2),
            other => panic!("unexpected {other:?}"),
        }
        assert_eq!(
            parse_event_line(r#"{"type":"error","code":"gcloud_login"}"#),
            Some(SyncEvent::Error {
                code: ErrorCode::GcloudLogin
            })
        );
        assert!(parse_event_line("{\"type\":\"error\",\"code\":\"other\"}\r\n").is_some());
    }

    #[test]
    fn every_error_code_of_the_list_parses_and_no_other_does() {
        for code in [
            "sync_running",
            "run_lost",
            "gcloud_missing",
            "gcloud_login",
            "pos_refused",
            "session_invalid",
            "network",
            "other",
        ] {
            let line = format!(r#"{{"type":"error","code":"{code}"}}"#);
            assert!(parse_event_line(&line).is_some(), "{code}");
        }
        for code in ["boom", "Other", "", "gcloud-login", "401"] {
            let line = format!(r#"{{"type":"error","code":"{code}"}}"#);
            assert!(parse_event_line(&line).is_none(), "{code}");
        }
    }

    #[test]
    fn drops_everything_that_is_not_a_known_event() {
        for line in [
            "",
            "plain text",
            "{}",
            "[]",
            r#"{"type":"log","text":"hello"}"#,
            r#"{"type":"error"}"#,
            r#"{"type":"error","code":"other","detail":"order 123"}"#,
            r#"{"type":"error","code":"other","message":"token abc"}"#,
            r#"{"type":"progress","step":"sending"}"#,
            r#"{"type":"progress","step":"hacking","pagesDone":1,"pagesTotal":1,"shiftsSent":1,"ordersSent":1,"round":0}"#,
            r#"{"type":"progress","step":"sending","pagesDone":-1,"pagesTotal":1,"shiftsSent":1,"ordersSent":1,"round":0}"#,
            r#"{"type":"progress","step":"sending","pagesDone":1,"pagesTotal":1,"shiftsSent":1,"ordersSent":1,"round":0,"orderId":"x"}"#,
            r#"{"type":"result","mode":"recent","complete":true,"pages":1,"shiftsSent":1,"confirmedMissing":0,"missingShifts":0,"counts":{"read":1,"inserted":1,"updated":0,"unchanged":0,"stale":0,"missing":0,"shiftsUpserted":1,"shiftsSkipped":0,"transactions":0}}"#,
        ] {
            assert!(parse_event_line(line).is_none(), "{line}");
        }
    }

    #[test]
    fn events_go_to_the_page_in_the_same_shape() {
        let event = parse_event_line(&result_line(true)).expect("parses");
        let value = serde_json::to_value(&event).expect("serializes");
        assert_eq!(value["type"], "result");
        assert_eq!(value["counts"]["shiftsUpserted"], 2);
        assert_eq!(value["confirmedMissing"], 0);
        let error = serde_json::to_value(SyncEvent::Error {
            code: ErrorCode::PosRefused,
        })
        .expect("serializes");
        assert_eq!(
            error,
            serde_json::json!({"type":"error","code":"pos_refused"})
        );
    }

    #[test]
    fn mode_is_an_enum_with_two_names() {
        assert_eq!(
            serde_json::from_str::<SyncMode>("\"period\"").ok(),
            Some(SyncMode::Period)
        );
        assert_eq!(
            serde_json::from_str::<SyncMode>("\"period-full\"").ok(),
            Some(SyncMode::PeriodFull)
        );
        for other in ["\"recent\"", "\"full\"", "\"\"", "1", "\"../x\""] {
            assert!(serde_json::from_str::<SyncMode>(other).is_err(), "{other}");
        }
    }

    #[test]
    fn long_and_broken_lines_are_bounded() {
        let mut data = Vec::new();
        data.extend_from_slice(b"first\n");
        data.extend(std::iter::repeat_n(b'x', 20_000));
        data.extend_from_slice(b"\nlast without newline");
        let mut reader = BufReader::new(&data[..]);
        let mut seen = Vec::new();
        while let Some(read) = read_line_bounded(&mut reader).expect("reads") {
            seen.push(match read {
                LineRead::Text(text) => text,
                LineRead::TooLong => "<too long>".to_string(),
            });
        }
        assert_eq!(seen, vec!["first\n", "<too long>", "last without newline"]);
    }

    // ----- paths, arguments, environment -----

    #[test]
    fn launch_spec_has_fixed_paths_and_one_argument() {
        let spec = launch_spec(Path::new("C:/app"), Path::new("C:/app/resources"));
        assert!(spec.program.ends_with(NODE_FILE));
        assert_eq!(spec.args.len(), 1);
        let script = PathBuf::from(&spec.args[0]);
        assert!(script.ends_with(Path::new("pos-sync").join("pos-sync.mjs")));
    }

    #[test]
    fn the_extended_prefix_is_removed_from_paths() {
        assert_eq!(
            plain_path(Path::new(r"\\?\C:\Users\me\app\node.exe")),
            PathBuf::from(r"C:\Users\me\app\node.exe")
        );
        assert_eq!(
            plain_path(Path::new(r"C:\plain\node.exe")),
            PathBuf::from(r"C:\plain\node.exe")
        );
        assert_eq!(
            plain_path(Path::new(r"\\?\UNC\server\share\node.exe")),
            PathBuf::from(r"\\?\UNC\server\share\node.exe")
        );
    }

    #[test]
    fn arguments_and_environment_hold_no_secret() {
        let spec = launch_spec(Path::new("C:/app"), Path::new("C:/app/resources"));
        let command = ProcessLauncher::command(&spec);
        let args: Vec<String> = command
            .get_args()
            .map(|arg| arg.to_string_lossy().into_owned())
            .collect();
        assert_eq!(args.len(), 1);
        // The environment of the program is the one of the app. The command adds
        // nothing to it; it only takes three variables out.
        for (name, value) in command.get_envs() {
            assert!(value.is_none(), "{name:?} is set");
        }
        let all = format!("{args:?} {:?}", command.get_program());
        for secret in [KEY, TOKEN] {
            assert!(!all.contains(secret));
        }
        let removed: Vec<String> = command
            .get_envs()
            .map(|(name, _)| name.to_string_lossy().into_owned())
            .collect();
        for name in ["NODE_OPTIONS", "NODE_PATH", "POS_ACCESS_TOKEN"] {
            assert!(removed.iter().any(|n| n == name), "{name}");
        }
    }

    // ----- the controller, with a fake process -----

    // The stdout of the fake program. It ends when the program has exited or
    // was killed, after every line that was sent before.
    struct Pipe {
        rx: Receiver<Vec<u8>>,
        rest: VecDeque<u8>,
        over: Arc<AtomicBool>,
    }

    impl Read for Pipe {
        fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
            while self.rest.is_empty() {
                match self.rx.recv_timeout(Duration::from_millis(5)) {
                    Ok(chunk) => self.rest.extend(chunk),
                    Err(mpsc::RecvTimeoutError::Timeout) => {
                        if self.over.load(Ordering::SeqCst) {
                            return Ok(0);
                        }
                    }
                    Err(mpsc::RecvTimeoutError::Disconnected) => return Ok(0),
                }
            }
            let mut n = 0;
            while n < out.len() {
                match self.rest.pop_front() {
                    Some(byte) => {
                        out[n] = byte;
                        n += 1;
                    }
                    None => break,
                }
            }
            Ok(n)
        }
    }
    struct Capture(Arc<Mutex<Vec<u8>>>, Arc<AtomicBool>);

    impl Write for Capture {
        fn write(&mut self, data: &[u8]) -> io::Result<usize> {
            locked(&self.0).extend_from_slice(data);
            Ok(data.len())
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    impl Drop for Capture {
        fn drop(&mut self) {
            self.1.store(true, Ordering::SeqCst);
        }
    }

    struct FakeKiller {
        killed: Arc<AtomicBool>,
        over: Arc<AtomicBool>,
    }

    impl Killer for FakeKiller {
        fn kill(&mut self) {
            self.killed.store(true, Ordering::SeqCst);
            self.over.store(true, Ordering::SeqCst);
        }
        fn wait(&mut self) {}
    }

    struct FakeLauncher {
        launches: AtomicUsize,
        fail: bool,
        wire: Mutex<Option<Wire>>,
    }

    struct Wire {
        program_out: Sender<Vec<u8>>,
        stdin_seen: Arc<Mutex<Vec<u8>>>,
        stdin_closed: Arc<AtomicBool>,
        killed: Arc<AtomicBool>,
        // Set by a test when the program exits by itself.
        exited: Arc<AtomicBool>,
    }

    impl Launcher for Arc<FakeLauncher> {
        fn launch(&self, _spec: &LaunchSpec) -> io::Result<Spawned> {
            self.launches.fetch_add(1, Ordering::SeqCst);
            if self.fail {
                return Err(io::Error::other("no such program"));
            }
            let (tx, rx) = mpsc::channel();
            let stdin_seen = Arc::new(Mutex::new(Vec::new()));
            let stdin_closed = Arc::new(AtomicBool::new(false));
            let killed = Arc::new(AtomicBool::new(false));
            let exited = Arc::new(AtomicBool::new(false));
            *locked(&self.wire) = Some(Wire {
                program_out: tx,
                stdin_seen: Arc::clone(&stdin_seen),
                stdin_closed: Arc::clone(&stdin_closed),
                killed: Arc::clone(&killed),
                exited: Arc::clone(&exited),
            });
            Ok(Spawned {
                stdin: Box::new(Capture(stdin_seen, stdin_closed)),
                stdout: Box::new(Pipe {
                    rx,
                    rest: VecDeque::new(),
                    over: Arc::clone(&exited),
                }),
                killer: Box::new(FakeKiller {
                    killed,
                    over: exited,
                }),
            })
        }
    }
    struct Collect(Mutex<Vec<SyncEvent>>);

    impl Sink for Collect {
        fn emit(&self, event: &SyncEvent) {
            locked(&self.0).push(event.clone());
        }
    }

    struct Rig {
        controller: SyncController,
        launcher: Arc<FakeLauncher>,
        sink: Arc<Collect>,
    }

    fn rig(fail: bool) -> Rig {
        let launcher = Arc::new(FakeLauncher {
            launches: AtomicUsize::new(0),
            fail,
            wire: Mutex::new(None),
        });
        let sink = Arc::new(Collect(Mutex::new(Vec::new())));
        let controller = SyncController::new(
            Box::new(Arc::clone(&launcher)),
            Arc::clone(&sink) as Arc<dyn Sink>,
        );
        Rig {
            controller,
            launcher,
            sink,
        }
    }

    fn spec() -> LaunchSpec {
        launch_spec(Path::new("C:/app"), Path::new("C:/app/resources"))
    }

    fn say(rig: &Rig, text: &str) {
        let wire = locked(&rig.launcher.wire);
        wire.as_ref()
            .expect("started")
            .program_out
            .send(format!("{text}\n").into_bytes())
            .expect("send");
    }

    fn until(condition: impl Fn() -> bool) {
        for _ in 0..500 {
            if condition() {
                return;
            }
            thread::sleep(Duration::from_millis(10));
        }
        panic!("timeout");
    }

    fn events(rig: &Rig) -> Vec<SyncEvent> {
        locked(&rig.sink.0).clone()
    }

    #[test]
    fn writes_one_line_to_stdin_and_keeps_stdin_open() {
        let rig = rig(false);
        rig.controller
            .start(&spec(), SyncMode::PeriodFull, KEY, TOKEN)
            .expect("starts");
        let wire = locked(&rig.launcher.wire);
        let wire = wire.as_ref().expect("wire");
        let text = String::from_utf8(locked(&wire.stdin_seen).clone()).expect("utf8");
        assert!(text.ends_with('\n'));
        assert_eq!(text.matches('\n').count(), 1);
        let value: serde_json::Value = serde_json::from_str(text.trim()).expect("json");
        assert_eq!(value["mode"], "period-full");
        assert_eq!(value["publishableKey"], KEY);
        assert_eq!(value["accessToken"], TOKEN);
        assert!(!wire.stdin_closed.load(Ordering::SeqCst));
        assert!(rig.controller.status().running);
    }

    #[test]
    fn forwards_known_lines_only_and_ends_on_the_result() {
        let rig = rig(false);
        rig.controller
            .start(&spec(), SyncMode::Period, KEY, TOKEN)
            .expect("starts");
        say(&rig, "hello from node");
        say(&rig, r#"{"type":"debug","token":"abc"}"#);
        say(&rig, &progress_line());
        say(&rig, r#"{"type":"error","code":"other","detail":"x"}"#);
        say(&rig, &result_line(true));
        say(&rig, &progress_line());
        until(|| !rig.controller.status().running);
        let seen = events(&rig);
        assert_eq!(seen.len(), 2);
        assert!(matches!(seen[0], SyncEvent::Progress { .. }));
        assert!(matches!(seen[1], SyncEvent::Result { complete: true, .. }));
        let status = rig.controller.status();
        assert_eq!(status.last.as_ref(), seen.get(1));
        let wire = locked(&rig.launcher.wire);
        assert!(wire.as_ref().expect("wire").killed.load(Ordering::SeqCst));
    }

    /// Takes its time with the last event, like a busy window.
    struct SlowSink(Mutex<Vec<SyncEvent>>);

    impl Sink for SlowSink {
        fn emit(&self, event: &SyncEvent) {
            if event.is_terminal() {
                thread::sleep(Duration::from_millis(150));
            }
            locked(&self.0).push(event.clone());
        }
    }

    #[test]
    fn the_page_hears_the_end_before_anybody_can_start_again() {
        let launcher = Arc::new(FakeLauncher {
            launches: AtomicUsize::new(0),
            fail: false,
            wire: Mutex::new(None),
        });
        let sink = Arc::new(SlowSink(Mutex::new(Vec::new())));
        let controller = SyncController::new(
            Box::new(Arc::clone(&launcher)),
            Arc::clone(&sink) as Arc<dyn Sink>,
        );
        controller
            .start(&spec(), SyncMode::Period, KEY, TOKEN)
            .expect("starts");
        locked(&launcher.wire)
            .as_ref()
            .expect("started")
            .program_out
            .send(format!("{}\n", result_line(true)).into_bytes())
            .expect("send");
        until(|| !controller.status().running);
        assert_eq!(locked(&sink.0).len(), 1);
    }
    #[test]
    fn the_program_may_not_end_without_a_result_or_an_error() {
        let rig = rig(false);
        rig.controller
            .start(&spec(), SyncMode::Period, KEY, TOKEN)
            .expect("starts");
        say(&rig, &progress_line());
        // The program dies by itself, without a result or an error.
        locked(&rig.launcher.wire)
            .as_ref()
            .expect("wire")
            .exited
            .store(true, Ordering::SeqCst);
        let killed = Arc::clone(&locked(&rig.launcher.wire).as_ref().expect("wire").killed);
        until(|| !rig.controller.status().running);
        assert!(killed.load(Ordering::SeqCst));
        let seen = events(&rig);
        assert_eq!(
            seen.last(),
            Some(&SyncEvent::Error {
                code: ErrorCode::Other
            })
        );
        assert_eq!(rig.controller.status().last, seen.last().cloned());
    }

    #[test]
    fn one_program_at_a_time() {
        let rig = rig(false);
        rig.controller
            .start(&spec(), SyncMode::Period, KEY, TOKEN)
            .expect("starts");
        assert_eq!(
            rig.controller.start(&spec(), SyncMode::Period, KEY, TOKEN),
            Err(StartError::AlreadyRunning)
        );
        assert_eq!(rig.launcher.launches.load(Ordering::SeqCst), 1);
        say(&rig, &result_line(true));
        until(|| !rig.controller.status().running);
        rig.controller
            .start(&spec(), SyncMode::Period, KEY, TOKEN)
            .expect("starts again after the end");
        assert_eq!(rig.launcher.launches.load(Ordering::SeqCst), 2);
    }

    #[test]
    fn two_calls_at_once_start_one_program() {
        let rig = rig(false);
        let handles: Vec<_> = (0..8)
            .map(|_| {
                let controller = rig.controller.clone();
                thread::spawn(move || controller.start(&spec(), SyncMode::Period, KEY, TOKEN))
            })
            .collect();
        let results: Vec<_> = handles
            .into_iter()
            .map(|handle| handle.join().expect("joins"))
            .collect();
        assert_eq!(results.iter().filter(|r| r.is_ok()).count(), 1);
        assert_eq!(rig.launcher.launches.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn a_program_that_cannot_start_leaves_the_app_free() {
        let rig = rig(true);
        assert_eq!(
            rig.controller.start(&spec(), SyncMode::Period, KEY, TOKEN),
            Err(StartError::CannotStart)
        );
        assert!(!rig.controller.status().running);
    }

    #[test]
    fn refuses_a_key_or_token_that_is_not_header_safe() {
        let rig = rig(false);
        for (key, token) in [
            ("short", TOKEN),
            (KEY, "short"),
            ("has a space in the key 0123456789", TOKEN),
            (KEY, "line\nbreak-0123456789abcdef"),
            ("{\"mode\":\"x\"}0123456789abcdef", TOKEN),
        ] {
            assert_eq!(
                rig.controller.start(&spec(), SyncMode::Period, key, token),
                Err(StartError::BadInput)
            );
        }
        assert_eq!(rig.launcher.launches.load(Ordering::SeqCst), 0);
    }

    #[test]
    fn stop_closes_stdin_and_kills_the_program() {
        let rig = rig(false);
        rig.controller
            .start(&spec(), SyncMode::Period, KEY, TOKEN)
            .expect("starts");
        rig.controller.stop();
        let wire = locked(&rig.launcher.wire);
        let wire = wire.as_ref().expect("wire");
        assert!(wire.stdin_closed.load(Ordering::SeqCst));
        assert!(wire.killed.load(Ordering::SeqCst));
    }

    // ----- a harmless real program -----

    struct NullSink(Mutex<Vec<SyncEvent>>);

    impl Sink for NullSink {
        fn emit(&self, event: &SyncEvent) {
            locked(&self.0).push(event.clone());
        }
    }

    // `findstr "^"` copies stdin to stdout and ends when stdin ends. The line
    // that the app sends comes back, and it must not be forwarded: it is not an
    // event. When the program ends without a result, the app reports an error.
    #[cfg(windows)]
    #[test]
    fn a_real_process_that_only_echoes_ends_with_an_error() {
        let findstr =
            PathBuf::from(std::env::var("SystemRoot").unwrap_or_else(|_| r"C:\Windows".into()))
                .join("System32")
                .join("findstr.exe");
        let spec = LaunchSpec {
            program: findstr,
            args: vec![OsString::from("^")],
        };
        let sink = Arc::new(NullSink(Mutex::new(Vec::new())));
        let controller = SyncController::new(
            Box::new(ProcessLauncher),
            Arc::clone(&sink) as Arc<dyn Sink>,
        );
        controller
            .start(&spec, SyncMode::Period, KEY, TOKEN)
            .expect("starts");
        assert!(controller.status().running);
        // Closing stdin ends findstr. This is what the app does at its end.
        controller.stop();
        until(|| !controller.status().running);
        let seen = locked(&sink.0).clone();
        assert_eq!(
            seen,
            vec![SyncEvent::Error {
                code: ErrorCode::Other
            }]
        );
    }
}
