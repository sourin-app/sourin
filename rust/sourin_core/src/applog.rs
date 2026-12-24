//! 播放与网络诊断按天写入。测试必须使用隔离目录或显式日志文件。

pub(crate) fn in_test_process() -> bool {
    cfg!(test)
        || matches!(std::env::var("FLUTTER_TEST").as_deref(), Ok("true") | Ok("1"))
        || std::env::var("DART_TEST").is_ok()
        || std::env::var("SOURIN_TEST_LOG").is_ok()
}

pub(crate) fn default_data_dir_with(
    appdata: Option<&str>,
    home: Option<&str>,
    is_windows: bool,
) -> Option<std::path::PathBuf> {
    let base = if is_windows {
        appdata
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| home.map(str::trim).filter(|s| !s.is_empty()))
    } else {
        home.map(str::trim).filter(|s| !s.is_empty())
    }?;
    Some(std::path::PathBuf::from(base).join("app.sourin.player"))
}

fn ffi_data_dir() -> Option<std::path::PathBuf> {
    crate::ffi::state().map(|state| state.data_dir.clone())
}

pub(crate) fn default_data_dir() -> Option<std::path::PathBuf> {
    platform_data_dir(std::env::consts::OS, ffi_data_dir)
}

fn platform_data_dir(
    os: &str,
    sandbox_dir: impl FnOnce() -> Option<std::path::PathBuf>,
) -> Option<std::path::PathBuf> {
    match os {
        "ios" | "android" => sandbox_dir(),
        _ => {
            if let Some(dir) = sandbox_dir() {
                return Some(dir);
            }
            let appdata = std::env::var("APPDATA").ok();
            let home = std::env::var("HOME").ok();
            default_data_dir_with(appdata.as_deref(), home.as_deref(), os == "windows")
        }
    }
}

pub(crate) fn resolve_log_file_path_with(
    log_file: Option<&str>,
    log_dir: Option<&str>,
    data_dir: impl FnOnce() -> Option<std::path::PathBuf>,
    is_test_process: bool,
    day: &str,
) -> Option<std::path::PathBuf> {
    if let Some(p) = log_file.map(str::trim).filter(|s| !s.is_empty()) {
        return Some(std::path::PathBuf::from(p));
    }
    if let Some(d) = log_dir.map(str::trim).filter(|s| !s.is_empty()) {
        return Some(std::path::PathBuf::from(d).join(format!("sourin-{day}.log")));
    }
    if is_test_process {
        return None;
    }
    Some(data_dir()?.join("logs").join(format!("sourin-{day}.log")))
}

/// 今天的日志文件路径（SOURIN_LOG_FILE > SOURIN_LOG_DIR > 测试进程早退 > 平台默认 logs 目录）
pub(crate) fn log_file_path() -> Option<std::path::PathBuf> {
    let log_file = std::env::var("SOURIN_LOG_FILE").ok();
    let log_dir = std::env::var("SOURIN_LOG_DIR").ok();
    let day = chrono::Local::now().format("%Y-%m-%d").to_string();
    resolve_log_file_path_with(
        log_file.as_deref(),
        log_dir.as_deref(),
        default_data_dir,
        in_test_process(),
        &day,
    )
}

