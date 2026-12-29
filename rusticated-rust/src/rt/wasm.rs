//! WASM backend: host-driven proactor with ownership-preserving completion
//! registry.
//!
//! Ownership invariants
//! --------------------
//!
//! Every in-flight overlapped operation has its state ([`OpState`]) owned by an
//! [`Rc`]. The registry holds one clone; the future awaiting completion holds
//! another. If the future is dropped before completion, it synchronously
//! cancels the host operation before removing the registry's clone, so the
//! host cannot later access the overlapped memory or associated buffer.

use crate::abi::Overlapped;
use crate::abi::imports;
use crate::boxed::Box;
#[cfg(not(test))]
use crate::cell::OnceCell;
use crate::cell::{RefCell, UnsafeCell};
use crate::future::Future;
use crate::pin::Pin;
use crate::rc::Rc;
use crate::sync::atomic::{AtomicU32, Ordering};
use crate::task::{Context, Poll, Waker};
use crate::vec::Vec;

type MainFuture = Pin<Box<dyn Future<Output = ()>>>;

enum OverlappedTaskKind {
    Scalar(Pin<Box<dyn Future<Output = Result<u64, u32>>>>),
    Bytes {
        future: Pin<Box<dyn Future<Output = Result<Vec<u8>, u32>>>>,
        out_ptr: *mut u8,
        out_cap: usize,
    },
}

struct OverlappedTask {
    ov: *mut Overlapped,
    kind: OverlappedTaskKind,
}

impl OverlappedTask {
    fn poll_once(&mut self, cx: &mut Context<'_>) -> bool {
        match &mut self.kind {
            OverlappedTaskKind::Scalar(fut) => match fut.as_mut().poll(cx) {
                Poll::Pending => false,
                Poll::Ready(Ok(val)) => {
                    unsafe { complete_overlapped_raw(self.ov, 0, val) };
                    true
                }
                Poll::Ready(Err(err)) => {
                    unsafe { complete_overlapped_raw(self.ov, err, 0) };
                    true
                }
            },
            OverlappedTaskKind::Bytes {
                future,
                out_ptr,
                out_cap,
            } => match future.as_mut().poll(cx) {
                Poll::Pending => false,
                Poll::Ready(Ok(bytes)) => {
                    let n = core::cmp::min(bytes.len(), *out_cap);
                    if n > 0 && !out_ptr.is_null() {
                        unsafe {
                            core::ptr::copy_nonoverlapping(bytes.as_ptr(), *out_ptr, n);
                        }
                    }
                    unsafe { complete_overlapped_raw(self.ov, 0, n as u64) };
                    true
                }
                Poll::Ready(Err(err)) => {
                    unsafe { complete_overlapped_raw(self.ov, err, 0) };
                    true
                }
            },
        }
    }
}

unsafe fn complete_overlapped_raw(ov: *mut Overlapped, error: u32, result_ext: u64) {
    if ov.is_null() {
        return;
    }
    unsafe {
        (*ov).error = error;
        (*ov).continued = 0;
        (*ov).result_ext = result_ext;
        let flags_ptr = core::ptr::addr_of!((*ov).flags) as *const AtomicU32;
        (*flags_ptr).store(Overlapped::FLAG_COMPLETED, Ordering::Release);
    }
}

/// Standard overlapped header followed by up to 5 `u64` extended payload fields.
///
/// The `repr(C)` layout keeps `extra[0]` at byte 24 (matching `read_offset` for
/// positioned reads) and spans 64 bytes total (matching `ProcessSpawnOverlapped`:
/// `[child_handle, pty_handle, in_handle, out_handle, err_handle]`).
#[repr(C)]
struct OverlappedStorage {
    header: Overlapped,
    extra: [u64; 5],
}

const _: [(); 64] = [(); core::mem::size_of::<OverlappedStorage>()];

#[cfg(not(test))]
#[unsafe(no_mangle)]
extern "Rust" fn __getrandom_v03_custom(dest: *mut u8, len: usize) -> Result<(), getrandom::Error> {
    // SAFETY: `dest`/`len` come from getrandom which validates the slice is
    // writable for `len` bytes.
    unsafe {
        imports::get_random(dest, len as u32);
    }
    Ok(())
}

