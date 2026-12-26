package mohabbat

import (
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
)

const (
	boaUpstreamRepo   = "https://github.com/boa-dev/boa.git"
	boaUpstreamTag    = "v0.21.1"
	boaOverlayVersion = "v0.21.1-rusticated-2"
)

var boaOverlayMu sync.Mutex

type boaPatch struct {
	file string
	old  string
	new  string
}

func boaOverlayPatches() []boaPatch {
	return []boaPatch{
		// Root Cargo.toml: disable default std features on crates built for wasm32-rusticated.
		{
			file: "Cargo.toml",
			old: `num-bigint = "0.4.6"
num-traits = "0.2.19"`,
			new: `num-bigint = { version = "0.4.6", default-features = false }
num-traits = { version = "0.2.19", default-features = false, features = ["libm", "i128"] }`,
		},
		{
			file: "Cargo.toml",
			old: `serde_json = "1.0.145"
serde = "1.0.219"
static_assertions = "1.1.0"
textwrap = "0.16.2"
thin-vec = "0.2.14"
time = { version = "0.3.44", default-features = false, features = [
    "local-offset",
    "large-dates",
    "parsing",
    "formatting",
    "macros",
] }`,
			new: `serde_json = { version = "1.0.145", default-features = false, features = ["alloc"] }
serde = { version = "1.0.219", default-features = false, features = ["alloc"] }
static_assertions = "1.1.0"
textwrap = "0.16.2"
thin-vec = { version = "0.2.14", default-features = false }
time = { version = "0.3.44", default-features = false, features = [
    "alloc",
    "large-dates",
    "parsing",
    "macros",
] }`,
		},
		{
			file: "Cargo.toml",
			old: `rand = "0.9.2"
num-integer = "0.1.46"`,
			new: `rand = { version = "0.9.2", default-features = false, features = ["small_rng", "std_rng"] }
num-integer = { version = "0.1.46", default-features = false, features = ["i128"] }`,
		},
		{
			file: "Cargo.toml",
			old: `arrayvec = "0.7.6"`,
			new: `arrayvec = { version = "0.7.6", default-features = false }`,
		},
		{
			file: "Cargo.toml",
			old: `futures-lite = "2.6.1"`,
			new: `futures-lite = { version = "2.6.1", default-features = false, features = ["alloc"] }`,
		},
		{
			file: "Cargo.toml",
			old: `futures-concurrency = "7.6.3"`,
			new: `futures-concurrency = { version = "7.6.3", default-features = false, features = ["alloc"] }`,
		},
		{
			file: "Cargo.toml",
			old: `futures-channel = "0.3.31"
aligned-vec = "0.6.4"`,
			new: `futures-channel = { version = "0.3.31", default-features = false, features = ["alloc", "sink"] }
aligned-vec = { version = "0.6.4", default-features = false }`,
		},

		// core/engine/Cargo.toml: drop dashmap and cdylib crate-type.
		{
			file: "core/engine/Cargo.toml",
			old:  "dashmap.workspace = true\n",
			new:  "",
		},
		{
			file: "core/engine/Cargo.toml",
			old:  `crate-type = ["cdylib", "lib"]`,
			new:  `crate-type = ["lib"]`,
		},

		// core/engine/src/builtins/atomics/futex.rs: non-blocking Condvar stub & non-poisoning Mutex::lock().
		{
			file: "core/engine/src/builtins/atomics/futex.rs",
			old:  "use std::sync::{Condvar, Mutex, MutexGuard};",
			new: `use std::sync::{Mutex, MutexGuard};

#[derive(Debug)]
struct Condvar;

impl Condvar {
    const fn new() -> Self {
        Self
    }

    fn notify_one(&self) {}

    fn wait<'a, T>(&self, _guard: MutexGuard<'a, T>) -> Result<MutexGuard<'a, T>, ()> {
        Err(())
    }

    fn wait_timeout<'a, T>(
        &self,
        _guard: MutexGuard<'a, T>,
        _dur: Duration,
    ) -> Result<(MutexGuard<'a, T>, ()), ()> {
        Err(())
    }
}`,
		},
		{
			file: "core/engine/src/builtins/atomics/futex.rs",
			old: `        CRITICAL_SECTION.lock().map_err(|_| {
            JsNativeError::typ()
                .with_message("failed to synchronize with the agent cluster")
                .into()
        })`,
			new: `        Ok(CRITICAL_SECTION.lock())`,
		},

		// core/engine/src/builtins/math/mod.rs: Math.random via rusticated get_random.
		{
			file: "core/engine/src/builtins/math/mod.rs",
			old:  "        Ok(rand::random::<f64>().into())",
			new: `        #[cfg(target_family = "wasm")]
        let bits = {
            let mut b = [0u8; 8];
            // SAFETY: ` + "`b`" + ` is a valid writable 8-byte buffer.
            unsafe {
                std::abi::imports::get_random(b.as_mut_ptr(), 8);
            }
            u64::from_le_bytes(b)
        };
        #[cfg(not(target_family = "wasm"))]
        let bits = std::time::now_ns();
        let val = ((bits >> 11) as f64) * (1.0 / ((1u64 << 53) as f64));
        Ok(val.into())`,
		},

		// core/engine/src/builtins/symbol/mod.rs: replace DashMap with Mutex<HashMap>.
		{
			file: "core/engine/src/builtins/symbol/mod.rs",
			old: `use dashmap::DashMap;
use rustc_hash::FxHasher;`,
			new: `use rustc_hash::FxHasher;
use std::collections::HashMap;
use std::sync::Mutex;`,
		},
		{
			file: "core/engine/src/builtins/symbol/mod.rs",
			old: `type FxDashMap<K, V> = DashMap<K, V, BuildHasherDefault<FxHasher>>;

// We previously used ` + "`JsString`" + ` instead of ` + "`Box<[u16]>`" + ` for this, but since the glocal symbol
// registry needed to be global, we had to either make ` + "`JsString`" + ` thread-safe or directly store
// its info into the registry. ` + "`JsSymbol`" + ` is already a pretty niche feature of JS, and we expect only
// advanced users to utilize it. On the other hand, almost every JS programmer uses ` + "`JsString`" + `s, and
// the first option would impact performance for all ` + "`JsString`" + `s in general. For those reasons, we
// opted for the second option, but we should try to optimize this in the future.
struct GlobalSymbolRegistry {
    keys: FxDashMap<Box<[u16]>, JsSymbol>,
    symbols: FxDashMap<JsSymbol, Box<[u16]>>,
}

impl GlobalSymbolRegistry {
    fn new() -> Self {
        Self {
            keys: FxDashMap::default(),
            symbols: FxDashMap::default(),
        }
    }

    fn get_or_create_symbol(&self, key: &JsString) -> JsResult<JsSymbol> {
        let slice = key.iter().collect::<Vec<_>>();
        if let Some(symbol) = self.keys.get(&slice[..]) {
            return Ok(symbol.clone());
        }

        let symbol = JsSymbol::new(Some(key.clone())).ok_or_else(|| {
            JsNativeError::range()
                .with_message("reached the maximum number of symbols that can be created")
        })?;
        self.keys
            .insert(slice.clone().into_boxed_slice(), symbol.clone());
        self.symbols
            .insert(symbol.clone(), slice.into_boxed_slice());
        Ok(symbol)
    }

    fn get_key(&self, sym: &JsSymbol) -> Option<JsString> {
        if let Some(key) = self.symbols.get(sym) {`,
			new: `type FxMap<K, V> = HashMap<K, V, BuildHasherDefault<FxHasher>>;

struct GlobalSymbolRegistry {
    keys: Mutex<FxMap<Box<[u16]>, JsSymbol>>,
    symbols: Mutex<FxMap<JsSymbol, Box<[u16]>>>,
}

impl GlobalSymbolRegistry {
    fn new() -> Self {
        Self {
            keys: Mutex::new(FxMap::default()),
            symbols: Mutex::new(FxMap::default()),
        }
    }

    fn get_or_create_symbol(&self, key: &JsString) -> JsResult<JsSymbol> {
        let slice = key.iter().collect::<Vec<_>>();
        {
            let keys = self.keys.lock();
            if let Some(symbol) = keys.get(&slice[..]) {
                return Ok(symbol.clone());
            }
        }

        let symbol = JsSymbol::new(Some(key.clone())).ok_or_else(|| {
            JsNativeError::range()
                .with_message("reached the maximum number of symbols that can be created")
        })?;
        self.keys
            .lock()
            .insert(slice.clone().into_boxed_slice(), symbol.clone());
        self.symbols
            .lock()
            .insert(symbol.clone(), slice.into_boxed_slice());
        Ok(symbol)
    }

    fn get_key(&self, sym: &JsSymbol) -> Option<JsString> {
        let symbols = self.symbols.lock();
        if let Some(key) = symbols.get(sym) {`,
		},

		// core/engine/src/context/hooks.rs: use std::time::now_ns() and UTC offset 0.
		{
			file: "core/engine/src/context/hooks.rs",
			old: `    fn utc_now(&self) -> i64 {
        let now = OffsetDateTime::now_utc();
        now.unix_timestamp() * 1000 + i64::from(now.millisecond())
    }

    /// Returns the offset of the local timezone to the ` + "`utc`" + ` timezone in seconds.
    fn local_timezone_offset_seconds(&self, unix_time_seconds: i64) -> i32 {
        OffsetDateTime::from_unix_timestamp(unix_time_seconds)
            .ok()
            .and_then(|t| UtcOffset::local_offset_at(t).ok())
            .map_or(0, UtcOffset::whole_seconds)
    }`,
			new: `    fn utc_now(&self) -> i64 {
        (std::time::now_ns() / 1_000_000) as i64
    }

    /// Returns the offset of the local timezone to the ` + "`utc`" + ` timezone in seconds.
    fn local_timezone_offset_seconds(&self, _unix_time_seconds: i64) -> i32 {
        0
    }`,
		},

		// core/engine/src/job.rs: replace future::block_on with non-blocking Waker::noop poll loop.
		{
			file: "core/engine/src/job.rs",
			old:  "        future::block_on(self.run_jobs_async(&RefCell::new(context)))",
			new: `        // Non-blocking poll for synchronous callers; async callers should await ` + "`run_jobs_async`" + `.
        let waker = std::task::Waker::noop();
        let mut cx = std::task::Context::from_waker(waker);
        let ctx_cell = RefCell::new(context);
        let mut fut = core::pin::pin!(self.run_jobs_async(&ctx_cell));
        loop {
            match fut.as_mut().poll(&mut cx) {
                std::task::Poll::Ready(res) => return res,
                std::task::Poll::Pending => return Ok(()),
            }
        }`,
		},

		// core/engine/src/module/loader/embedded.rs: Source::from_bytes.
		{
			file: "core/engine/src/module/loader/embedded.rs",
			old:  "            let mut bytes: &[u8] = match compress {",
			new:  "            let bytes: &[u8] = match compress {",
		},
		{
			file: "core/engine/src/module/loader/embedded.rs",
			old:  "            let source = Source::from_reader(&mut bytes, Some(Path::new(&path)));",
			new:  "            let source = Source::from_bytes(bytes).with_path(Path::new(&path));",
		},

		// core/engine/src/module/loader/mod.rs: async std::fs::File::open + AsyncRead.
		{
			file: "core/engine/src/module/loader/mod.rs",
			old: `            if c == Component::ParentDir {
                if acc.as_os_str().is_empty() {
                    return Err(JsError::from_opaque(
                        js_string!("path is outside the module root").into(),
                    ));
                }
                acc.pop();
            } else {
                acc.push(c);
            }`,
			new: `            if c == Component::ParentDir {
                if acc.as_str().is_empty() {
                    return Err(JsError::from_opaque(
                        js_string!("path is outside the module root").into(),
                    ));
                }
                if let Some(parent) = acc.parent() {
                    acc = parent.to_path_buf();
                }
            } else {
                acc.push(c.as_str());
            }`,
		},
		{
			file: "core/engine/src/module/loader/mod.rs",
			old: `        let absolute = root.canonicalize().map_err(|e| {
            JsNativeError::typ()
                .with_message(format!("could not set module root ` + "`{}`" + `", root.display()))
                .with_cause(JsError::from_opaque(js_string!(e.to_string()).into()))
        })?;`,
			new: `        let absolute = root.to_path_buf();`,
		},
		{
			file: "core/engine/src/module/loader/mod.rs",
			old: `        let result = (|| {
            let short_path = specifier.to_std_string_escaped();
            let path = resolve_module_specifier(
                Some(&self.root),
                &specifier,
                referrer.path(),
                &mut context.borrow_mut(),
            )?;
            if let Some(module) = self.get(&path) {
                return Ok(module);
            }

            let source = Source::from_filepath(&path).map_err(|err| {
                JsNativeError::typ()
                    .with_message(format!("could not open file ` + "`{short_path}`" + `"))
                    .with_cause(JsError::from_opaque(js_string!(err.to_string()).into()))
            })?;
            let module = Module::parse(source, None, &mut context.borrow_mut()).map_err(|err| {
                JsNativeError::syntax()
                    .with_message(format!("could not parse module ` + "`{short_path}`" + `"))
                    .with_cause(err)
            })?;
            self.insert(path, module.clone());
            Ok(module)
        })();

        async { result }`,
			new: `        let short_path = specifier.to_std_string_escaped();
        let resolved = resolve_module_specifier(
            Some(&self.root),
            &specifier,
            referrer.path(),
            &mut context.borrow_mut(),
        );
        async move {
            let path = resolved?;
            if let Some(module) = self.get(&path) {
                return Ok(module);
            }
            let mut file = std::fs::File::open(&path).await.map_err(|err| {
                JsNativeError::typ()
                    .with_message(format!("could not open file ` + "`{short_path}`" + `"))
                    .with_cause(JsError::from_opaque(js_string!(err.to_string()).into()))
            })?;
            let mut bytes = Vec::new();
            loop {
                use std::io::AsyncRead;
                let (res, buf) = file.read(Vec::with_capacity(4096)).await;
                match res {
                    Ok(0) => break,
                    Ok(n) => bytes.extend_from_slice(&buf[..n]),
                    Err(err) => {
                        return Err(JsNativeError::typ()
                            .with_message(format!("could not read file ` + "`{short_path}`" + `"))
                            .with_cause(JsError::from_opaque(js_string!(err.to_string()).into()))
                            .into());
                    }
                }
            }
            let source = Source::from_bytes(&bytes).with_path(&path);
            let module = Module::parse(source, None, &mut context.borrow_mut()).map_err(|err| {
                JsNativeError::syntax()
                    .with_message(format!("could not parse module ` + "`{short_path}`" + `"))
                    .with_cause(err)
            })?;
            self.insert(path, module.clone());
            Ok(module)
        }`,
		},

		// core/engine/src/vm/mod.rs: suspendable sync I/O inside run_async_with_budget.
		{
			file: "core/engine/src/vm/mod.rs",
			old: `    source_info::{NativeSourceInfo, SourcePath},
};`,
			new: `    source_info::{NativeSourceInfo, SourcePath},
};

/// Continuation executed with ` + "`&mut Context`" + ` after a suspended synchronous I/O future resolves.
pub type SyncIoContinuation = Box<dyn FnOnce(&mut Context) -> JsResult<JsValue>>;

/// Type-erased async I/O future that suspends ` + "`run_async_with_budget`" + `.
pub(crate) struct PendingSyncIo(pub(crate) Pin<Box<dyn Future<Output = SyncIoContinuation>>>);

impl std::fmt::Debug for PendingSyncIo {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("PendingSyncIo(..)")
    }
}`,
		},
		{
			file: "core/engine/src/vm/mod.rs",
			old: `    pub(crate) shadow_stack: ShadowStack,

    #[cfg(feature = "trace")]`,
			new: `    pub(crate) shadow_stack: ShadowStack,

    /// Pending async future registered by a synchronous native binding (e.g. ` + "`fs.readFileSync`" + `).
    pub(crate) pending_sync_io: Option<PendingSyncIo>,

    /// Nesting depth of ` + "`run_async_with_budget`" + ` (must be > 0 to suspend).
    pub(crate) async_run_depth: u32,

    /// Nesting depth of synchronous ` + "`Context::run`" + ` (must be == 0 to suspend).
    pub(crate) sync_run_depth: u32,

    #[cfg(feature = "trace")]`,
		},
		{
			file: "core/engine/src/vm/mod.rs",
			old: `            shadow_stack: ShadowStack::default(),
            #[cfg(feature = "trace")]`,
			new: `            shadow_stack: ShadowStack::default(),
            pending_sync_io: None,
            async_run_depth: 0,
            sync_run_depth: 0,
            #[cfg(feature = "trace")]`,
		},
		{
			file: "core/engine/src/vm/mod.rs",
			old: `    /// Runs the current frame to completion, yielding to the caller each time ` + "`budget`" + `
    /// "clock cycles" have passed.
    #[allow(clippy::future_not_send)]
    pub(crate) async fn run_async_with_budget(&mut self, budget: u32) -> CompletionRecord {`,
			new: `    /// Returns ` + "`true`" + ` if the VM is currently executing inside ` + "`run_async_with_budget`" + `
    /// with no intervening synchronous ` + "`Context::run`" + ` frame on the Rust call stack.
    #[must_use]
    pub fn can_suspend(&self) -> bool {
        self.vm.async_run_depth > 0 && self.vm.sync_run_depth == 0
    }

    /// Suspends the current JS execution on an async I/O future when called from a
    /// synchronous native function (such as ` + "`fs.readFileSync`" + ` or ` + "`require`" + `).
    pub fn suspend_sync_io<F>(&mut self, fut: F) -> JsResult<JsValue>
    where
        F: Future<Output = SyncIoContinuation> + 'static,
    {
        if !self.can_suspend() {
            return Err(JsNativeError::error()
                .with_message("ERR_SYNC_IO_IN_REENTRANT_CALLBACK: synchronous I/O cannot suspend across a re-entrant native callback")
                .into());
        }
        self.vm.pending_sync_io = Some(PendingSyncIo(Box::pin(fut)));
        Ok(JsValue::undefined())
    }

    /// Runs the current frame to completion, yielding to the caller each time ` + "`budget`" + `
    /// "clock cycles" have passed or when a native binding registers ` + "`pending_sync_io`" + `.
    #[allow(clippy::future_not_send)]
    pub(crate) async fn run_async_with_budget(&mut self, budget: u32) -> CompletionRecord {
        self.vm.async_run_depth += 1;
        let res = self.run_async_with_budget_inner(budget).await;
        self.vm.async_run_depth -= 1;
        res
    }

    #[allow(clippy::future_not_send)]
    async fn run_async_with_budget_inner(&mut self, budget: u32) -> CompletionRecord {`,
		},
		{
			file: "core/engine/src/vm/mod.rs",
			old: `                ControlFlow::Break(value) => return value,
            }

            if runtime_budget == 0 {
                runtime_budget = budget;
                yield_now().await;
            }`,
			new: `                ControlFlow::Break(value) => return value,
            }

            if let Some(pending) = self.vm.pending_sync_io.take() {
                // Pop the placeholder ` + "`undefined`" + ` pushed by the suspending native call.
                drop(self.vm.stack.pop());
                let cont = pending.0.await;
                match cont(self) {
                    Ok(val) => self.vm.stack.push(val),
                    Err(err) => {
                        self.vm.pending_exception = Some(err);
                        if let ControlFlow::Break(value) = self.handle_throw() {
                            return value;
                        }
                    }
                }
            }

            if runtime_budget == 0 {
                runtime_budget = budget;
                std::time::sleep(std::time::Duration::from_millis(0)).await;
            }`,
		},
		{
			file: "core/engine/src/vm/mod.rs",
			old: `    pub(crate) fn run(&mut self) -> CompletionRecord {
        #[cfg(feature = "trace")]`,
			new: `    pub(crate) fn run(&mut self) -> CompletionRecord {
        self.vm.sync_run_depth += 1;
        let res = self.run_sync_inner();
        self.vm.sync_run_depth -= 1;
        res
    }

    fn run_sync_inner(&mut self) -> CompletionRecord {
        #[cfg(feature = "trace")]`,
		},

		// core/interner & core/macros: replace once_cell::sync::Lazy with std::sync::LazyLock.
		{
			file: "core/interner/Cargo.toml",
			old:  "once_cell = { workspace = true, features = [\"std\"]}\n",
			new:  "",
		},
		{
			file: "core/interner/src/lib.rs",
			old:  "#![cfg_attr(not(feature = \"arbitrary\"), no_std)]\n",
			new:  "",
		},
		{
			file: "core/macros/src/lib.rs",
			old: `        pub(super) static COMMON_STRINGS_UTF16: ::once_cell::sync::Lazy<Set<&'static [u16]>> =
            ::once_cell::sync::Lazy::new(|| {`,
			new: `        pub(super) static COMMON_STRINGS_UTF16: ::std::sync::LazyLock<Set<&'static [u16]>> =
            ::std::sync::LazyLock::new(|| {`,
		},

		// core/parser: in-memory UTF8Input without blocking std::io::Read/BufReader/File.
		{
			file: "core/parser/src/lexer/cursor.rs",
			old:  `format!("Unexpected end of file when looking for character {stop}"),`,
			new:  `"Unexpected end of file when looking for stop character",`,
		},
		{
			file: "core/parser/src/source/mod.rs",
			old: `use std::{
    fs::File,
    io::{self, BufReader, Read},
    path::Path,
};`,
			new: `use std::{io, path::Path};`,
		},
		{
			file: "core/parser/src/source/mod.rs",
			old: `impl<'path> Source<'path, UTF8Input<BufReader<File>>> {
    /// Creates a new ` + "`Source`" + ` from a ` + "`Path`" + ` to a file.
    ///
    /// # Errors
    ///
    /// See [` + "`File::open`" + `].
    ///
    /// # Examples
    ///
    /// ` + "```no_run" + `
    /// # use boa_parser::Source;
    /// # use std::{fs::File, path::Path};
    /// # fn main() -> std::io::Result<()> {
    /// let path = Path::new("script.js");
    /// let source = Source::from_filepath(path)?;
    /// # Ok(())
    /// # }
    /// ` + "```" + `
    pub fn from_filepath(source: &'path Path) -> io::Result<Self> {
        let reader = File::open(source)?;
        Ok(Self {
            reader: UTF8Input::new(BufReader::new(reader)),
            path: Some(source),
        })
    }
}

impl<'path, R: Read> Source<'path, UTF8Input<R>> {
    /// Creates a new ` + "`Source`" + ` from a [` + "`Read`" + `] instance and an optional [` + "`Path`" + `].
    ///
    /// # Examples
    ///
    /// ` + "```no_run" + `
    /// # use boa_parser::Source;
    /// # use std::{fs::File, io::Read, path::Path};
    /// # fn main() -> std::io::Result<()> {
    /// let strictler = r#""use strict""#;
    ///
    /// let path = Path::new("no_strict.js");
    /// let file = File::open(path)?;
    /// let strict = strictler.as_bytes().chain(file);
    ///
    /// let source = Source::from_reader(strict, Some(path));
    /// #    Ok(())
    /// # }
    /// ` + "```" + `
    pub fn from_reader(reader: R, path: Option<&'path Path>) -> Self {
        Self {
            reader: UTF8Input::new(reader),
            path,
        }
    }
}

`,
			new: "",
		},
		{
			file: "core/parser/src/source/utf8.rs",
			old: `use std::io::{self, Bytes, Read};

/// Input for UTF-8 encoded sources.
#[derive(Debug)]
pub struct UTF8Input<R> {
    input: Bytes<R>,
}

impl<R: Read> UTF8Input<R> {
    /// Creates a new ` + "`UTF8Input`" + ` from a UTF-8 encoded source.
    pub(crate) fn new(iter: R) -> Self {
        Self {
            #[allow(clippy::unbuffered_bytes)]
            input: iter.bytes(),
        }
    }
}

impl<R: Read> UTF8Input<R> {
    /// Retrieves the next byte
    fn next_byte(&mut self) -> io::Result<Option<u8>> {
        self.input.next().transpose()
    }
}

impl<R: Read> ReadChar for UTF8Input<R> {`,
			new: `use std::io;

/// Input for UTF-8 encoded sources backed by an in-memory byte slice.
#[derive(Debug)]
pub struct UTF8Input<R> {
    input: R,
    pos: usize,
}

impl<R: AsRef<[u8]>> UTF8Input<R> {
    /// Creates a new ` + "`UTF8Input`" + ` from a UTF-8 encoded source.
    pub(crate) fn new(input: R) -> Self {
        Self { input, pos: 0 }
    }

    /// Retrieves the next byte.
    fn next_byte(&mut self) -> io::Result<Option<u8>> {
        let bytes = self.input.as_ref();
        if self.pos < bytes.len() {
            let b = bytes[self.pos];
            self.pos += 1;
            Ok(Some(b))
        } else {
            Ok(None)
        }
    }
}

impl<R: AsRef<[u8]>> ReadChar for UTF8Input<R> {`,
		},
	}
}