/// 错误消息脱敏：保留"人能看懂哪里错了"的部分，去掉可能带凭据的 URL query 与长串
///
/// # 为什么要它（2026-10-30 真机抽测暴露）
///
/// `resolve 失败 … kind=Other` 这种日志**等于没写** —— 67 条失败全是 `Other`，
/// 一个原因都看不出来。必须记 `e.message`，但 message 里常带分享页 URL / token：
///
/// ```text
/// 示例：解析失败 https://media.invalid/stream?quality=hd → 解析失败 https://media.invalid/stream
/// ```
///
/// # 规则（保守：宁可少记，不可漏记凭据）
///
/// ```text
/// ① 去掉每个 URL 的 `?query` 与 `#fragment`
/// ② 连续 >=40 字符的 [A-Za-z0-9_\-\.=] 长串 → `<redacted>`
///    （JWT / OSS 签名 / md5 token 都在这个形态里）
/// ③ 总长截到 240 字符（够看清原因，不撑爆日志）
/// ```
pub fn scrub_err_msg(raw: &str) -> String {
    // ① 去 URL query / fragment：逐字符扫，遇到 '?' 或 '#' 且当前在 URL 里就跳过直到空白
    let mut no_query = String::with_capacity(raw.len());
    let mut in_url = false;
    let mut skipping = false;
    for ch in raw.chars() {
        if skipping {
            // query 段一直吃到空白或引号
            if ch.is_whitespace() || ch == '"' || ch == '\'' || ch == ')' {
                skipping = false;
                no_query.push(ch);
            }
            continue;
        }
        if !in_url && ch == ':' {
            // 粗略判断：下一个是 '//' 说明进了 URL（本函数只用于日志，不求精确）
            in_url = true;
        }
        if in_url && (ch == '?' || ch == '#') {
            skipping = true;
            continue;
        }
        if ch.is_whitespace() {
            in_url = false;
        }
        no_query.push(ch);
    }

    // ② 长串脱敏：连续 token 字符 >= 40 视为凭据
    let mut out = String::with_capacity(no_query.len());
    let mut run = String::new();
    let is_tok = |c: char| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.' | '=');
    let flush = |run: &mut String, out: &mut String| {
        if run.chars().count() >= 40 {
            out.push_str("<redacted>");
        } else {
            out.push_str(run);
        }
        run.clear();
    };
    for ch in no_query.chars() {
        if is_tok(ch) {
            run.push(ch);
        } else {
            flush(&mut run, &mut out);
            out.push(ch);
        }
    }
    flush(&mut run, &mut out);

    // ③ 截长
    let trimmed: String = out.chars().take(240).collect();
    if trimmed.chars().count() < out.chars().count() {
        format!("{trimmed}…")
    } else {
        trimmed
    }
}

enum LogWriteCmd {
    Line {
        path: std::path::PathBuf,
        line: String,
    },
    #[cfg(test)]
    Flush(std::sync::mpsc::SyncSender<()>),
}

const LOG_CHANNEL_CAPACITY: usize = 1024;

pub(crate) struct AsyncLogWriter {
    tx: std::sync::mpsc::SyncSender<LogWriteCmd>,
    dropped: std::sync::Arc<std::sync::atomic::AtomicU64>,
}

impl AsyncLogWriter {
    pub(crate) fn with_capacity(capacity: usize) -> Self {
        let (tx, rx) = std::sync::mpsc::sync_channel::<LogWriteCmd>(capacity.max(1));
        let dropped = std::sync::Arc::new(std::sync::atomic::AtomicU64::new(0));
        let _ = std::thread::Builder::new()
            .name("sourin-applog-writer".into())
            .spawn(move || Self::worker_loop(rx));
        Self { tx, dropped }
    }