// ─── Op state ────────────────────────────────────────────────────────────────

/// Shared, pinned state for one in-flight overlapped operation.
///
/// The host receives `*mut Overlapped` derived from `overlapped.get()`. As
/// long as at least one [`Rc`] clone of the enclosing [`OpState`] exists, the
/// pointer is valid.
struct OpState {
    overlapped: UnsafeCell<OverlappedStorage>,
    /// Optional buffer pinned for the duration of the operation. Held here so
    /// the buffer outlives the future that originated it.
    buffer: UnsafeCell<Option<Vec<u8>>>,
}

impl OpState {
    fn new() -> Rc<Self> {
        Rc::new(Self {
            overlapped: UnsafeCell::new(OverlappedStorage {
                header: Overlapped::default(),
                extra: [0; 5],
            }),
            buffer: UnsafeCell::new(None),
        })
    }

    fn with_buffer(buf: Vec<u8>) -> Rc<Self> {
        Self::with_buffer_request(buf, 0, 0)
    }

    fn with_positioned_read_buffer(buf: Vec<u8>, offset: u64) -> Rc<Self> {
        Self::with_buffer_request(buf, imports::READ_FLAG_POSITIONAL, offset)
    }

    fn with_buffer_request(buf: Vec<u8>, flags: u32, read_offset: u64) -> Rc<Self> {
        Rc::new(Self {
            overlapped: UnsafeCell::new(OverlappedStorage {
                header: Overlapped {
                    flags,
                    ..Overlapped::default()
                },
                extra: [read_offset, 0, 0, 0, 0],
            }),
            buffer: UnsafeCell::new(Some(buf)),
        })
    }

    fn overlapped_ptr(&self) -> *mut Overlapped {
        self.overlapped.get().cast()
    }

    fn is_complete(&self) -> bool {
        // SAFETY: host writes the `flags` field via the same address; reading
        // it once per `tick` is sound on the single-threaded WASM target.
        unsafe { (*self.overlapped_ptr()).is_complete() }
    }

    fn snapshot(&self) -> (u32, u64, u64) {
        // SAFETY: completion has been signalled; the host no longer writes.
        let ov = unsafe { &*self.overlapped_ptr() };
        (ov.error, ov.result_ext, ov.continued)
    }

    fn spawn_snapshot(&self) -> (u32, u64, [u64; 5]) {
        // SAFETY: completion has been signalled; the host no longer writes.
        let storage = unsafe { &*self.overlapped.get() };
        (storage.header.error, storage.header.result_ext, storage.extra)
    }

    fn take_buffer(&self) -> Option<Vec<u8>> {
        // SAFETY: completion has been signalled; no aliasing with host.
        unsafe { (*self.buffer.get()).take() }
    }

    fn buffer_ptr_len(&self) -> Option<(*mut u8, u32)> {
        // SAFETY: only called from the originating future before submission.
        unsafe {
            let opt: &mut Option<Vec<u8>> = &mut *self.buffer.get();
            opt.as_mut().map(|v| (v.as_mut_ptr(), v.capacity() as u32))
        }
    }
}

// ─── Registry & runtime state ────────────────────────────────────────────────

#[repr(align(8))]
struct CompletionRegistryStorage(UnsafeCell<Option<RefCell<Vec<(Rc<OpState>, Waker)>>>>);

unsafe impl Sync for CompletionRegistryStorage {}

#[repr(align(8))]
struct MainFutureStorage(UnsafeCell<Option<RefCell<Option<MainFuture>>>>);

unsafe impl Sync for MainFutureStorage {}

#[repr(align(8))]
struct TaskQueueStorage(UnsafeCell<Option<RefCell<Vec<OverlappedTask>>>>);

unsafe impl Sync for TaskQueueStorage {}

#[cfg(not(test))]
#[repr(align(8))]
struct InitializedStorage(UnsafeCell<OnceCell<()>>);

