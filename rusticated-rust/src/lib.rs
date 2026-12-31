#![warn(missing_docs)]
//! Fast, standard-library-shaped async platform layer for brush-async

#![cfg_attr(not(test), no_std)]
#![allow(internal_features)]
#![feature(rustc_attrs)]
#![cfg_attr(not(test), feature(lang_items))]
#![feature(prelude_import)]
#![cfg_attr(not(test), feature(alloc_error_handler))]
#![cfg_attr(
    all(not(test), any(target_os = "linux", rusticated_linux)),
    feature(linkage)
)]

// No prelude_import here, as this IS the std library providing the prelude.

#[cfg_attr(test, allow(unused_extern_crates))]
extern crate alloc as alloc_crate;
#[cfg(not(test))]
mod allocator;
#[cfg(not(test))]
mod float_math;

/// Memory allocation APIs (mirrors `std::alloc`).
pub mod alloc {
    pub use alloc_crate::alloc::*;
    #[doc(hidden)]
    pub use alloc_crate::{borrow, boxed, collections, format, rc, string, sync, vec};
}

/// Re-export `core::f32`, `core::f64`, and `core::unreachable`.
pub use core::{f32, f64, unreachable};

/// Prelude for the standard library.
pub mod prelude {
    /// Rust edition-independent prelude v1.
    ///
    /// This module re-exports the core prelude plus allocation-related types
    /// and utility macros used by `rusticated`.
    pub mod v1 {
        pub use core::prelude::v1::*;

        // alloc types that are normally injected by the std prelude
        #[allow(unused_imports)]
        pub(crate) use crate::alloc_crate as alloc;
        pub use alloc_crate::borrow::ToOwned;
        pub use alloc_crate::boxed::Box;
        pub use alloc_crate::string::{String, ToString};
        pub use alloc_crate::vec::Vec;
        // Macros
        pub use crate::ffi::EncodeWideExt;
        pub use crate::{eprint, eprintln, format, print, println, spawn, thread_local};
        pub use alloc_crate::vec;
        pub use core::{
            assert, assert_eq, assert_ne, debug_assert, debug_assert_eq, debug_assert_ne, matches,
            panic, todo, unimplemented, unreachable, write, writeln,
        };
        // Core traits already in scope via core::prelude, but re-export
        // them here for completeness so a wildcard import is sufficient.
        pub use core::clone::Clone;
        pub use core::cmp::{Eq, Ord, PartialEq, PartialOrd};
        pub use core::convert::{AsMut, AsRef, From, Into, TryFrom, TryInto};
        pub use core::default::Default;
        pub use core::iter::{
            DoubleEndedIterator, ExactSizeIterator, Extend, FromIterator, IntoIterator, Iterator,
        };
        pub use core::marker::{Copy, Send, Sized, Sync};
        pub use core::mem::drop;
        pub use core::ops::{Drop, Fn, FnMut, FnOnce};
        pub use core::option::Option::{self, None, Some};
        pub use core::result::Result::{self, Err, Ok};
    }

    /// Prelude compatibility layer for Rust 2015 edition.
    #[allow(unused_imports)]
    pub mod rust_2015 {
        pub use super::v1::*;
        pub use core::prelude::rust_2015::*;
    }

    /// Prelude compatibility layer for Rust 2018 edition.
    #[allow(unused_imports)]
    pub mod rust_2018 {
        pub use super::v1::*;
        pub use core::prelude::rust_2018::*;
    }

    /// Prelude compatibility layer for Rust 2021 edition.
    #[allow(unused_imports)]
    pub mod rust_2021 {
        pub use super::v1::*;
        pub use core::prelude::rust_2021::*;
    }

    /// Prelude for Edition 2024.
    pub mod rust_2024 {
        /// Prelude compatibility layer for Rust 2024 edition.
        pub use super::v1::*;
        pub use core::prelude::rust_2024::*;
    }
}

#[prelude_import]
#[allow(unused_imports)]
use prelude::v1::*;

// The test harness is std-based; bring std in for test builds only.
// On native targets the final binary always links std; expose it here so that
// platform-specific modules (fs, time, ...) can use std::fs, std::time, etc.
// without duplicating raw-syscall struct definitions for every architecture.

/// Single-threaded WASM backing cell for `thread_local!` without requiring `#![feature(thread_local)]`.
#[doc(hidden)]
pub struct __WasmTlsCell<T>(pub core::cell::UnsafeCell<Option<T>>);