    fn worker_loop(rx: std::sync::mpsc::Receiver<LogWriteCmd>) {
        use std::io::Write as _;
        let mut batch: Vec<(std::path::PathBuf, String)> = Vec::with_capacity(64);

        let flush_batch = |batch: &mut Vec<(std::path::PathBuf, String)>| {
            // 仅在单批次内复用同路径句柄，批末 flush 并关闭，避免日志删除/轮转后继续写入已解链 inode
            let mut active_path: Option<std::path::PathBuf> = None;
            let mut active_file: Option<std::fs::File> = None;
            for (path, line) in batch.drain(..) {
                if active_path.as_ref() != Some(&path) {
                    if let Some(mut old) = active_file.take() {
                        let _ = old.flush();
                    }
                    if let Some(dir) = path.parent() {
                        let _ = std::fs::create_dir_all(dir);
                    }
                    active_file = std::fs::OpenOptions::new()
                        .create(true)
                        .append(true)
                        .open(&path)
                        .ok();
                    active_path = active_file.as_ref().map(|_| path);
                }
                if let Some(f) = active_file.as_mut() {
                    if f.write_all(line.as_bytes()).is_err() {
                        active_file = None;
                        active_path = None;
                    }
                }
            }
            if let Some(mut f) = active_file.take() {
                let _ = f.flush();
            }
        };

        while let Ok(first) = rx.recv() {
            #[cfg(test)]
            let mut flush_waiters: Vec<std::sync::mpsc::SyncSender<()>> = Vec::new();
            match first {
                LogWriteCmd::Line { path, line } => batch.push((path, line)),
                #[cfg(test)]
                LogWriteCmd::Flush(done) => flush_waiters.push(done),
            }
            while batch.len() < 128 {
                match rx.try_recv() {
                    Ok(LogWriteCmd::Line { path, line }) => batch.push((path, line)),
                    #[cfg(test)]
                    Ok(LogWriteCmd::Flush(done)) => flush_waiters.push(done),
                    Err(_) => break,
                }
            }
            if !batch.is_empty() {
                flush_batch(&mut batch);
            }
            #[cfg(test)]
            for done in flush_waiters {
                let _ = done.send(());
            }
        }
    }

    pub(crate) fn enqueue(&self, path: std::path::PathBuf, line: String) -> bool {
        match self.tx.try_send(LogWriteCmd::Line { path, line }) {
            Ok(()) => true,
            Err(std::sync::mpsc::TrySendError::Full(_))
            | Err(std::sync::mpsc::TrySendError::Disconnected(_)) => {
                self.dropped
                    .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                false
            }
        }
    }

    pub(crate) fn dropped(&self) -> u64 {
        self.dropped.load(std::sync::atomic::Ordering::Relaxed)
    }

    #[cfg(test)]
    pub(crate) fn flush_sync(&self) {
        let (done_tx, done_rx) = std::sync::mpsc::sync_channel(1);
        if self.tx.send(LogWriteCmd::Flush(done_tx)).is_ok() {
            let _ = done_rx.recv_timeout(std::time::Duration::from_secs(2));
        }
    }
}

static GLOBAL_LOG_WRITER: std::sync::OnceLock<AsyncLogWriter> = std::sync::OnceLock::new();

fn global_log_writer() -> &'static AsyncLogWriter {
    GLOBAL_LOG_WRITER.get_or_init(|| AsyncLogWriter::with_capacity(LOG_CHANNEL_CAPACITY))
}

/// 异步非阻塞入队日志行（有界通道，满队即丢弃并累加计数，绝不阻塞 Tokio 运行时）
pub(crate) fn enqueue_log_line(path: std::path::PathBuf, line: String) {
    let _ = global_log_writer().enqueue(path, line);
}

/// 全局日志通道因队列满而丢弃的行数（监控与单测可观测）
pub fn dropped_log_lines() -> u64 {
    GLOBAL_LOG_WRITER.get().map_or(0, AsyncLogWriter::dropped)
}

fn env_override_log_file_path() -> Option<std::path::PathBuf> {
    if let Ok(p) = std::env::var("SOURIN_LOG_FILE") {
        let trimmed = p.trim();
        if !trimmed.is_empty() {
            return Some(std::path::PathBuf::from(trimmed));
        }
    }
    if let Ok(d) = std::env::var("SOURIN_LOG_DIR") {
        let trimmed = d.trim();
        if !trimmed.is_empty() {
            let day = chrono::Local::now().format("%Y-%m-%d").to_string();
            return Some(std::path::PathBuf::from(trimmed).join(format!("sourin-{day}.log")));
        }
    }
    None
}

