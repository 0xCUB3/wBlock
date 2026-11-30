//! Cooperative cancellation for plan construction and target compilation.
//!
//! A `CancelToken` wraps an `Arc<AtomicBool>` carried ambiently on the current
//! thread and inherited by helper threads spawned by `parallel_indices` and
//! `compile_blocker`. When set, workers stop pulling new work and the calling
//! thread unwinds with a private `Cancelled` payload caught by the FFI guard.

use std::cell::RefCell;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

#[cfg(all(not(target_arch = "wasm32"), panic = "abort"))]
compile_error!("wbe cancellation requires panic = \"unwind\"");

/// Private unwind marker raised via `std::panic::resume_unwind` (never printing
/// the panic hook) and caught by the FFI boundary.
pub(crate) struct Cancelled;

#[derive(Clone, Default)]
pub(crate) struct CancelToken(Arc<AtomicBool>);

impl CancelToken {
    pub(crate) fn new() -> Self {
        Self(Arc::new(AtomicBool::new(false)))
    }

    pub(crate) fn cancel(&self) {
        self.0.store(true, Ordering::Release);
    }

    #[inline]
    pub(crate) fn is_cancelled(&self) -> bool {
        self.0.load(Ordering::Acquire)
    }
}

thread_local! {
    static ACTIVE_CANCEL: RefCell<Option<CancelToken>> = const { RefCell::new(None) };
}

#[inline]
pub(crate) fn current() -> Option<CancelToken> {
    ACTIVE_CANCEL.with(|cell| cell.borrow().clone())
}

#[inline]
pub(crate) fn is_cancelled() -> bool {
    ACTIVE_CANCEL.with(|cell| cell.borrow().as_ref().is_some_and(CancelToken::is_cancelled))
}

#[inline]
pub(crate) fn check() {
    #[cfg(not(target_arch = "wasm32"))]
    if is_cancelled() {
        std::panic::resume_unwind(Box::new(Cancelled));
    }
}

pub(crate) fn with_token<R>(token: Option<CancelToken>, f: impl FnOnce() -> R) -> R {
    struct Restore(Option<CancelToken>);
    impl Drop for Restore {
        fn drop(&mut self) {
            ACTIVE_CANCEL.with(|cell| *cell.borrow_mut() = self.0.take());
        }
    }
    let previous = ACTIVE_CANCEL.with(|cell| cell.replace(token));
    let _guard = Restore(previous);
    f()
}
