use crate::abi;
use crate::surface::SharedSurface;
use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

const MAILBOX_STATE_CAPACITY: usize = 64;
const SPIN_RETRY_BASE: Duration = Duration::from_millis(10);
const SPIN_RETRY_MAXIMUM_DOUBLINGS: u32 = 9;
const SPIN_FAILURES_BEFORE_QUARANTINE: u32 = 8;

#[derive(Default)]
pub struct Mailbox {
    pub states: Vec<(u32, Vec<u8>)>,
    pub frame: Option<(Arc<SharedSurface>, u64)>,
    pub crashed: bool,
}

fn is_unevictable_state(code: u32) -> bool {
    code == abi::WEB_STATE_CRASHED
}

impl Mailbox {
    pub fn push_state(&mut self, code: u32, detail: Vec<u8>) {
        if self.states.len() >= MAILBOX_STATE_CAPACITY {
            let disposable = self
                .states
                .iter()
                .position(|(queued, _)| !is_unevictable_state(*queued));
            match disposable {
                Some(index) => {
                    self.states.remove(index);
                }
                None if is_unevictable_state(code) => {
                    self.states.remove(0);
                }
                None => return,
            }
        }
        self.states.push((code, detail));
    }
}

pub fn lock(mailbox: &Mutex<Mailbox>) -> MutexGuard<'_, Mailbox> {
    mailbox.lock().unwrap_or_else(PoisonError::into_inner)
}

pub struct PageEvents {
    pub mailbox: Arc<Mutex<Mailbox>>,
    pub address: RefCell<String>,
    pub frame_ready: Cell<bool>,
    pub loading: Cell<bool>,
    pub just_loaded: Cell<bool>,
    pub crashed: Cell<bool>,
    pub suspended: Cell<bool>,
}

impl PageEvents {
    pub fn new(mailbox: Arc<Mutex<Mailbox>>, address: String) -> Self {
        Self {
            mailbox,
            address: RefCell::new(address),
            frame_ready: Cell::new(false),
            loading: Cell::new(false),
            just_loaded: Cell::new(false),
            crashed: Cell::new(false),
            suspended: Cell::new(false),
        }
    }

    fn detail(&self) -> Vec<u8> {
        self.address.borrow().clone().into_bytes()
    }

    pub fn report(&self, code: u32) {
        let detail = self.detail();
        lock(&self.mailbox).push_state(code, detail);
    }

    pub fn begin_load(&self) {
        self.crashed.set(false);
        self.loading.set(true);
        self.just_loaded.set(false);
        self.report(abi::WEB_STATE_LOADING);
    }

    pub fn complete_load(&self) {
        if !self.loading.replace(false) {
            return;
        }
        self.just_loaded.set(true);
        if !self.suspended.get() {
            self.report(abi::WEB_STATE_READY);
        }
    }

    #[cfg_attr(not(feature = "servo-live"), allow(dead_code))]
    pub fn is_idle(&self) -> bool {
        self.suspended.get() || self.crashed.get()
    }

    pub fn suspend(&self) {
        self.suspended.set(true);
        let detail = self.detail();
        let mut mailbox = lock(&self.mailbox);
        mailbox.frame = None;
        mailbox.push_state(abi::WEB_STATE_SUSPENDED, detail);
    }

    pub fn resume(&self) {
        self.suspended.set(false);
        self.frame_ready.set(true);
        self.report(if self.loading.get() {
            abi::WEB_STATE_LOADING
        } else {
            abi::WEB_STATE_READY
        });
    }

    pub fn record_crash(&self) {
        if self.crashed.replace(true) {
            return;
        }
        self.loading.set(false);
        self.just_loaded.set(false);
        let detail = self.detail();
        let mut mailbox = lock(&self.mailbox);
        mailbox.crashed = true;
        mailbox.frame = None;
        mailbox.push_state(abi::WEB_STATE_CRASHED, detail);
    }
}

pub trait HostedPage {
    fn advance(&mut self);
    fn quarantine(&self);
    fn release_surfaces(&mut self);
}

pub fn contain(step: impl FnOnce()) -> bool {
    catch_unwind(AssertUnwindSafe(step)).is_ok()
}

pub fn quarantine<P: HostedPage>(page: &P) {
    contain(|| page.quarantine());
}

pub fn advance_pages<P: HostedPage>(pages: &mut HashMap<u64, P>) {
    for page in pages.values_mut() {
        if !contain(|| page.advance()) {
            quarantine(page);
            contain(|| page.release_surfaces());
        }
    }
}

#[derive(Default)]
pub struct SpinGuard {
    consecutive_failures: u32,
    retry_at: Option<Instant>,
}

impl SpinGuard {
    pub fn spin<P: HostedPage>(
        &mut self,
        now: Instant,
        pages: &HashMap<u64, P>,
        event_loop: impl FnOnce(),
    ) {
        if self.retry_at.is_some_and(|retry_at| now < retry_at) {
            return;
        }
        if contain(event_loop) {
            *self = Self::default();
            return;
        }
        self.consecutive_failures = self.consecutive_failures.saturating_add(1);
        let doublings = (self.consecutive_failures - 1).min(SPIN_RETRY_MAXIMUM_DOUBLINGS);
        self.retry_at = Some(now + SPIN_RETRY_BASE * (1 << doublings));
        if self.consecutive_failures >= SPIN_FAILURES_BEFORE_QUARANTINE {
            pages.values().for_each(quarantine);
        }
    }
}

#[cfg(test)]
mod tests;
