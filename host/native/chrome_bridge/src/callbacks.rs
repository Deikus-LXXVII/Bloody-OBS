use std::sync::{Condvar, Mutex, MutexGuard, PoisonError};
use std::thread::{self, ThreadId};

struct Delivery {
    view: u64,
    thread: ThreadId,
}

struct Registry {
    active: Vec<Delivery>,
    waiting_inside_a_callback: Vec<ThreadId>,
}

static REGISTRY: Mutex<Registry> = Mutex::new(Registry {
    active: Vec::new(),
    waiting_inside_a_callback: Vec::new(),
});
static REGISTRY_CHANGED: Condvar = Condvar::new();

fn registry() -> MutexGuard<'static, Registry> {
    REGISTRY.lock().unwrap_or_else(PoisonError::into_inner)
}

pub struct InFlight {
    view: u64,
}

impl InFlight {
    pub fn begin(view: u64) -> Self {
        registry().active.push(Delivery {
            view,
            thread: thread::current().id(),
        });
        Self { view }
    }
}

impl Drop for InFlight {
    fn drop(&mut self) {
        let current = thread::current().id();
        let mut registry = registry();
        if let Some(position) = registry
            .active
            .iter()
            .position(|delivery| delivery.view == self.view && delivery.thread == current)
        {
            registry.active.swap_remove(position);
        }
        REGISTRY_CHANGED.notify_all();
    }
}

pub fn wait_until_delivered(view: Option<u64>) {
    let caller = thread::current().id();
    let mut registry = registry();
    let reentrant = registry
        .active
        .iter()
        .any(|delivery| delivery.thread == caller);
    if reentrant {
        registry.waiting_inside_a_callback.push(caller);
        REGISTRY_CHANGED.notify_all();
    }
    let mut registry = REGISTRY_CHANGED
        .wait_while(registry, |registry| {
            registry.active.iter().any(|delivery| {
                view.is_none_or(|view| delivery.view == view)
                    && delivery.thread != caller
                    && !(reentrant
                        && registry
                            .waiting_inside_a_callback
                            .contains(&delivery.thread))
            })
        })
        .unwrap_or_else(PoisonError::into_inner);
    if reentrant {
        if let Some(position) = registry
            .waiting_inside_a_callback
            .iter()
            .position(|thread| *thread == caller)
        {
            registry.waiting_inside_a_callback.swap_remove(position);
        }
    }
}