#[cfg(not(test))]
unsafe impl Sync for InitializedStorage {}

static COMPLETION_REGISTRY_STORAGE: CompletionRegistryStorage =
    CompletionRegistryStorage(UnsafeCell::new(None));
static MAIN_FUTURE_STORAGE: MainFutureStorage = MainFutureStorage(UnsafeCell::new(None));
static TASK_QUEUE_STORAGE: TaskQueueStorage = TaskQueueStorage(UnsafeCell::new(None));
static TASK_SCRATCH_STORAGE: TaskQueueStorage = TaskQueueStorage(UnsafeCell::new(None));
#[cfg(not(test))]
static INITIALIZED_STORAGE: InitializedStorage =
    InitializedStorage(UnsafeCell::new(OnceCell::new()));

fn completion_registry() -> &'static RefCell<Vec<(Rc<OpState>, Waker)>> {
    unsafe {
        let storage = &mut *COMPLETION_REGISTRY_STORAGE.0.get();
        if storage.is_none() {
            *storage = Some(RefCell::new(Vec::new()));
        }
        storage.as_ref().unwrap_unchecked()
    }
}

fn main_future() -> &'static RefCell<Option<Pin<Box<dyn Future<Output = ()>>>>> {
    unsafe {
        let storage = &mut *MAIN_FUTURE_STORAGE.0.get();
        if storage.is_none() {
            *storage = Some(RefCell::new(None));
        }
        storage.as_ref().unwrap_unchecked()
    }
}

fn task_queue() -> &'static RefCell<Vec<OverlappedTask>> {
    unsafe {
        let storage = &mut *TASK_QUEUE_STORAGE.0.get();
        if storage.is_none() {
            *storage = Some(RefCell::new(Vec::new()));
        }
        storage.as_ref().unwrap_unchecked()
    }
}

fn task_scratch() -> &'static RefCell<Vec<OverlappedTask>> {
    unsafe {
        let storage = &mut *TASK_SCRATCH_STORAGE.0.get();
        if storage.is_none() {
            *storage = Some(RefCell::new(Vec::new()));
        }
        storage.as_ref().unwrap_unchecked()
    }
}

/// Complete a caller-owned `Overlapped` inline with zero `Box::pin` or task-queue overhead.
///
/// # Safety
/// `ov` must be valid and aligned for `Overlapped`.
#[inline]
pub unsafe fn complete_overlapped_inline(ov: *mut Overlapped, result: Result<u64, u32>) {
    match result {
        Ok(val) => unsafe { complete_overlapped_raw(ov, 0, val) },
        Err(err) => unsafe { complete_overlapped_raw(ov, err, 0) },
    }
}

/// Complete a caller-owned byte-returning `Overlapped` inline with zero `Box::pin`
/// or task-queue overhead.
///
/// # Safety
/// `ov` and `out_ptr[0..out_cap]` must be valid for writes.
#[inline]
pub unsafe fn complete_overlapped_bytes_inline(
    ov: *mut Overlapped,
    out_ptr: *mut u8,
    out_cap: usize,
    result: Result<&[u8], u32>,
) {
    match result {
        Ok(bytes) => {
            let n = core::cmp::min(bytes.len(), out_cap);
            if n > 0 && !out_ptr.is_null() {
                unsafe {
                    core::ptr::copy_nonoverlapping(bytes.as_ptr(), out_ptr, n);
                }
            }
            unsafe { complete_overlapped_raw(ov, 0, n as u64) };
        }
        Err(err) => unsafe { complete_overlapped_raw(ov, err, 0) },
    }
}

/// Spawn any Rust `Future<Output = Result<u64, u32>>` bound to a caller-owned
/// `Overlapped`. Polls once immediately; if `Poll::Pending`, queues the task
/// so subsequent [`tick()`] / [`poll_step()`] calls advance it and stamp
/// `FLAG_COMPLETED` + `result_ext`/`error` upon `Poll::Ready`.
///
/// # Safety
/// `ov` must remain valid and pinned until `FLAG_COMPLETED` is observed.
pub unsafe fn spawn_overlapped<F>(ov: *mut Overlapped, future: F)
where
    F: Future<Output = Result<u64, u32>> + 'static,
{
    let mut task = OverlappedTask {
        ov,
        kind: OverlappedTaskKind::Scalar(Box::pin(future)),
    };
    let waker = noop_waker();
    let mut cx = Context::from_waker(&waker);
    if !task.poll_once(&mut cx) {
        task_queue().borrow_mut().push(task);
    }
}

