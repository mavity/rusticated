use boa_engine::{
    Context, JsNativeError, JsObject, JsResult, JsString, JsValue, Module, Source,
    js_string,
    job::{GenericJob, Job, JobExecutor, NativeAsyncJob, PromiseJob, TimeoutJob},
    module::{ModuleLoader, Referrer, SyntheticModuleInitializer},
};
use std::cell::RefCell;
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::mem;
use std::path::Path;
use std::rc::Rc;

use crate::fs_ops;

/// Mohabbat-safe JobExecutor: drains promise/generic/timeout jobs and awaits
/// `NativeAsyncJob` futures (such as async ESM module loads) without ever
/// calling `future::yield_now()` (which stalls in Mohabbat's no-op waker).
#[derive(Default)]
pub struct MohabbatJobExecutor {
    async_jobs: RefCell<VecDeque<NativeAsyncJob>>,
    promise_jobs: RefCell<VecDeque<PromiseJob>>,
    timeout_jobs: RefCell<BTreeMap<boa_engine::context::time::JsInstant, TimeoutJob>>,
    generic_jobs: RefCell<VecDeque<GenericJob>>,
}

impl MohabbatJobExecutor {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn has_pending(&self) -> bool {
        !self.async_jobs.borrow().is_empty()
            || !self.promise_jobs.borrow().is_empty()
            || !self.generic_jobs.borrow().is_empty()
            || !self.timeout_jobs.borrow().is_empty()
    }

    fn drain_sync(&self, context: &mut Context) -> JsResult<bool> {
        let mut progressed = false;
        let now = context.clock().now();
        let mut timeouts = self.timeout_jobs.borrow_mut();
        let keep = timeouts.split_off(&now);
        let due = mem::replace(&mut *timeouts, keep);
        drop(timeouts);
        for job in due.into_values() {
            progressed = true;
            if let Err(err) = job.call(context) {
                return Err(err);
            }
        }
        let promises = mem::take(&mut *self.promise_jobs.borrow_mut());
        for job in promises {
            progressed = true;
            if let Err(err) = job.call(context) {
                return Err(err);
            }
        }
        let generics = mem::take(&mut *self.generic_jobs.borrow_mut());
        for job in generics {
            progressed = true;
            if let Err(err) = job.call(context) {
                return Err(err);
            }
        }
        if progressed {
            context.clear_kept_objects();
        }
        Ok(progressed)
    }
}

impl JobExecutor for MohabbatJobExecutor {
    fn enqueue_job(self: Rc<Self>, job: Job, context: &mut Context) {
        match job {
            Job::PromiseJob(p) => self.promise_jobs.borrow_mut().push_back(p),
            Job::AsyncJob(a) => self.async_jobs.borrow_mut().push_back(a),
            Job::TimeoutJob(t) => {
                let now = context.clock().now();
                self.timeout_jobs.borrow_mut().insert(now + t.timeout(), t);
            }
            Job::GenericJob(g) => self.generic_jobs.borrow_mut().push_back(g),
            _ => {}
        }
    }

    fn run_jobs(self: Rc<Self>, context: &mut Context) -> JsResult<()> {
        while self.drain_sync(context)? {}
        Ok(())
    }

    async fn run_jobs_async(self: Rc<Self>, context: &RefCell<&mut Context>) -> JsResult<()>
    where
        Self: Sized,
    {
        loop {
            let progressed = self.drain_sync(&mut context.borrow_mut())?;
            if progressed {
                continue;
            }
            let next_async = self.async_jobs.borrow_mut().pop_front();
            if let Some(job) = next_async {
                job.call(context).await?;
                continue;
            }
            break;
        }
        Ok(())
    }
}

/// Async ECMAScript ModuleLoader backed purely by Mohabbat's async filesystem.
#[derive(Default)]
pub struct MohabbatModuleLoader {
    cache: RefCell<HashMap<String, Module>>,
}

impl MohabbatModuleLoader {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn insert(&self, key: String, module: Module) {
        self.cache.borrow_mut().insert(key, module);
    }
}

fn path_to_file_url(path: &str) -> String {
    let norm = path.replace('\\', "/");
    if norm.starts_with('/') {
        format!("file://{norm}")
    } else {
        format!("file:///{norm}")
    }
}

