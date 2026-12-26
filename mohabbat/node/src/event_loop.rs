use boa_engine::{
    Context, JsArgs, JsError, JsNativeError, JsObject, JsResult, JsValue, NativeFunction,
    js_string,
    object::{ObjectInitializer, builtins::JsPromise},
};
use std::cell::{Cell, RefCell};
use std::collections::{HashMap, VecDeque};
use std::future::Future;
use std::pin::Pin;
use std::rc::Rc;
use std::task::Poll;
use std::time::Duration;

pub type LoopCallback = Box<dyn FnOnce(&mut Context)>;
type BgTask = Pin<Box<dyn Future<Output = ()>>>;

struct TimerControl {
    cancelled: Rc<Cell<bool>>,
    refed: Rc<Cell<bool>>,
}

struct ImmediateItem {
    id: u32,
    cancelled: Rc<Cell<bool>>,
    refed: Rc<Cell<bool>>,
    callback: JsObject,
    args: Vec<JsValue>,
}

struct LoopState {
    ready: VecDeque<LoopCallback>,
    next_ticks: VecDeque<(JsObject, Vec<JsValue>)>,
    immediates: VecDeque<ImmediateItem>,
    tasks: Vec<BgTask>,
    active_refs: usize,
    next_timer_id: u32,
    timers: HashMap<u32, TimerControl>,
    exit_requested: Option<i32>,
    uncaught_error: Option<String>,
}

impl LoopState {
    fn new() -> Self {
        Self {
            ready: VecDeque::new(),
            next_ticks: VecDeque::new(),
            immediates: VecDeque::new(),
            tasks: Vec::new(),
            active_refs: 0,
            next_timer_id: 1,
            timers: HashMap::new(),
            exit_requested: None,
            uncaught_error: None,
        }
    }
}

std::thread_local! {
    static LOOP_STATE: RefCell<LoopState> = RefCell::new(LoopState::new());
}

pub fn set_exit_code(code: i32) {
    LOOP_STATE.with(|s| {
        s.borrow_mut().exit_requested = Some(code);
    });
}

pub fn exit_code() -> Option<i32> {
    LOOP_STATE.with(|s| s.borrow().exit_requested)
}

pub fn take_uncaught_error() -> Option<String> {
    LOOP_STATE.with(|s| s.borrow_mut().uncaught_error.take())
}

pub fn spawn_bg<F: Future<Output = ()> + 'static>(fut: F) {
    LOOP_STATE.with(|s| {
        s.borrow_mut().tasks.push(Box::pin(fut));
    });
}

pub fn spawn_bg_refed<F: Future<Output = ()> + 'static>(fut: F) {
    LOOP_STATE.with(|s| {
        let mut st = s.borrow_mut();
        st.active_refs += 1;
        st.tasks.push(Box::pin(async move {
            fut.await;
            LOOP_STATE.with(|s2| {
                let mut st2 = s2.borrow_mut();
                st2.active_refs = st2.active_refs.saturating_sub(1);
            });
        }));
    });
}

pub fn push_ready(cb: LoopCallback) {
    LOOP_STATE.with(|s| {
        s.borrow_mut().ready.push_back(cb);
    });
}

pub fn has_pending_work() -> bool {
    LOOP_STATE.with(|s| {
        let st = s.borrow();
        !st.ready.is_empty()
            || !st.next_ticks.is_empty()
            || !st.immediates.is_empty()
            || st.active_refs > 0
    })
}