/// Spawn any Rust `Future<Output = Result<Vec<u8>, u32>>` bound to a
/// caller-owned `Overlapped` and output byte buffer `(out_ptr, out_cap)`.
///
/// # Safety
/// `ov` and `out_ptr[0..out_cap]` must remain valid until `FLAG_COMPLETED` is observed.
pub unsafe fn spawn_overlapped_bytes<F>(
    ov: *mut Overlapped,
    out_ptr: *mut u8,
    out_cap: usize,
    future: F,
) where
    F: Future<Output = Result<Vec<u8>, u32>> + 'static,
{
    let mut task = OverlappedTask {
        ov,
        kind: OverlappedTaskKind::Bytes {
            future: Box::pin(future),
            out_ptr,
            out_cap,
        },
    };
    let waker = noop_waker();
    let mut cx = Context::from_waker(&waker);
    if !task.poll_once(&mut cx) {
        task_queue().borrow_mut().push(task);
    }
}

#[cfg(not(test))]
fn initialized() -> &'static OnceCell<()> {
    unsafe { &*INITIALIZED_STORAGE.0.get() }
}

fn register(state: Rc<OpState>, waker: Waker) {
    completion_registry().borrow_mut().push((state, waker));
}

fn cancel_registered(state: &Rc<OpState>) {
    unsafe { imports::cancel(state.overlapped_ptr()) };
    completion_registry()
        .borrow_mut()
        .retain(|(registered, _)| !Rc::ptr_eq(registered, state));
}

/// Submit the main future to the runtime.
///
/// Invoked by the guest's `guest_init` callback during the first [`run()`]
/// call.
pub fn submit_main<F>(future: F)
where
    F: Future<Output = ()> + 'static,
{
    *main_future().borrow_mut() = Some(Box::pin(future));
}

/// One iteration of the reactive loop:
///
/// 1. Walk the registry; wake any operation whose completion flag is set, then drop the registry's
///    own [`Rc`] clone for that entry.
/// 2. Poll the main future once so any newly-ready work can make progress.
fn tick() -> bool {
    {
        let mut reg = completion_registry().borrow_mut();
        let mut i = 0;
        while i < reg.len() {
            if reg[i].0.is_complete() {
                let (_state, waker) = reg.swap_remove(i);
                waker.wake();
            } else {
                i += 1;
            }
        }
    }

    // Poll all Overlapped-backed spawned tasks using a persistent scratch Vec
    // (zero per-tick allocation and safe if a polled future calls `spawn_overlapped`).
    {
        let has_tasks = !task_queue().borrow().is_empty();
        if has_tasks {
            let mut scratch = task_scratch().borrow_mut();
            scratch.clear();
            core::mem::swap(&mut *scratch, &mut *task_queue().borrow_mut());
            let waker = noop_waker();
            let mut cx = Context::from_waker(&waker);
            let mut i = 0;
            while i < scratch.len() {
                if scratch[i].poll_once(&mut cx) {
                    scratch.swap_remove(i);
                } else {
                    i += 1;
                }
            }
            if !scratch.is_empty() {
                let mut q = task_queue().borrow_mut();
                if q.is_empty() {
                    core::mem::swap(&mut *q, &mut *scratch);
                } else {
                    q.append(&mut *scratch);
                }
            }
        }
    }

    let mut borrow = main_future().borrow_mut();
    let done = if let Some(fut) = borrow.as_mut() {
        let waker = noop_waker();
        let mut cx = Context::from_waker(&waker);
        fut.as_mut().poll(&mut cx).is_ready()
    } else {
        true
    };

    if done {
        *borrow = None;
    }
    done && task_queue().borrow().is_empty()
}