fn is_abs_path(p: &str) -> bool {
    p.starts_with('/')
        || p.starts_with('\\')
        || (p.len() >= 3
            && p.as_bytes()[0].is_ascii_alphabetic()
            && p.as_bytes()[1] == b':'
            && (p.as_bytes()[2] == b'\\' || p.as_bytes()[2] == b'/'))
}

fn dir_of(p: &str) -> String {
    let norm = p.replace('\\', "/");
    match norm.rfind('/') {
        Some(0) => "/".to_string(),
        Some(pos) => norm[..pos].to_string(),
        None => ".".to_string(),
    }
}

fn join_path(base: &str, rel: &str) -> String {
    if is_abs_path(rel) {
        return normalize_path(rel);
    }
    let combined = if base.ends_with('/') || base.ends_with('\\') {
        format!("{base}{rel}")
    } else {
        format!("{base}/{rel}")
    };
    normalize_path(&combined)
}

fn normalize_path(p: &str) -> String {
    let s = p.replace('\\', "/");
    let (prefix, body) = if s.len() >= 2 && s.as_bytes()[0].is_ascii_alphabetic() && s.as_bytes()[1] == b':' {
        (&s[..2], s[2..].trim_start_matches('/'))
    } else if s.starts_with('/') {
        ("/", &s[1..])
    } else {
        ("", s.as_str())
    };
    let mut parts: Vec<&str> = Vec::new();
    for seg in body.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." {
            if !parts.is_empty() && *parts.last().unwrap() != ".." {
                parts.pop();
            } else if prefix.is_empty() {
                parts.push("..");
            }
        } else {
            parts.push(seg);
        }
    }
    if prefix == "/" {
        format!("/{}", parts.join("/"))
    } else if !prefix.is_empty() {
        format!("{prefix}/{}", parts.join("/"))
    } else if parts.is_empty() {
        ".".to_string()
    } else {
        parts.join("/")
    }
}

async fn resolve_file_async(base: &str) -> Option<String> {
    for suffix in ["", ".mjs", ".js", ".cjs", ".json"] {
        let cand = format!("{base}{suffix}");
        if fs_ops::is_file(&cand).await {
            return Some(cand);
        }
    }
    for idx in ["index.mjs", "index.js", "index.cjs", "index.json"] {
        let cand = join_path(base, idx);
        if fs_ops::is_file(&cand).await {
            return Some(cand);
        }
    }
    None
}

async fn is_esm_path_async(abs_path: &str) -> bool {
    if abs_path.ends_with(".mjs") {
        return true;
    }
    if abs_path.ends_with(".cjs") || abs_path.ends_with(".json") {
        return false;
    }
    let mut dir = dir_of(abs_path);
    loop {
        let pkg_path = join_path(&dir, "package.json");
        if let Ok(bytes) = fs_ops::read_file_bytes(pkg_path).await {
            if let Ok(text) = core::str::from_utf8(&bytes) {
                if text.contains("\"type\"") && text.contains("\"module\"") {
                    return true;
                }
                return false;
            }
        }
        let parent = dir_of(&dir);
        if parent == dir {
            break;
        }
        dir = parent;
    }
    false
}

/// Ask JS helper `__mohabbatMatchPkgExports(pkgJsonStr, subpath)` (pure JS, zero I/O!)
/// to resolve conditional `exports` from a `package.json` string we already read asynchronously.
fn match_pkg_exports_js(pkg_json: &str, subpath: &str, ctx: &mut Context) -> Option<String> {
    let f = ctx
        .global_object()
        .get(js_string!("__mohabbatMatchPkgExports"), ctx)
        .ok()?
        .as_callable()?;
    let res = f
        .call(
            &JsValue::undefined(),
            &[
                JsValue::from(js_string!(pkg_json)),
                JsValue::from(js_string!(subpath)),
            ],
            ctx,
        )
        .ok()?;
    if res.is_null_or_undefined() {
        return None;
    }
    res.to_string(ctx).ok().map(|s| s.to_std_string_escaped())
}

fn is_builtin_js(spec: &str, ctx: &mut Context) -> Option<String> {
    let bare = spec.strip_prefix("node:").unwrap_or(spec);
    let req = ctx.global_object().get(js_string!("require"), ctx).ok()?;
    let m = req
        .as_callable()?
        .call(&JsValue::undefined(), &[JsValue::from(js_string!("node:module"))], ctx)
        .ok()?;
    let is_b = m.as_object()?.get(js_string!("isBuiltin"), ctx).ok()?.as_callable()?;
    let hit = is_b
        .call(&m, &[JsValue::from(js_string!(bare))], ctx)
        .ok()?
        .to_boolean();
    if hit {
        Some(format!("node:{bare}"))
    } else {
        None
    }
}