pub fn handle_js_exception(ctx: &mut Context, err: JsError) {
    // Check if user registered `process.on('uncaughtException', ...)`.
    let handled = (|| -> bool {
        let global = ctx.global_object();
        let Ok(proc_val) = global.get(js_string!("process"), ctx) else {
            return false;
        };
        let Some(proc_obj) = proc_val.as_object() else {
            return false;
        };
        let Ok(lc_fn) = proc_obj.get(js_string!("listenerCount"), ctx) else {
            return false;
        };
        let Some(lc_callable) = lc_fn.as_callable() else {
            return false;
        };
        let Ok(cnt) = lc_callable.call(
            &proc_val,
            &[JsValue::from(js_string!("uncaughtException"))],
            ctx,
        ) else {
            return false;
        };
        if cnt.to_u32(ctx).unwrap_or(0) == 0 {
            return false;
        }
        let Ok(emit_fn) = proc_obj.get(js_string!("emit"), ctx) else {
            return false;
        };
        let Some(emit_callable) = emit_fn.as_callable() else {
            return false;
        };
        let err_val = err.to_opaque(ctx);
        let _ = emit_callable.call(
            &proc_val,
            &[JsValue::from(js_string!("uncaughtException")), err_val],
            ctx,
        );
        true
    })();

    if !handled {
        let msg = format!("{err}\n");
        LOOP_STATE.with(|s| {
            let mut st = s.borrow_mut();
            st.uncaught_error = Some(msg);
            if st.exit_requested.is_none() {
                st.exit_requested = Some(1);
            }
        });
    }
}

pub fn drain_next_ticks(ctx: &mut Context) -> usize {
    let mut count = 0;
    loop {
        let next = LOOP_STATE.with(|s| s.borrow_mut().next_ticks.pop_front());
        let Some((cb, args)) = next else {
            break;
        };
        if let Err(e) = cb.call(&JsValue::undefined(), &args, ctx) {
            handle_js_exception(ctx, e);
        }
        count += 1;
        if exit_code().is_some() {
            break;
        }
    }
    count
}

pub fn drain_immediates(ctx: &mut Context) -> usize {
    let batch: Vec<ImmediateItem> =
        LOOP_STATE.with(|s| s.borrow_mut().immediates.drain(..).collect());
    let mut count = 0;
    for item in batch {
        LOOP_STATE.with(|s| {
            let mut st = s.borrow_mut();
            st.timers.remove(&item.id);
            if !item.cancelled.get() && item.refed.get() {
                st.active_refs = st.active_refs.saturating_sub(1);
            }
        });
        if !item.cancelled.get() {
            if let Err(e) = item.callback.call(&JsValue::undefined(), &item.args, ctx) {
                handle_js_exception(ctx, e);
            }
            count += 1;
            let _ = drain_next_ticks(ctx);
            let _ = ctx.run_jobs();
        }
        if exit_code().is_some() {
            break;
        }
    }
    count
}

pub fn drain_ready(ctx: &mut Context) -> usize {
    let mut count = 0;
    loop {
        let next = LOOP_STATE.with(|s| s.borrow_mut().ready.pop_front());
        let Some(cb) = next else {
            break;
        };
        cb(ctx);
        count += 1;
        let _ = drain_next_ticks(ctx);
        let _ = ctx.run_jobs();
        if exit_code().is_some() {
            break;
        }
    }
    count
}