static CACHED_ENV_DEFAULT_DATA_DIR: std::sync::OnceLock<Option<std::path::PathBuf>> =
    std::sync::OnceLock::new();

fn cached_prod_default_data_dir() -> Option<std::path::PathBuf> {
    match std::env::consts::OS {
        "ios" | "android" => ffi_data_dir(),
        os => {
            if let Some(dir) = ffi_data_dir() {
                return Some(dir);
            }
            CACHED_ENV_DEFAULT_DATA_DIR
                .get_or_init(|| {
                    let appdata = std::env::var("APPDATA").ok();
                    let home = std::env::var("HOME").ok();
                    default_data_dir_with(appdata.as_deref(), home.as_deref(), os == "windows")
                })
                .clone()
        }
    }
}

pub(crate) fn cached_prod_log_file_path() -> Option<std::path::PathBuf> {
    if let Some(overridden) = env_override_log_file_path() {
        return Some(overridden);
    }
    if in_test_process() {
        return None;
    }
    let dir = cached_prod_default_data_dir()?;
    let day = chrono::Local::now().format("%Y-%m-%d").to_string();
    Some(dir.join("logs").join(format!("sourin-{day}.log")))
}

fn write_line_sync(path: &std::path::Path, line: &str) {
    if let Some(dir) = path.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    if let Ok(mut f) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
    {
        use std::io::Write as _;
        let _ = f.write_all(line.as_bytes());
    }
}