// SAFETY: `wasm32-rusticated-unknown-unknown` is strictly single-threaded.
unsafe impl<T> Sync for __WasmTlsCell<T> {}

/// Declares one or more thread-local values, initialised lazily on first access.
///
/// Works identically to `std::thread_local!`. On native targets uses nightly
/// `#[thread_local]`; on single-threaded WASM uses a plain static cell so
/// external crates do not need `#![feature(thread_local)]`. Values are not
/// dropped on thread exit.
#[macro_export]
macro_rules! thread_local {
    () => {};

    // Support for Rust 2024 `const { ... }` block init (no trailing semicolon)
    ($(#[$attr:meta])* $vis:vis static $name:ident: $t:ty = const { $init:expr }) => {
        $crate::thread_local!($(#[$attr])* $vis static $name: $t = const { $init };);
    };

    // Support for Rust 2024 `const { ... }` block init
    ($(#[$attr:meta])* $vis:vis static $name:ident: $t:ty = const { $init:expr }; $($rest:tt)*) => {
        $(#[$attr])*
        $vis static $name: $crate::thread::LocalKey<$t> = {
            #[cfg(not(target_family = "wasm"))]
            #[thread_local]
            static STORAGE: $crate::cell::UnsafeCell<::core::option::Option<$t>> =
                $crate::cell::UnsafeCell::new(::core::option::Option::None);

            #[cfg(target_family = "wasm")]
            static STORAGE: $crate::__WasmTlsCell<$t> =
                $crate::__WasmTlsCell($crate::cell::UnsafeCell::new(::core::option::Option::None));

            fn __get() -> *const $t {
                // SAFETY: exclusive single-thread access.
                unsafe {
                    #[cfg(not(target_family = "wasm"))]
                    let ptr = STORAGE.get();
                    #[cfg(target_family = "wasm")]
                    let ptr = STORAGE.0.get();
                    if (*ptr).is_none() {
                        *ptr = ::core::option::Option::Some($init);
                    }
                    // SAFETY: initialised just above.
                    (*ptr).as_ref().unwrap_unchecked() as *const _
                }
            }

            $crate::thread::LocalKey::new(__get)
        };
        $crate::thread_local!($($rest)*);
    };

    ($(#[$attr:meta])* $vis:vis static $name:ident: $t:ty = $init:expr) => {
        $crate::thread_local!($(#[$attr])* $vis static $name: $t = $init;);
    };

    ($(#[$attr:meta])* $vis:vis static $name:ident: $t:ty = $init:expr; $($rest:tt)*) => {
        $(#[$attr])*
        $vis static $name: $crate::thread::LocalKey<$t> = {
            #[cfg(not(target_family = "wasm"))]
            #[thread_local]
            static STORAGE: $crate::cell::UnsafeCell<::core::option::Option<$t>> =
                $crate::cell::UnsafeCell::new(::core::option::Option::None);

            #[cfg(target_family = "wasm")]
            static STORAGE: $crate::__WasmTlsCell<$t> =
                $crate::__WasmTlsCell($crate::cell::UnsafeCell::new(::core::option::Option::None));

            fn __get() -> *const $t {
                // SAFETY: exclusive single-thread access.
                unsafe {
                    #[cfg(not(target_family = "wasm"))]
                    let ptr = STORAGE.get();
                    #[cfg(target_family = "wasm")]
                    let ptr = STORAGE.0.get();
                    if (*ptr).is_none() {
                        *ptr = ::core::option::Option::Some($init);
                    }
                    // SAFETY: initialised just above.
                    (*ptr).as_ref().unwrap_unchecked() as *const _
                }
            }

            $crate::thread::LocalKey::new(__get)
        };
        $crate::thread_local!($($rest)*);
    };
}
/// Prints to the standard output, with a newline.
#[macro_export]
macro_rules! println {
    () => {
        $crate::print!("\n")
    };
    ($($arg:tt)*) => {
        $crate::print!("{}\n", $crate::format!($($arg)*))
    };
}

/// Prints to the standard output.
#[macro_export]
macro_rules! print {
    ($($arg:tt)*) => {
        {
            #[cfg(not(target_family = "wasm"))]
            {
                let msg = $crate::format!($($arg)*).into_bytes();
                $crate::rt::executor::run(async move {
                    use $crate::io::AsyncWrite;
                    let mut out = $crate::io::stdout();
                    let _ = out.write(msg).await;
                });
            }
        }
    };
}

/// Prints to the standard error, with a newline.
#[macro_export]
macro_rules! eprintln {
    () => {
        $crate::eprint!("\n")
    };
    ($($arg:tt)*) => {
        $crate::eprint!("{}\n", $crate::format!($($arg)*))
    };
}

/// Prints to the standard error.
#[macro_export]
macro_rules! eprint {
    ($($arg:tt)*) => {
        {
            #[cfg(not(target_family = "wasm"))]
            {
                let msg = $crate::format!($($arg)*).into_bytes();
                $crate::rt::executor::run(async move {
                    use $crate::io::AsyncWrite;
                    let mut out = $crate::io::stderr();
                    let _ = out.write(msg).await;
                });
            }
        }
    };
}

/// Creates a String using interpolation of runtime expressions.
#[macro_export]
macro_rules! format {
    ($($arg:tt)*) => {
        $crate::alloc::format!($($arg)*)
    };
}
/// Prelude for the standard library.
/// Shared ABI definitions.
pub mod abi;

/// Panic handler for the rusticated standard library.
///
/// This implementation is used by the custom sysroot to report panic
/// information and abort the process.
#[cfg(not(test))]
#[panic_handler]
#[allow(unused_variables)]
fn panic(info: &core::panic::PanicInfo<'_>) -> ! {
    #[cfg(windows)]
    unsafe {
        let handle: core::primitive::usize;
        #[link(name = "kernel32", kind = "raw-dylib")]
        unsafe extern "system" {
            fn GetStdHandle(nStdHandle: u32) -> core::primitive::usize;
        }
        handle = GetStdHandle(0xFFFFFFF4); // STD_ERROR_HANDLE is -12

        let msg = b"RUSTICATED PANIC! ";
        #[link(name = "kernel32", kind = "raw-dylib")]
        unsafe extern "system" {
            #[link_name = "WriteFile"]
            fn WriteFileLibRs(
                hFile: core::primitive::usize,
                lpBuffer: *const u8,
                nNumberOfBytesToWrite: u32,
                lpNumberOfBytesWritten: *mut u32,
                lpOverlapped: *mut core::ffi::c_void,
            ) -> i32;
            fn ExitProcess(uExitCode: u32) -> !;
        }
        let mut written = 0;
        WriteFileLibRs(
            handle,
            msg.as_ptr(),
            msg.len() as u32,
            &mut written,
            core::ptr::null_mut(),
        );

        let crash = crate::rt::windows::CRASH_REASON.load(core::sync::atomic::Ordering::SeqCst);
        let mut buf = [b'0'; 11];
        let mut n = crash.abs() as u32;
        let mut i = 10;
        if n == 0 {
            buf[i] = b'0';
            i -= 1;
        } else {
            while n > 0 {
                buf[i] = b'0' + (n % 10) as u8;
                n /= 10;
                i -= 1;
            }
        }
        if crash < 0 {
            buf[i] = b'-';
            i -= 1;
        }
        let reason_msg = &buf[i + 1..11];
        WriteFileLibRs(
            handle,
            reason_msg.as_ptr(),
            reason_msg.len() as u32,
            &mut written,
            core::ptr::null_mut(),
        );

        let msg3 = b"\n";
        WriteFileLibRs(
            handle,
            msg3.as_ptr(),
            msg3.len() as u32,
            &mut written,
            core::ptr::null_mut(),
        );

        let text = format!("{}", info);
        WriteFileLibRs(
            handle,
            text.as_ptr(),
            text.len() as u32,
            &mut written,
            core::ptr::null_mut(),
        );
        WriteFileLibRs(
            handle,
            b"\n".as_ptr(),
            1,
            &mut written,
            core::ptr::null_mut(),
        );
        if let Some(loc) = info.location() {
            let file = loc.file();
            WriteFileLibRs(
                handle,
                file.as_ptr(),
                file.len() as u32,
                &mut written,
                core::ptr::null_mut(),
            );
            let line = loc.line();
            // simple u32 to string
            let mut line_buf = [b'0'; 11];
            let mut line_n = line;
            let mut line_i = 10;
            if line_n == 0 {
                line_buf[line_i] = b'0';
                line_i -= 1;
            } else {
                while line_n > 0 {
                    line_buf[line_i] = b'0' + (line_n % 10) as u8;
                    line_n /= 10;
                    line_i -= 1;
                }
            }
            WriteFileLibRs(
                handle,
                b":".as_ptr(),
                1,
                &mut written,
                core::ptr::null_mut(),
            );
            let lmsg = &line_buf[line_i + 1..11];
            WriteFileLibRs(
                handle,
                lmsg.as_ptr(),
                lmsg.len() as u32,
                &mut written,
                core::ptr::null_mut(),
            );
        }
        ExitProcess(1)
    }

    #[cfg(not(windows))]
    loop {}
}

#[cfg(not(test))]
#[unsafe(no_mangle)]
/// Global allocation entry point used by the Rust runtime.
pub unsafe extern "C" fn __rust_alloc(size: usize, align: usize) -> *mut u8 {
    use core::alloc::GlobalAlloc;
    unsafe { ALLOCATOR.alloc(core::alloc::Layout::from_size_align_unchecked(size, align)) }
}

#[cfg(not(test))]
#[unsafe(no_mangle)]
/// Global deallocation entry point used by the Rust runtime.
pub unsafe extern "C" fn __rust_dealloc(ptr: *mut u8, size: usize, align: usize) {
    use core::alloc::GlobalAlloc;
    unsafe {
        ALLOCATOR.dealloc(
            ptr,
            core::alloc::Layout::from_size_align_unchecked(size, align),
        )
    }
}

#[cfg(not(test))]
#[unsafe(no_mangle)]
/// Global reallocation entry point used by the Rust runtime.
pub unsafe extern "C" fn __rust_realloc(
    ptr: *mut u8,
    old_size: usize,
    align: usize,
    new_size: usize,
) -> *mut u8 {
    use core::alloc::GlobalAlloc;
    unsafe {
        ALLOCATOR.realloc(
            ptr,
            core::alloc::Layout::from_size_align_unchecked(old_size, align),
            new_size,
        )
    }
}

#[cfg(not(test))]
#[unsafe(no_mangle)]
/// Global zeroed allocation entry point used by the Rust runtime.
pub unsafe extern "C" fn __rust_alloc_zeroed(size: usize, align: usize) -> *mut u8 {
    use core::alloc::GlobalAlloc;
    unsafe { ALLOCATOR.alloc_zeroed(core::alloc::Layout::from_size_align_unchecked(size, align)) }
}

#[cfg(not(test))]
#[global_allocator]
static ALLOCATOR: allocator::RusticatedAllocator = allocator::RusticatedAllocator;

#[cfg(feature = "backtrace")]
pub mod backtrace_impl {
    pub use backtrace::*;
}

#[cfg(not(test))]
#[alloc_error_handler]
fn oom(_: core::alloc::Layout) -> ! {
    panic!("out of memory");
}

// On Unix without std, the linker does not automatically pull in libc.
// When building Linux no-CRT targets, we avoid explicit libc and libgcc_s linkage.
// Raw syscall wrappers and custom allocator paths should provide the low-level
// runtime support needed for the target.

// rust_eh_personality is the DWARF exception-handling personality function.
// The sysroot alloc (compiled without panic=abort) emits a DW.ref reference to
// it.  With panic=abort the function is never invoked; we define a harmless stub
// so the linker is satisfied.
// Using weak linkage so that when rusticated is linked alongside the real sysroot
// std (e.g. in washmhost's cdylib which also depends on wasmtime/real-std), the
// strong definition from the sysroot std wins and no duplicate-definition error
// occurs.  On standalone native targets (brot, etc.) where only rusticated is
// present, this weak stub is used normally.
#[cfg(all(
    any(target_os = "linux", rusticated_linux),
    not(test),
    not(target_family = "wasm")
))]
#[unsafe(no_mangle)]
#[linkage = "weak"]
/// Weak fallback personality function used by the system unwind library.
pub unsafe extern "C" fn rust_eh_personality() {}

/// Stack backtraces.
///
/// This module is enabled when `backtrace_in_libstd` is active in the custom
/// libstd build, providing runtime stack trace capture support.
pub mod backtrace;
/// Collections
pub mod collections;
/// Environment evaluation
pub mod env;
/// Errors
pub mod error;
/// FFI and OS-string helpers
pub mod ffi;
/// File system abstractions
pub mod fs;
/// I/O operations
pub mod io;
/// Networking primitives
pub mod net;
/// OS-specific extensions
#[macro_use]
pub mod os;
/// Path extensions
pub mod path;
/// Process execution and management
pub mod process;
/// Runtime engine abstraction
pub mod rt;
/// Executor
#[cfg(not(target_family = "wasm"))]
pub use rt::executor;
/// OS signal abstractions
pub mod signal;
/// Host platform info and system-context notifications
pub mod system_info;
/// Synchronisation primitives
pub mod sync;
/// Thread-local storage key type.
pub mod thread;
/// Time and async sleep utilities
pub mod time;
/// Core traits
pub mod traits;
/// Terminal interface types
pub mod tty;

#[cfg(not(test))]
mod lib_intrinsics;

// -- std-shaped re-exports from core / alloc ---------------------------------
/// Dynamic typing (`Any`, `TypeId`).
pub mod any {
    pub use core::any::*;
}
/// Fixed-size array utilities (`from_fn`, `from_ref`, `IntoIter`).
pub mod array {
    pub use core::array::*;
}
/// ASCII character utilities.
pub mod ascii {
    pub use core::ascii::*;
}
/// Borrow utilities (`ToOwned`, `Cow`).
pub mod borrow {
    pub use alloc_crate::borrow::*;
}
/// Heap-allocated pointer type.
pub mod boxed {
    pub use alloc_crate::boxed::*;
}
/// Cell types (`RefCell`, `UnsafeCell`, `OnceCell`).
pub mod cell {
    pub use core::cell::*;
}
/// Character utilities.
pub mod char {
    pub use core::char::*;
}
/// Cloning utilities (`Clone`).
pub mod clone {
    pub use core::clone::*;
}
/// Default value utilities (`Default`).
pub mod default {
    pub use core::default::*;
}
/// Option types (`Option`, `Some`, `None`).
pub mod option {
    pub use core::option::*;
}
/// Type comparison and ordering.
pub mod cmp {
    pub use core::cmp::*;
}
/// Conversion traits (`From`, `Into`, `TryFrom`, `TryInto`).
pub mod convert {
    pub use core::convert::*;
}
/// Formatting utilities (`Display`, `Debug`, `Formatter`, `Write`, ...).
pub mod fmt {
    pub use core::fmt::*;
}
/// Result types (`Result`, `Ok`, `Err`).
pub mod result {
    pub use core::result::*;
}
/// Async/future abstractions (`Future`, `poll_fn`).
pub mod future {
    pub use core::future::*;
}
/// Hashing traits.
pub mod hash {
    pub use crate::collections::hash_map::RandomState;
    pub use core::hash::*;
}
/// CPU hints (`spin_loop`).
pub mod hint {
    pub use core::hint::*;
}
/// Iterator adaptors and traits.
pub mod iter {
    pub use core::iter::*;
}
/// Marker traits (`Send`, `Sync`, `Copy`, `PhantomData`, ...).
pub mod marker {
    pub use core::marker::*;
}
/// Memory utilities (`size_of`, `align_of`, `take`, `swap`, ...).
pub mod mem {
    pub use core::mem::*;
}
/// Operator traits (`Deref`, `DerefMut`, `Index`, `Add`, ...).
pub mod ops {
    pub use core::ops::*;
}
/// Numeric traits and types.
pub mod num {
    pub use core::num::*;
}
/// Panic support (`AssertUnwindSafe`, `UnwindSafe`, `RefUnwindSafe`, `Location`).
pub mod panic {
    pub use core::panic::*;
}
/// Pinned-memory utilities.
pub mod pin {
    pub use core::pin::*;
}
/// Raw pointer utilities.
pub mod ptr {
    pub use core::ptr::*;
}
/// Reference-counted single-thread pointer.
pub mod rc {
    pub use alloc_crate::rc::*;
}
/// Slice utilities and iterators.
pub mod slice {
    pub use core::slice::*;
}
/// String utilities and iterators.
pub mod str {
    pub use core::str::*;
}
/// Growable UTF-8 string type.
pub mod string {
    pub use alloc_crate::string::*;
}

/// Async task types (`Context`, `Poll`, `Waker`, `Wake`).
pub mod task {
    #[cfg(not(target_family = "wasm"))]
    pub use crate::rt::executor::{JoinError, JoinHandle};
    pub use alloc_crate::task::Wake;
    pub use core::task::*;
}
/// Growable array type.
#[macro_use]
pub mod vec {
    pub use alloc_crate::vec;
    pub use alloc_crate::vec::*;
}

/// Re-exports from the runtime engine.
#[cfg(not(target_family = "wasm"))]
pub use crate::rt::executor::{JoinHandle, spawn};

pub use crate::error::{Result, SystemError as Error};