/// Polls all background tasks with the host `Waker` until at least one JS callback
/// is ready, all ref'd handles finish, or exit is requested.
pub fn wait_for_event() -> impl Future<Output = ()> {
    struct WaitEvent;
    impl Future for WaitEvent {
        type Output = ();
        fn poll(self: Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> Poll<()> {
            let mut tasks = LOOP_STATE.with(|s| core::mem::take(&mut s.borrow_mut().tasks));
            let mut still_pending = Vec::with_capacity(tasks.len());
            for mut task in tasks.drain(..) {
                if task.as_mut().poll(cx).is_pending() {
                    still_pending.push(task);
                }
            }
            LOOP_STATE.with(|s| {
                let mut st = s.borrow_mut();
                still_pending.append(&mut st.tasks);
                st.tasks = still_pending;
                if !st.ready.is_empty()
                    || !st.next_ticks.is_empty()
                    || !st.immediates.is_empty()
                    || st.active_refs == 0
                    || st.exit_requested.is_some()
                {
                    Poll::Ready(())
                } else {
                    Poll::Pending
                }
            })
        }
    }
    WaitEvent
}

/// Spawns an async operation and resolves/rejects a JS `Promise` on completion.
pub fn spawn_promise<F, T, E, C, EC>(
    ctx: &mut Context,
    fut: F,
    convert: C,
    convert_err: EC,
) -> JsResult<JsValue>
where
    F: Future<Output = Result<T, E>> + 'static,
    T: 'static,
    E: 'static,
    C: FnOnce(T, &mut Context) -> JsResult<JsValue> + 'static,
    EC: FnOnce(E, &mut Context) -> JsError + 'static,
{
    let (promise, resolvers) = JsPromise::new_pending(ctx);
    let resolve = resolvers.resolve;
    let reject = resolvers.reject;

    LOOP_STATE.with(|s| s.borrow_mut().active_refs += 1);

    spawn_bg(async move {
        let res = fut.await;
        LOOP_STATE.with(|s| {
            let mut st = s.borrow_mut();
            st.active_refs = st.active_refs.saturating_sub(1);
            st.ready.push_back(Box::new(move |ctx: &mut Context| match res {
                Ok(val) => match convert(val, ctx) {
                    Ok(js_val) => {
                        let _ = resolve.call(&JsValue::undefined(), &[js_val], ctx);
                    }
                    Err(err) => {
                        let err_val = err.to_opaque(ctx);
                        let _ = reject.call(&JsValue::undefined(), &[err_val], ctx);
                    }
                },
                Err(e) => {
                    let err = convert_err(e, ctx);
                    let err_val = err.to_opaque(ctx);
                    let _ = reject.call(&JsValue::undefined(), &[err_val], ctx);
                }
            }));
        });
    });

    Ok(promise.into())
}

fn schedule_timer(
    callback: JsObject,
    delay_ms: u64,
    repeating: bool,
    call_args: Vec<JsValue>,
) -> u32 {
    let (id, cancelled, refed) = LOOP_STATE.with(|s| {
        let mut st = s.borrow_mut();
        let id = st.next_timer_id;
        st.next_timer_id = st.next_timer_id.wrapping_add(1).max(1);
        let cancelled = Rc::new(Cell::new(false));
        let refed = Rc::new(Cell::new(true));
        st.timers.insert(
            id,
            TimerControl {
                cancelled: cancelled.clone(),
                refed: refed.clone(),
            },
        );
        st.active_refs += 1;
        (id, cancelled, refed)
    });

    spawn_bg(async move {
        loop {
            std::time::sleep(Duration::from_millis(delay_ms)).await;
            if cancelled.get() {
                break;
            }
            let cb_clone = callback.clone();
            let args_clone = call_args.clone();
            let flag_clone = cancelled.clone();
            let is_repeat = repeating;
            LOOP_STATE.with(|s| {
                let mut st = s.borrow_mut();
                if !is_repeat {
                    if st.timers.remove(&id).is_some() && refed.get() {
                        st.active_refs = st.active_refs.saturating_sub(1);
                    }
                }
                st.ready.push_back(Box::new(move |ctx: &mut Context| {
                    if !flag_clone.get() {
                        if let Err(e) = cb_clone.call(&JsValue::undefined(), &args_clone, ctx) {
                            handle_js_exception(ctx, e);
                        }
                    }
                }));
            });
            if !repeating {
                break;
            }
        }
    });

    id
}

fn native_schedule_timer(
    _this: &JsValue,
    args: &[JsValue],
    ctx: &mut Context,
) -> JsResult<JsValue> {
    let cb = args
        .get_or_undefined(0)
        .as_callable()
        .ok_or_else(|| JsNativeError::typ().with_message("callback must be a function"))?
        .clone();
    let delay = args.get(1).and_then(|v| v.to_number(ctx).ok()).unwrap_or(0.0);
    let repeating = args.get(2).is_some_and(|v| v.to_boolean());
    let min_delay = if repeating { 1.0 } else { 0.0 };
    let delay_ms = if delay.is_nan() || delay < min_delay {
        min_delay as u64
    } else {
        delay as u64
    };
    let extra = if args.len() > 3 {
        args[3..].to_vec()
    } else {
        Vec::new()
    };
    let id = schedule_timer(cb, delay_ms, repeating, extra);
    Ok(JsValue::from(id))
}

fn native_schedule_immediate(
    _this: &JsValue,
    args: &[JsValue],
    _ctx: &mut Context,
) -> JsResult<JsValue> {
    let cb = args
        .get_or_undefined(0)
        .as_callable()
        .ok_or_else(|| JsNativeError::typ().with_message("callback must be a function"))?
        .clone();
    let extra = if args.len() > 1 {
        args[1..].to_vec()
    } else {
        Vec::new()
    };
    let id = LOOP_STATE.with(|s| {
        let mut st = s.borrow_mut();
        let id = st.next_timer_id;
        st.next_timer_id = st.next_timer_id.wrapping_add(1).max(1);
        let cancelled = Rc::new(Cell::new(false));
        let refed = Rc::new(Cell::new(true));
        st.timers.insert(
            id,
            TimerControl {
                cancelled: cancelled.clone(),
                refed: refed.clone(),
            },
        );
        st.active_refs += 1;
        st.immediates.push_back(ImmediateItem {
            id,
            cancelled,
            refed,
            callback: cb,
            args: extra,
        });
        id
    });
    Ok(JsValue::from(id))
}

fn native_clear_timer(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    if let Some(v) = args.first()
        && let Ok(n) = v.to_u32(ctx)
    {
        LOOP_STATE.with(|s| {
            let mut st = s.borrow_mut();
            if let Some(ctrl) = st.timers.remove(&n) {
                ctrl.cancelled.set(true);
                if ctrl.refed.get() {
                    st.active_refs = st.active_refs.saturating_sub(1);
                }
            }
        });
    }
    Ok(JsValue::undefined())
}

fn native_set_ref(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let id = args.get_or_undefined(0).to_u32(ctx)?;
    let want_ref = args.get_or_undefined(1).to_boolean();
    LOOP_STATE.with(|s| {
        let mut st = s.borrow_mut();
        if let Some(ctrl) = st.timers.get(&id) {
            let was = ctrl.refed.get();
            if was != want_ref {
                ctrl.refed.set(want_ref);
                if want_ref {
                    st.active_refs += 1;
                } else {
                    st.active_refs = st.active_refs.saturating_sub(1);
                }
            }
        }
    });
    Ok(JsValue::undefined())
}

fn native_has_ref(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let id = args.get_or_undefined(0).to_u32(ctx)?;
    let has = LOOP_STATE.with(|s| {
        s.borrow()
            .timers
            .get(&id)
            .is_some_and(|ctrl| ctrl.refed.get() && !ctrl.cancelled.get())
    });
    Ok(JsValue::from(has))
}

fn native_enqueue_next_tick(
    _this: &JsValue,
    args: &[JsValue],
    _ctx: &mut Context,
) -> JsResult<JsValue> {
    let cb = args
        .get_or_undefined(0)
        .as_callable()
        .ok_or_else(|| JsNativeError::typ().with_message("callback must be a function"))?
        .clone();
    let extra = if args.len() > 1 {
        args[1..].to_vec()
    } else {
        Vec::new()
    };
    LOOP_STATE.with(|s| {
        s.borrow_mut().next_ticks.push_back((cb, extra));
    });
    Ok(JsValue::undefined())
}

pub fn build_timers_object(ctx: &mut Context) -> JsObject {
    ObjectInitializer::new(ctx)
        .function(
            NativeFunction::from_fn_ptr(native_schedule_timer),
            js_string!("scheduleTimer"),
            3,
        )
        .function(
            NativeFunction::from_fn_ptr(native_schedule_immediate),
            js_string!("scheduleImmediate"),
            1,
        )
        .function(
            NativeFunction::from_fn_ptr(native_clear_timer),
            js_string!("clearTimer"),
            1,
        )
        .function(
            NativeFunction::from_fn_ptr(native_set_ref),
            js_string!("setRef"),
            2,
        )
        .function(
            NativeFunction::from_fn_ptr(native_has_ref),
            js_string!("hasRef"),
            1,
        )
        .function(
            NativeFunction::from_fn_ptr(native_enqueue_next_tick),
            js_string!("enqueueNextTick"),
            1,
        )
        .build()
}