fn noop_waker() -> Waker {
    use core::task::{RawWaker, RawWakerVTable};
    unsafe fn clone(_: *const ()) -> RawWaker {
        raw()
    }
    unsafe fn wake(_: *const ()) {}
    unsafe fn wake_by_ref(_: *const ()) {}
    unsafe fn drop_(_: *const ()) {}
    static VTABLE: RawWakerVTable = RawWakerVTable::new(clone, wake, wake_by_ref, drop_);
    fn raw() -> RawWaker {
        RawWaker::new(core::ptr::null(), &VTABLE)
    }
    // SAFETY: VTable functions match the contract — all no-ops, clone returns
    // an identical waker.
    unsafe { Waker::from_raw(raw()) }
}

// ─── OverlappedFuture (no buffer) ────────────────────────────────────────────

/// Future awaiting a host-driven overlapped operation.
///
/// The op closure is invoked on first poll with a `*mut Overlapped` whose
/// address remains valid until the host signals completion or the operation is
/// synchronously cancelled. Dropping this future before completion cancels the
/// host operation before releasing the registered state.
pub struct OverlappedFuture {
    state: Rc<OpState>,
    op: Option<Box<dyn FnOnce(*mut Overlapped)>>,
    started: bool,
}

impl OverlappedFuture {
    /// Build a future that will invoke `op` on first poll.
    pub fn new<F>(op: F) -> Self
    where
        F: FnOnce(*mut Overlapped) + 'static,
    {
        Self {
            state: OpState::new(),
            op: Some(Box::new(op)),
            started: false,
        }
    }
}

impl Future for OverlappedFuture {
    /// `(error, result_ext, continued)` as reported by the host.
    type Output = (u32, u64, u64);

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        if !self.started {
            self.started = true;
            if let Some(op) = self.op.take() {
                op(self.state.overlapped_ptr());
            }
            if self.state.is_complete() {
                return Poll::Ready(self.state.snapshot());
            }
            register(Rc::clone(&self.state), cx.waker().clone());
            return Poll::Pending;
        }
        if self.state.is_complete() {
            Poll::Ready(self.state.snapshot())
        } else {
            Poll::Pending
        }
    }
}

impl Drop for OverlappedFuture {
    fn drop(&mut self) {
        if self.started && !self.state.is_complete() {
            cancel_registered(&self.state);
        }
    }
}

// ─── OverlappedBufferFuture ──────────────────────────────────────────────────

/// Future awaiting a host-driven overlapped operation that owns a buffer for
/// the duration of the operation.
///
/// The buffer is moved into the future, kept alive by the [`Rc`]-shared state
/// while the operation is in flight, and returned to the caller alongside the
/// completion result. Dropping the future synchronously cancels the host
/// operation before releasing the buffer, so the host cannot write into it
/// afterward.
pub struct OverlappedBufferFuture {
    state: Rc<OpState>,
    op: Option<Box<dyn FnOnce(*mut Overlapped, *mut u8, u32)>>,
    started: bool,
}

impl OverlappedBufferFuture {
    /// Build a future that owns `buffer` and invokes `op` on first poll with
    /// the overlapped pointer plus the buffer's `(ptr, capacity)`.
    pub fn new<F>(buffer: Vec<u8>, op: F) -> Self
    where
        F: FnOnce(*mut Overlapped, *mut u8, u32) + 'static,
    {
        Self {
            state: OpState::with_buffer(buffer),
            op: Some(Box::new(op)),
            started: false,
        }
    }

    /// Build a positioned-read future with its request flag and offset stored
    /// contiguously after the standard overlapped header.
    pub(crate) fn new_read_at<F>(buffer: Vec<u8>, offset: u64, op: F) -> Self
    where
        F: FnOnce(*mut Overlapped, *mut u8, u32) + 'static,
    {
        Self {
            state: OpState::with_positioned_read_buffer(buffer, offset),
            op: Some(Box::new(op)),
            started: false,
        }
    }
}