/// 往当天日志文件追加一行 `<ts> [<tag>] <msg>`（失败静默）
///
/// 行格式与 Dart `AppLog`（lib/core/app_log.dart:53-60）逐字同形：
/// `2026-10-04 12:34:56.789 [DL] 完成 a.mp4` —— 两侧落同一个文件，格式必须一致。
/// `tag` 用既有惯例的大写标签（PLAY / PAN / streamproxy …），调用方自选。
pub fn write_file_log(tag: &str, msg: &str) {
    // 显式环境变量重定向（单测/集成门禁/专项排查）同步落盘，保证调用返回即可读；
    // 常规生产路径走有界异步通道，避免在 Tokio 运行时每行同步 open/write。
    if let Some(path) = env_override_log_file_path() {
        let line = format!(
            "{} [{tag}] {msg}\n",
            chrono::Local::now().format("%Y-%m-%d %H:%M:%S%.3f"),
        );
        write_line_sync(&path, &line);
        return;
    }
    if in_test_process() {
        return;
    }
    let Some(path) = cached_prod_log_file_path() else {
        return;
    };
    let line = format!(
        "{} [{tag}] {msg}\n",
        chrono::Local::now().format("%Y-%m-%d %H:%M:%S%.3f"),
    );
    enqueue_log_line(path, line);
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    #[test]
    fn resolve_log_file_path_priority_and_cross_platform_defaults() {
        let day = "2026-12-15";
        let windows_dir = || default_data_dir_with(Some(r"C:\AppData"), Some("/Users/demo"), true);
        let unix_dir = || default_data_dir_with(None, Some("/Users/demo"), false);
        // 1. SOURIN_LOG_FILE wins even in test process and when SOURIN_LOG_DIR is set.
        assert_eq!(
            resolve_log_file_path_with(
                Some("/tmp/custom.log"),
                Some("/tmp/logdir"),
                unix_dir,
                true,
                day,
            ),
            Some(PathBuf::from("/tmp/custom.log"))
        );
        // 2. SOURIN_LOG_DIR wins over default data dir and test guard.
        assert_eq!(
            resolve_log_file_path_with(
                Some("   "),
                Some("/tmp/logdir"),
                unix_dir,
                true,
                day,
            ),
            Some(PathBuf::from("/tmp/logdir").join("sourin-2026-12-15.log"))
        );
        // 3. Test process returns None when neither SOURIN_LOG_FILE nor SOURIN_LOG_DIR is set.
        assert_eq!(
            resolve_log_file_path_with(None, None, unix_dir, true, day),
            None
        );
        // 4. macOS/Linux uses $HOME/app.sourin.player/logs/sourin-YYYY-MM-DD.log even without APPDATA.
        assert_eq!(
            resolve_log_file_path_with(None, None, unix_dir, false, day),
            Some(PathBuf::from("/Users/demo").join("app.sourin.player").join("logs").join("sourin-2026-12-15.log"))
        );
        // 5. Windows uses %APPDATA%/app.sourin.player/logs/sourin-YYYY-MM-DD.log.
        assert_eq!(
            resolve_log_file_path_with(None, None, windows_dir, false, day),
            Some(PathBuf::from("C:\\AppData").join("app.sourin.player").join("logs").join("sourin-2026-12-15.log"))
        );
        // 6. Missing HOME on non-Windows returns None cleanly.
        assert_eq!(
            resolve_log_file_path_with(None, None, || default_data_dir_with(Some(r"C:\AppData"), None, false), false, day),
            None
        );
    }

    #[test]
    fn sandbox_logs_follow_application_support_directory() {
        let day = "2026-12-16";
        for (os, dir) in [
            ("ios", "container/Library/Application Support"),
            ("android", "/data/user/0/app.sourin.sourin_spike/files"),
        ] {
            assert_eq!(platform_data_dir(os, || None), None);
            let support = PathBuf::from(dir);
            let data_dir = || platform_data_dir(os, || Some(support.clone()));
            assert_eq!(data_dir().unwrap().join("exports"), support.join("exports"));
            assert_eq!(
                resolve_log_file_path_with(None, None, data_dir, false, day),
                Some(support.join("logs").join("sourin-2026-12-16.log"))
            );
        }
    }

    #[test]
    fn desktop_logs_prefer_active_ffi_data_dir_when_started() {
        let day = "2026-12-22";
        let active = PathBuf::from("/tmp/isolated-data-root/app.sourin.player");
        for os in ["macos", "linux", "windows"] {
            let data_dir = || platform_data_dir(os, || Some(active.clone()));
            assert_eq!(
                resolve_log_file_path_with(None, None, data_dir, false, day),
                Some(active.join("logs").join("sourin-2026-12-22.log"))
            );
        }
    }

    #[test]
    fn async_log_writer_batches_writes_and_counts_drops_when_full() {
        let dir = std::env::temp_dir().join(format!(
            "sourin-applog-async-{}-{}",
            std::process::id(),
            chrono::Utc::now().timestamp_nanos_opt().unwrap_or(0)
        ));
        let path = dir.join("nested").join("batch.log");

        // 1) 正常批量异步落盘
        let writer = AsyncLogWriter::with_capacity(64);
        for i in 0..20 {
            assert!(writer.enqueue(path.clone(), format!("line-{i}\n")));
        }
        writer.flush_sync();
        let body = std::fs::read_to_string(&path).expect("log file flushed");
        assert_eq!(body.lines().count(), 20);
        assert!(body.contains("line-0"));
        assert!(body.contains("line-19"));
        assert_eq!(writer.dropped(), 0);

        // 2) 容量极小的通道突发洪峰：绝不阻塞，且真实记录丢弃计数
        let (tx, _rx_parked) = std::sync::mpsc::sync_channel::<LogWriteCmd>(2);
        let bounded = AsyncLogWriter {
            tx,
            dropped: std::sync::Arc::new(std::sync::atomic::AtomicU64::new(0)),
        };
        assert!(bounded.enqueue(path.clone(), "a\n".into()));
        assert!(bounded.enqueue(path.clone(), "b\n".into()));
        assert!(!bounded.enqueue(path.clone(), "c\n".into()));
        assert!(!bounded.enqueue(path.clone(), "d\n".into()));
        assert_eq!(bounded.dropped(), 2);

        let _ = std::fs::remove_dir_all(&dir);
    }
}