// ApplyBoaOverlay fetches upstream boa-dev/boa (v0.21.1) into target/boa-upstream
// when not already cached, applies deterministic rusticated-rust & linear-memory
// suspend patches in memory, and flushes changed files to mohabbat/rusticated-jit/boa.
func ApplyBoaOverlay(ws string, verbose bool) error {
	boaOverlayMu.Lock()
	defer boaOverlayMu.Unlock()

	dstDir := filepath.Join(ws, "mohabbat", "rusticated-jit", "boa")
	stampPath := filepath.Join(dstDir, ".mohabbat-boa-stamp")
	if b, err := os.ReadFile(stampPath); err == nil && strings.TrimSpace(string(b)) == boaOverlayVersion {
		sentinel := filepath.Join(dstDir, "core", "engine", "src", "vm", "mod.rs")
		if _, err := os.Stat(sentinel); err == nil {
			return nil
		}
	}

	upstreamDir := filepath.Join(ws, "target", "boa-upstream")
	if err := ensureBoaUpstream(upstreamDir, verbose); err != nil {
		return err
	}

	files := make(map[string][]byte)
	err := filepath.WalkDir(upstreamDir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			name := d.Name()
			if name == ".git" || name == "target" {
				return filepath.SkipDir
			}
			return nil
		}
		rel, err := filepath.Rel(upstreamDir, path)
		if err != nil {
			return err
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		files[filepath.ToSlash(rel)] = data
		return nil
	})
	if err != nil {
		return fmt.Errorf("load boa upstream: %w", err)
	}

	if err := patchBoaFilesInMemory(files); err != nil {
		return fmt.Errorf("patch boa overlay: %w", err)
	}

	changed, err := flushJitFilesIfChanged(dstDir, files)
	if err != nil {
		return fmt.Errorf("flush boa overlay: %w", err)
	}
	if err := writeFileIfChanged(stampPath, []byte(boaOverlayVersion+"\n")); err != nil {
		return fmt.Errorf("write boa overlay stamp: %w", err)
	}
	if verbose || changed > 0 {
		vlogf(verbose, "🍆  boa overlay: %d file(s) updated in %s\n", changed, dstDir)
	}
	return nil
}