impl Future for OverlappedBufferFuture {
    /// `(error, result_ext, continued, buffer)` — the buffer is returned to
    /// the caller on completion.
    type Output = (u32, u64, u64, Vec<u8>);

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        if !self.started {
            self.started = true;
            if let Some(op) = self.op.take() {
                if let Some((ptr, len)) = self.state.buffer_ptr_len() {
                    op(self.state.overlapped_ptr(), ptr, len);
                }
            }
            if self.state.is_complete() {
                let (e, r, c) = self.state.snapshot();
                let buf = self.state.take_buffer().unwrap_or_default();
                return Poll::Ready((e, r, c, buf));
            }
            register(Rc::clone(&self.state), cx.waker().clone());
            return Poll::Pending;
        }
        if self.state.is_complete() {
            let (e, r, c) = self.state.snapshot();
            let buf = self.state.take_buffer().unwrap_or_default();
            Poll::Ready((e, r, c, buf))
        } else {
            Poll::Pending
        }
    }
}

impl Drop for OverlappedBufferFuture {
    fn drop(&mut self) {
        if self.started && !self.state.is_complete() {
            cancel_registered(&self.state);
        }
    }
}

// ─── ProcessSpawnFuture ──────────────────────────────────────────────────────

/// Future awaiting a host `process_spawn` overlapped operation using the full
/// 64-byte `ProcessSpawnOverlapped` layout (`[child, pty, in, out, err]`).
pub(crate) struct ProcessSpawnFuture {
    state: Rc<OpState>,
    config_len: u32,
    started: bool,
}

impl ProcessSpawnFuture {
    pub(crate) fn new(config: Vec<u8>) -> Self {
        let config_len = config.len() as u32;
        Self {
            state: OpState::with_buffer(config),
            config_len,
            started: false,
        }
    }
}

impl Future for ProcessSpawnFuture {
    /// `(error, result_ext, [child_handle, pty_handle, in_handle, out_handle, err_handle])`.
    type Output = (u32, u64, [u64; 5]);

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        if !self.started {
            self.started = true;
            if let Some((ptr, _)) = self.state.buffer_ptr_len() {
                unsafe {
                    imports::process_spawn(
                        self.state.overlapped_ptr(),
                        ptr.cast_const(),
                        self.config_len,
                    );
                }
            }
            if self.state.is_complete() {
                return Poll::Ready(self.state.spawn_snapshot());
            }
            register(Rc::clone(&self.state), cx.waker().clone());
            return Poll::Pending;
        }
        if self.state.is_complete() {
            Poll::Ready(self.state.spawn_snapshot())
        } else {
            Poll::Pending
        }
    }
}

impl Drop for ProcessSpawnFuture {
    fn drop(&mut self) {
        if self.started && !self.state.is_complete() {
            cancel_registered(&self.state);
        }
    }
}

// ─── Host entry points ───────────────────────────────────────────────────────

#[cfg(not(test))]
unsafe extern "Rust" {
    /// Guest-supplied initialiser. Called exactly once by the host on the
    /// first invocation of [`run()`]. The guest typically uses this to call
    /// [`submit_main`] with its top-level future.
    fn guest_init();
}

/// Host entry point. The host calls this once per event-loop iteration.
///
/// First call: invokes the guest's `guest_init` which is expected to register
/// the main future. Every call: harvests completed operations and polls the
/// main future once. The call returns immediately; the host is responsible for
/// scheduling subsequent ticks (typically: after any host-side completion is
/// signalled into shared memory, or on a host timer).
#[cfg(not(test))]
#[unsafe(no_mangle)]
pub extern "C" fn run() {
    if initialized().get().is_none() {
        // SAFETY: the guest is required to define `guest_init`; if it
        // does not, the program would have failed to link. Calling once
        // per process is enforced by the `OnceCell`.
        unsafe { guest_init() };
        let _ = initialized().set(());
    }

    let _ = tick();
}

/// Drive one iteration of the runtime without re-running `guest_init`.
///
/// Symmetrical with the native [`poll_step`] entry point.
///
/// [`poll_step`]: super::poll_step
pub fn poll_step() {
    tick();
}