fn make_synthetic_from_value(mod_val: JsValue, ctx: &mut Context) -> JsResult<Module> {
    let mut export_names: Vec<JsString> = vec![js_string!("default")];
    let mut named_entries: Vec<(JsString, JsValue)> = Vec::new();
    if let Some(obj) = mod_val.as_object() {
        if let Ok(keys) = obj.own_property_keys(ctx) {
            for k in keys {
                if let boa_engine::property::PropertyKey::String(s) = k {
                    if s == js_string!("default") || s == js_string!("__esModule") {
                        continue;
                    }
                    if let Ok(v) = obj.get(s.clone(), ctx) {
                        export_names.push(s.clone());
                        named_entries.push((s, v));
                    }
                }
            }
        }
    }

    let init = SyntheticModuleInitializer::from_copy_closure_with_captures(
        |module, captures, _ctx| {
            let (def, entries) = captures;
            module.set_export(&js_string!("default"), def.clone())?;
            for (k, v) in entries.iter() {
                module.set_export(k, v.clone())?;
            }
            Ok(())
        },
        (mod_val, named_entries),
    );
    Ok(Module::synthetic(&export_names, init, None, None, ctx))
}

impl ModuleLoader for MohabbatModuleLoader {
    async fn load_imported_module(
        self: Rc<Self>,
        referrer: Referrer,
        specifier: JsString,
        context: &RefCell<&mut Context>,
    ) -> JsResult<Module> {
        let spec = specifier.to_std_string_escaped();

        // 1. Builtin module check (pure JS, zero I/O)
        let builtin_id = {
            let mut ctx = context.borrow_mut();
            is_builtin_js(&spec, &mut ctx)
        };
        if let Some(id) = builtin_id {
            let key = format!("builtin:{id}");
            if let Some(cached) = self.cache.borrow().get(&key).cloned() {
                return Ok(cached);
            }
            let mut ctx = context.borrow_mut();
            let req_fn = ctx
                .global_object()
                .get(js_string!("require"), &mut ctx)?
                .as_callable()
                .ok_or_else(|| JsNativeError::error().with_message("require missing"))?;
            let val = req_fn.call(
                &JsValue::undefined(),
                &[JsValue::from(js_string!(id.as_str()))],
                &mut ctx,
            )?;
            let module = make_synthetic_from_value(val, &mut ctx)?;
            self.cache.borrow_mut().insert(key, module.clone());
            return Ok(module);
        }

        let from_dir = referrer
            .path()
            .map(|p| dir_of(p.as_str()))
            .unwrap_or_else(|| {
                std::env::current_dir()
                    .map(|p| p.as_str().to_string())
                    .unwrap_or_else(|_| ".".to_string())
            });

        // 2. Resolve file path asynchronously (file://, relative/abs, or node_modules)
        let resolved_path: Option<String> = if let Some(rest) = spec.strip_prefix("file://") {
            let p = if rest.len() >= 3
                && rest.starts_with('/')
                && rest.as_bytes()[1].is_ascii_alphabetic()
                && rest.as_bytes()[2] == b':'
            {
                &rest[1..]
            } else {
                rest
            };
            resolve_file_async(p).await
        } else if spec.starts_with("./") || spec.starts_with("../") || is_abs_path(&spec) {
            let cand = join_path(&from_dir, &spec);
            resolve_file_async(&cand).await
        } else {
            // node_modules traversal with package.json "exports"
            let parts: Vec<&str> = spec.split('/').collect();
            let pkg_name = if spec.starts_with('@') && parts.len() >= 2 {
                format!("{}/{}", parts[0], parts[1])
            } else {
                parts[0].to_string()
            };
            let rest = &spec[pkg_name.len()..];
            let subpath = if rest.is_empty() {
                ".".to_string()
            } else {
                format!(".{rest}")
            };
            let mut dir = from_dir.clone();
            let mut found = None;
            loop {
                let pkg_dir = join_path(&dir, &format!("node_modules/{pkg_name}"));
                let pkg_json_path = join_path(&pkg_dir, "package.json");
                if let Ok(bytes) = fs_ops::read_file_bytes(pkg_json_path).await {
                    if let Ok(text) = core::str::from_utf8(&bytes) {
                        let rel = {
                            let mut ctx = context.borrow_mut();
                            match_pkg_exports_js(text, &subpath, &mut ctx)
                        };
                        if let Some(rel_target) = rel {
                            let target = join_path(&pkg_dir, &rel_target);
                            if fs_ops::is_file(&target).await {
                                found = Some(target);
                                break;
                            }
                        }
                    }
                }
                let direct = join_path(&dir, &format!("node_modules/{spec}"));
                if let Some(hit) = resolve_file_async(&direct).await {
                    found = Some(hit);
                    break;
                }
                let parent = dir_of(&dir);
                if parent == dir {
                    break;
                }
                dir = parent;
            }
            found
        };

        let filename = resolved_path.ok_or_else(|| {
            JsNativeError::error()
                .with_message(format!("Cannot find module '{spec}' from '{from_dir}'"))
        })?;

        if let Some(cached) = self.cache.borrow().get(&filename).cloned() {
            return Ok(cached);
        }

        // 3. Read file asynchronously via Mohabbat Overlapped I/O
        let bytes = fs_ops::read_file_bytes(filename.clone())
            .await
            .map_err(|e| {
                let mut ctx = context.borrow_mut();
                e.to_js_error(&mut ctx)
            })?;

        let source_bytes = if bytes.starts_with(b"#!") {
            match bytes.iter().position(|&b| b == b'\n') {
                Some(pos) => &bytes[pos..],
                None => &[],
            }
        } else {
            bytes.as_slice()
        };

        // 4. JSON or CJS interop (evaluated from already-read source, ZERO sync I/O!)
        if filename.ends_with(".json") {
            let text = String::from_utf8_lossy(source_bytes).into_owned();
            let mut ctx = context.borrow_mut();
            let parse_fn = ctx
                .global_object()
                .get(js_string!("JSON"), &mut ctx)?
                .as_object()
                .ok_or_else(|| JsNativeError::error().with_message("JSON missing"))?
                .get(js_string!("parse"), &mut ctx)?
                .as_callable()
                .ok_or_else(|| JsNativeError::error().with_message("JSON.parse missing"))?;
            let val = parse_fn.call(
                &JsValue::undefined(),
                &[JsValue::from(js_string!(text.as_str()))],
                &mut ctx,
            )?;
            let module = make_synthetic_from_value(val, &mut ctx)?;
            self.cache.borrow_mut().insert(filename, module.clone());
            return Ok(module);
        }

        if !is_esm_path_async(&filename).await {
            let text = String::from_utf8_lossy(source_bytes).into_owned();
            let mut ctx = context.borrow_mut();
            let eval_cjs = ctx
                .global_object()
                .get(js_string!("__mohabbatEvalCjsSource"), &mut ctx)?
                .as_callable()
                .ok_or_else(|| {
                    JsNativeError::error().with_message("__mohabbatEvalCjsSource missing")
                })?;
            let val = eval_cjs.call(
                &JsValue::undefined(),
                &[
                    JsValue::from(js_string!(filename.as_str())),
                    JsValue::from(js_string!(text.as_str())),
                ],
                &mut ctx,
            )?;
            let module = make_synthetic_from_value(val, &mut ctx)?;
            self.cache.borrow_mut().insert(filename, module.clone());
            return Ok(module);
        }

        let mut ctx = context.borrow_mut();
        let src = Source::from_bytes(source_bytes).with_path(Path::new(&filename));
        let module = Module::parse(src, None, &mut ctx)?;
        self.cache.borrow_mut().insert(filename, module.clone());
        Ok(module)
    }

    fn init_import_meta(
        self: Rc<Self>,
        import_meta: &JsObject,
        module: &Module,
        context: &mut Context,
    ) {
        if let Some(p) = module.path() {
            let full = p.as_str().to_string();
            let url = path_to_file_url(&full);
            let dir = p
                .parent()
                .map(|d| d.as_str().to_string())
                .unwrap_or_default();
            let _ = import_meta.create_data_property_or_throw(
                js_string!("url"),
                JsValue::from(js_string!(url.as_str())),
                context,
            );
            let _ = import_meta.create_data_property_or_throw(
                js_string!("filename"),
                JsValue::from(js_string!(full.as_str())),
                context,
            );
            let _ = import_meta.create_data_property_or_throw(
                js_string!("dirname"),
                JsValue::from(js_string!(dir.as_str())),
                context,
            );
        }
    }
}