func ensureBoaUpstream(upstreamDir string, verbose bool) error {
	stampPath := filepath.Join(upstreamDir, ".source-stamp")
	sentinel := filepath.Join(upstreamDir, "core", "engine", "src", "vm", "mod.rs")
	if b, err := os.ReadFile(stampPath); err == nil && strings.TrimSpace(string(b)) == boaUpstreamTag {
		if _, err := os.Stat(sentinel); err == nil {
			return nil
		}
	}
	_ = os.RemoveAll(upstreamDir)
	if err := os.MkdirAll(filepath.Dir(upstreamDir), 0o755); err != nil {
		return err
	}
	vlogf(verbose, "🍆  Fetching upstream boa (%s) from %s...\n", boaUpstreamTag, boaUpstreamRepo)
	cmd := exec.Command("git", "clone", "--depth", "1", "--branch", boaUpstreamTag, boaUpstreamRepo, upstreamDir)
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("git clone boa upstream: %w\n%s", err, strings.TrimSpace(string(out)))
	}
	if err := writeFileIfChanged(stampPath, []byte(boaUpstreamTag+"\n")); err != nil {
		return fmt.Errorf("write boa upstream stamp: %w", err)
	}
	return nil
}

func patchBoaFilesInMemory(files map[string][]byte) error {
	for _, p := range boaOverlayPatches() {
		raw, ok := files[p.file]
		if !ok {
			return fmt.Errorf("missing expected file %s in boa upstream", p.file)
		}
		text := strings.ReplaceAll(string(raw), "\r\n", "\n")
		if !strings.Contains(text, p.old) {
			return fmt.Errorf("anchor not found in %s:\n%s", p.file, p.old)
		}
		files[p.file] = []byte(strings.Replace(text, p.old, p.new, 1))
	}
	return nil
}
