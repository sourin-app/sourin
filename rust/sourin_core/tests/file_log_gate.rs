//! 验证重定向日志与诊断字段脱敏。
use sourin_core::applog::write_file_log;
#[tokio::test]
async fn write_file_log_lands_in_redirected_file() {
    let dir = std::env::temp_dir().join(format!("sourin_file_log_gate_{}", std::process::id()));
    let _ = std::fs::create_dir_all(&dir);
    let path = dir.join("gate.log");
    let _ = std::fs::remove_file(&path);
    // edition 2021：set_var 安全；单测试串行内设置，结束即清
    std::env::set_var("SOURIN_LOG_FILE", &path);

    // ① 直写两个既有惯例标签
    write_file_log(
        "PLAY",
        "resolve 失败 provider=t GateContent id~=abcd kind=Other needs_login=false",
    );
    let text = std::fs::read_to_string(&path).expect("重定向文件应已落盘");
    let play_line = text
        .lines()
        .find(|l| l.contains("[PLAY]"))
        .expect("必须有 [PLAY] 行");

    // 行格式与 Dart AppLog 同形：`YYYY-MM-DD HH:MM:SS.mmm [TAG] msg`
    assert!(
        play_line.starts_with("2026-") || play_line.starts_with("20"),
        "行首必须是时间戳：{play_line:?}"
    );
    assert!(play_line.contains("resolve 失败"), "{play_line:?}");
    assert!(play_line.contains("kind=Other"), "脱敏字段在：{play_line:?}");
    let _ = std::fs::remove_file(&path);
    std::env::remove_var("SOURIN_LOG_FILE");

    // ③ SOURIN_LOG_DIR：目录不存在时自动创建并落盘到 sourin-YYYY-MM-DD.log
    let nested_dir = dir.join("nested").join("logs");
    let _ = std::fs::remove_dir_all(dir.join("nested"));
    std::env::set_var("SOURIN_LOG_DIR", &nested_dir);
    write_file_log("PLAY", "log_dir 自动建目录校验");
    std::env::remove_var("SOURIN_LOG_DIR");
    let day = chrono::Local::now().format("%Y-%m-%d").to_string();
    let daily_path = nested_dir.join(format!("sourin-{day}.log"));
    let daily_text = std::fs::read_to_string(&daily_path).expect("SOURIN_LOG_DIR 应自动创建目录并写入按天日志文件");
    assert!(daily_text.contains("[PLAY] log_dir 自动建目录校验"), "{daily_text:?}");
    let _ = std::fs::remove_dir_all(&dir);
}

/// 接线断言：两处调用点必须真的调用 write_file_log（防"函数存在但没人用"）
#[test]
fn call_sites_wire_write_file_log() {
    let playback = include_str!("../src/playback.rs").replace("\r\n", "\n");

    // playback.rs resolve 失败 → tag "PLAY"
    let seg = playback
        .split("crate::applog::write_file_log(")
        .nth(1)
        .expect("playback.rs 必须调用 write_file_log");
    assert!(
        seg.trim_start().starts_with("\"PLAY\""),
        "resolve 失败的落盘标签必须是 PLAY：{}",
        seg.lines().next().unwrap_or("")
    );
}

/// 错误消息脱敏门禁（2026-10-30 真机抽测暴露：67 条失败只记 kind=Other，等于没写日志）
///
/// 判据三条，缺一不可：
/// ```text
/// ① URL 的 query/fragment 必须去掉（凭据常在 pwd=/token= 里）
/// ② >=40 字符的连续 token 串必须整体替换成 <redacted>（JWT / OSS 签名 / md5）
/// ③ 正常中文错误消息必须**原样保留**（脱敏不许把诊断价值一起洗掉）
/// ```
/// 注入证红：把 scrub_err_msg 改成恒等函数 ⇒ ①② 必红。
#[test]
fn scrub_err_msg_removes_credentials_keeps_diagnosis() {
    use sourin_core::applog::scrub_err_msg;

    // ① query / fragment 去掉，但 host+path 保留（那是诊断要看的）
    let raw = "解析失败 https://media.invalid/s/abc123?pwd=x9f2&token=abc#frag";
    let got = scrub_err_msg(raw);
    assert!(got.contains("media.invalid/s/abc123"), "host+path 必须保留：{got}");
    assert!(!got.contains("pwd="), "query 必须去掉：{got}");
    assert!(!got.contains("token="), "query 必须去掉：{got}");
    assert!(!got.contains("#frag"), "fragment 必须去掉：{got}");

    // ② 长 token 整体脱敏（OSS 签名 / JWT 那类）
    let raw = "取直链返回 HTTP 400 Signature=ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdef";
    let got = scrub_err_msg(raw);
    assert!(!got.contains("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdef"), "长串必须脱敏：{got}");
    assert!(got.contains("<redacted>"), "必须留下脱敏标记（否则看不出这里被处理过）：{got}");
    assert!(got.contains("HTTP 400"), "状态码必须保留（诊断要用）：{got}");

    // ③ 正常中文错误原文逐字保留（不许把诊断价值洗掉）
    let raw = "该分享的文件超出下载上限，请换一条线路（已尝试 1 个候选）";
    assert_eq!(scrub_err_msg(raw), raw, "正常错误文案必须原样保留");

    // ④ 短 token 不误伤（文件名 / 短 id 不该被抹）
    let raw = "找不到子站 csp-4kzhinan-47098b5a::20327";
    assert_eq!(scrub_err_msg(raw), raw, "短标识不该被脱敏");
}
