//! In-memory cache for classic scripts. A module would change top-level bindings.
use rquickjs::{qjs, Ctx, Error, Result};
use std::sync::OnceLock;

#[derive(Default)]
pub(super) struct Script(OnceLock<Vec<u8>>);

impl Script {
    pub(super) fn run(&self, ctx: &Ctx<'_>, source: &str) -> Result<()> {
        let raw = ctx.as_raw().as_ptr();
        // SAFETY: all calls are inside the current context lock. Only bytecode
        // generated here by this binary is read. No disk or plugin-provided bytes.
        unsafe {
            qjs::JS_UpdateStackTop(qjs::JS_GetRuntime(raw));
            let compiled = match self.0.get() {
                Some(bytes) => qjs::JS_ReadObject(
                    raw, bytes.as_ptr(), bytes.len() as _, qjs::JS_READ_OBJ_BYTECODE as _,
                ),
                None => {
                    let text = std::ffi::CString::new(source)?;
                    let flags = qjs::JS_EVAL_TYPE_GLOBAL | qjs::JS_EVAL_FLAG_STRICT
                        | qjs::JS_EVAL_FLAG_COMPILE_ONLY;
                    let value = qjs::JS_Eval(raw, text.as_ptr(), source.len() as _, c"eval_script".as_ptr(), flags as _);
                    if qjs::JS_IsException(value) { return Err(Error::Exception); }
                    let mut len = 0;
                    let buf = qjs::JS_WriteObject(raw, &mut len, value, qjs::JS_WRITE_OBJ_BYTECODE as _);
                    if buf.is_null() {
                        qjs::JS_FreeValue(raw, value);
                        return Err(Error::Exception);
                    }
                    let bytes = std::slice::from_raw_parts(buf, len as usize).to_vec();
                    qjs::js_free(raw, buf.cast());
                    // Simultaneous first calls compile independently in their own runtimes.
                    let _ = self.0.set(bytes);
                    value
                }
            };
            if qjs::JS_IsException(compiled) { return Err(Error::Exception); }
            // EvalFunction takes ownership even on failure. Release only its result.
            let value = qjs::JS_EvalFunction(raw, compiled);
            if qjs::JS_IsException(value) { return Err(Error::Exception); }
            qjs::JS_FreeValue(raw, value);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::super::*;

    #[tokio::test]
    async fn warm_calls_keep_globals_isolated_and_use_current_disk_state() {
        let path = std::env::temp_dir().join(format!("script-reuse-{}", std::process::id()));
        std::fs::create_dir(&path).unwrap();
        let src = r#"/** @id warm @name Warm */
            let count = 0;
            globalThis.plugin = { search() {
                return { items: [], page: ++count, total: Number(host.config.getNumber('n',0)) + Number(host.store.get('m')) };
            }};"#;
        let p = JsPluginProvider::from_source(src).unwrap().with_data_dir(path.clone());
        let mut address = None;
        for i in 1..=20 {
            config_write(&path, "warm", "n", serde_json::json!(i)).unwrap();
            store_write(&path, "warm", "m", Some((i*2).to_string())).unwrap();
            let page = p.search("", 1).await.unwrap();
            assert_eq!((page.page, page.total), (1, Some(i*3)));
            let current = p.script.0.get().unwrap().as_ptr() as usize;
            assert_eq!(*address.get_or_insert(current),current);
        }
        let replacement = JsPluginProvider::from_source(&src.replace("++count", "9")).unwrap().with_data_dir(path.clone());
        assert_eq!(replacement.search("", 1).await.unwrap().page, 9);
        std::fs::remove_dir_all(path).unwrap();
    }

    #[tokio::test]
    async fn stalled_promise_is_bounded_and_does_not_poison_next_call() {
        let p = JsPluginProvider::from_source("/** @id pending @name Pending */ globalThis.plugin={}").unwrap();
        let error = p.call_js_budget("new Promise(()=>{})", 100).await.unwrap_err();
        assert!(error.message.contains("超时"));
        assert_eq!(p.call_js("1+1").await.unwrap(), "2");
    }

    #[test]
    fn compare_compilation_and_cached_evaluation() {
        let text = (0..400).map(|i| format!("function f{i}(n){{ return n + {i}; }}\n")).collect::<String>();
        let rt = rquickjs::Runtime::new().unwrap();
        let cached = super::Script::default();
        for warm in [false, true] {
            let start = std::time::Instant::now();
            for _ in 0..50 {
                rquickjs::Context::full(&rt).unwrap().with(|ctx| {
                    if warm { cached.run(&ctx, &text).unwrap() } else { ctx.eval::<(),_>(text.as_str()).unwrap() }
                    assert_eq!(ctx.eval::<i32,_>("f399(1)").unwrap(),400);
                });
            }
            eprintln!("classic script cached={warm} 50 contexts: {:?}", start.elapsed());
        }
    }
}
