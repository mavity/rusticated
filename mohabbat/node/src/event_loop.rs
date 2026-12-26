use boa_engine::{
    Context, JsArgs, JsError, JsObject, JsResult, JsValue, NativeFunction, js_string,
    object::builtins::JsPromise,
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

struct LoopState {
    ready: VecDeque<LoopCallback>,
    tasks: Vec<BgTask>,
    active_refs: usize,
    next_timer_id: u32,
    timers: HashMap<u32, Rc<Cell<bool>>>,
    exit_requested: Option<i32>,
}

impl LoopState {
    fn new() -> Self {
        Self {
            ready: VecDeque::new(),
            tasks: Vec::new(),
            active_refs: 0,
            next_timer_id: 1,
            timers: HashMap::new(),
            exit_requested: None,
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

pub fn spawn_bg<F: Future<Output = ()> + 'static>(fut: F) {
    LOOP_STATE.with(|s| {
        s.borrow_mut().tasks.push(Box::pin(fut));
    });
}

pub fn has_pending_work() -> bool {
    LOOP_STATE.with(|s| {
        let st = s.borrow();
        !st.ready.is_empty() || st.active_refs > 0 || !st.tasks.is_empty()
    })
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
        if exit_code().is_some() {
            break;
        }
    }
    count
}

/// Polls all background tasks with the host `Waker` until at least one JS callback
/// is ready, all ref'd handles/tasks finish, or exit is requested.
pub fn wait_for_event() -> impl Future<Output = ()> {
    struct WaitEvent;
    impl Future for WaitEvent {
        type Output = ();
        fn poll(self: Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> Poll<()> {
            // Take the task list out so tasks can borrow LOOP_STATE while being polled.
            let mut tasks = LOOP_STATE.with(|s| core::mem::take(&mut s.borrow_mut().tasks));
            let mut still_pending = Vec::with_capacity(tasks.len());
            for mut task in tasks.drain(..) {
                if task.as_mut().poll(cx).is_pending() {
                    still_pending.push(task);
                }
            }
            LOOP_STATE.with(|s| {
                let mut st = s.borrow_mut();
                // Prepend still-pending tasks before any newly spawned tasks.
                still_pending.append(&mut st.tasks);
                st.tasks = still_pending;
                if !st.ready.is_empty()
                    || (st.active_refs == 0 && st.tasks.is_empty())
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
pub fn spawn_promise<F, T, C>(ctx: &mut Context, fut: F, convert: C) -> JsResult<JsValue>
where
    F: Future<Output = Result<T, String>> + 'static,
    T: 'static,
    C: FnOnce(T, &mut Context) -> JsResult<JsValue> + 'static,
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
            st.ready.push_back(Box::new(move |ctx: &mut Context| {
                match res {
                    Ok(val) => match convert(val, ctx) {
                        Ok(js_val) => {
                            let _ = resolve.call(&JsValue::undefined(), &[js_val], ctx);
                        }
                        Err(err) => {
                            let err_val = err.to_opaque(ctx);
                            let _ = reject.call(&JsValue::undefined(), &[err_val], ctx);
                        }
                    },
                    Err(msg) => {
                        let err = JsError::from_native(
                            boa_engine::JsNativeError::error().with_message(msg),
                        );
                        let err_val = err.to_opaque(ctx);
                        let _ = reject.call(&JsValue::undefined(), &[err_val], ctx);
                    }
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
    let (id, cancelled) = LOOP_STATE.with(|s| {
        let mut st = s.borrow_mut();
        let id = st.next_timer_id;
        st.next_timer_id = st.next_timer_id.wrapping_add(1).max(1);
        let flag = Rc::new(Cell::new(false));
        st.timers.insert(id, flag.clone());
        st.active_refs += 1;
        (id, flag)
    });

    spawn_bg(async move {
        loop {
            std::time::sleep(Duration::from_millis(delay_ms)).await;
            if cancelled.get() {
                LOOP_STATE.with(|s| {
                    let mut st = s.borrow_mut();
                    st.timers.remove(&id);
                    st.active_refs = st.active_refs.saturating_sub(1);
                });
                break;
            }
            let cb_clone = callback.clone();
            let args_clone = call_args.clone();
            let flag_clone = cancelled.clone();
            let is_repeat = repeating;
            LOOP_STATE.with(|s| {
                let mut st = s.borrow_mut();
                if !is_repeat {
                    st.timers.remove(&id);
                    st.active_refs = st.active_refs.saturating_sub(1);
                }
                st.ready.push_back(Box::new(move |ctx: &mut Context| {
                    if !flag_clone.get() {
                        let _ = cb_clone.call(&JsValue::undefined(), &args_clone, ctx);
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

fn js_set_timeout(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let cb = args
        .get_or_undefined(0)
        .as_callable()
        .ok_or_else(|| {
            boa_engine::JsNativeError::typ().with_message("callback must be a function")
        })?
        .clone();
    let delay = args.get(1).and_then(|v| v.to_number(ctx).ok()).unwrap_or(0.0);
    let delay_ms = if delay.is_nan() || delay < 0.0 {
        0
    } else {
        delay as u64
    };
    let extra = if args.len() > 2 {
        args[2..].to_vec()
    } else {
        Vec::new()
    };
    let id = schedule_timer(cb, delay_ms, false, extra);
    Ok(JsValue::from(id))
}

fn js_set_interval(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let cb = args
        .get_or_undefined(0)
        .as_callable()
        .ok_or_else(|| {
            boa_engine::JsNativeError::typ().with_message("callback must be a function")
        })?
        .clone();
    let delay = args.get(1).and_then(|v| v.to_number(ctx).ok()).unwrap_or(1.0);
    let delay_ms = if delay.is_nan() || delay < 1.0 {
        1
    } else {
        delay as u64
    };
    let extra = if args.len() > 2 {
        args[2..].to_vec()
    } else {
        Vec::new()
    };
    let id = schedule_timer(cb, delay_ms, true, extra);
    Ok(JsValue::from(id))
}

fn js_clear_timer(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    if let Some(v) = args.first()
        && let Ok(n) = v.to_u32(ctx)
    {
        LOOP_STATE.with(|s| {
            let mut st = s.borrow_mut();
            if let Some(flag) = st.timers.remove(&n) {
                flag.set(true);
                st.active_refs = st.active_refs.saturating_sub(1);
            }
        });
    }
    Ok(JsValue::undefined())
}

pub fn register_timers(ctx: &mut Context) -> JsResult<()> {
    ctx.register_global_builtin_callable(
        js_string!("setTimeout"),
        2,
        NativeFunction::from_fn_ptr(js_set_timeout),
    )?;
    ctx.register_global_builtin_callable(
        js_string!("setInterval"),
        2,
        NativeFunction::from_fn_ptr(js_set_interval),
    )?;
    ctx.register_global_builtin_callable(
        js_string!("clearTimeout"),
        1,
        NativeFunction::from_fn_ptr(js_clear_timer),
    )?;
    ctx.register_global_builtin_callable(
        js_string!("clearInterval"),
        1,
        NativeFunction::from_fn_ptr(js_clear_timer),
    )?;
    ctx.register_global_builtin_callable(
        js_string!("setImmediate"),
        1,
        NativeFunction::from_fn_ptr(js_set_timeout),
    )?;
    ctx.register_global_builtin_callable(
        js_string!("clearImmediate"),
        1,
        NativeFunction::from_fn_ptr(js_clear_timer),
    )?;
    Ok(())
}
