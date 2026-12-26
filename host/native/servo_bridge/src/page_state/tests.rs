use super::{
    advance_pages, lock, HostedPage, Mailbox, PageEvents, SpinGuard, MAILBOX_STATE_CAPACITY,
};
use crate::abi::*;
use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

fn queued_codes(mailbox: &Mutex<Mailbox>) -> Vec<u32> {
    let mailbox = lock(mailbox);
    mailbox.states.iter().map(|state| state.0).collect()
}

#[test]
fn a_full_mailbox_drops_the_oldest_state_and_keeps_only_the_crash() {
    let mut mailbox = Mailbox::default();
    mailbox.push_state(WEB_STATE_CRASHED, Vec::new());
    mailbox.push_state(WEB_STATE_FAILED, Vec::new());
    for index in 0..200u32 {
        mailbox.push_state(WEB_STATE_LOADING, index.to_ne_bytes().to_vec());
    }
    assert_eq!(mailbox.states.len(), MAILBOX_STATE_CAPACITY);
    assert_eq!(mailbox.states[0].0, WEB_STATE_CRASHED);
    assert!(mailbox.states[1..]
        .iter()
        .all(|state| state.0 == WEB_STATE_LOADING));
    assert_eq!(
        mailbox.states[1].1,
        (200 - (MAILBOX_STATE_CAPACITY as u32 - 1)).to_ne_bytes()
    );
    assert_eq!(
        mailbox.states.last().expect("newest").1,
        199u32.to_ne_bytes()
    );
}

#[test]
fn a_crash_raises_the_flag_and_queues_the_state_together() {
    let mailbox = Arc::new(Mutex::new(Mailbox::default()));
    let events = PageEvents::new(Arc::clone(&mailbox), "https://page.test/".to_owned());
    events.begin_load();
    events.record_crash();
    events.record_crash();
    assert!(lock(&mailbox).crashed);
    assert!(lock(&mailbox).frame.is_none());
    assert_eq!(
        queued_codes(&mailbox),
        [WEB_STATE_LOADING, WEB_STATE_CRASHED]
    );
}

#[test]
fn readiness_is_withheld_while_suspended_and_restated_on_resume() {
    let mailbox = Arc::new(Mutex::new(Mailbox::default()));
    let events = PageEvents::new(Arc::clone(&mailbox), "https://page.test/".to_owned());
    events.begin_load();
    events.suspend();
    events.resume();
    events.suspend();
    events.complete_load();
    events.resume();
    assert_eq!(
        queued_codes(&mailbox),
        [
            WEB_STATE_LOADING,
            WEB_STATE_SUSPENDED,
            WEB_STATE_LOADING,
            WEB_STATE_SUSPENDED,
            WEB_STATE_READY
        ]
    );
}

#[test]
fn a_burst_of_load_failures_still_delivers_later_states() {
    for later in [WEB_STATE_READY, WEB_STATE_SUSPENDED, WEB_STATE_ALPHA] {
        let mut mailbox = Mailbox::default();
        for _ in 0..70 {
            mailbox.push_state(WEB_STATE_FAILED, Vec::new());
        }
        mailbox.push_state(later, Vec::new());
        assert_eq!(mailbox.states.last().map(|state| state.0), Some(later));
        assert_eq!(mailbox.states.len(), MAILBOX_STATE_CAPACITY);
    }
}

struct FakePage {
    events: PageEvents,
    mailbox: Arc<Mutex<Mailbox>>,
    panics: bool,
    advances: u32,
    releases: u32,
}

impl FakePage {
    fn new(panics: bool) -> Self {
        let mailbox = Arc::new(Mutex::new(Mailbox::default()));
        Self {
            events: PageEvents::new(Arc::clone(&mailbox), "https://page.test/".to_owned()),
            mailbox,
            panics,
            advances: 0,
            releases: 0,
        }
    }
}

impl HostedPage for FakePage {
    fn advance(&mut self) {
        self.advances += 1;
        assert!(!self.panics, "this page panics on purpose");
    }

    fn quarantine(&self) {
        self.events.record_crash();
    }

    fn release_surfaces(&mut self) {
        self.releases += 1;
    }
}

#[test]
fn a_page_is_idle_while_suspended_or_crashed() {
    let page = FakePage::new(false);
    assert!(!page.events.is_idle());
    page.events.suspend();
    assert!(page.events.is_idle());
    page.events.resume();
    assert!(!page.events.is_idle());
    page.events.record_crash();
    assert!(page.events.is_idle());
    page.events.begin_load();
    assert!(!page.events.is_idle());
}

#[test]
fn a_page_that_panics_releases_its_surfaces_in_the_same_turn() {
    let mut pages: HashMap<u64, FakePage> = (0..2)
        .map(|page| (page, FakePage::new(page == 0)))
        .collect();
    advance_pages(&mut pages);
    assert_eq!((pages[&0].releases, pages[&1].releases), (1, 0));
}

#[test]
fn a_panicking_page_is_reported_crashed_without_starving_its_siblings() {
    let mut pages: HashMap<u64, FakePage> = (0..8)
        .map(|page| (page, FakePage::new(page % 2 == 0)))
        .collect();
    for _ in 0..3 {
        advance_pages(&mut pages);
    }
    for page in pages.values() {
        assert_eq!(page.advances, 3);
        let expected: &[u32] = if page.panics {
            &[WEB_STATE_CRASHED]
        } else {
            &[]
        };
        assert_eq!(queued_codes(&page.mailbox), expected);
    }
}

#[test]
fn a_repeatedly_panicking_event_loop_backs_off_then_reports_every_page_crashed() {
    let pages: HashMap<u64, FakePage> = (0..2).map(|page| (page, FakePage::new(false))).collect();
    let mut guard = SpinGuard::default();
    let started = Instant::now();
    let mut attempts = Vec::new();
    for millisecond in 0..1_270u64 {
        let now = started + Duration::from_millis(millisecond);
        guard.spin(now, &pages, || {
            attempts.push(millisecond);
            panic!("the event loop panics on purpose");
        });
    }
    assert_eq!(attempts, [0, 10, 30, 70, 150, 310, 630]);
    assert!(pages
        .values()
        .all(|page| queued_codes(&page.mailbox).is_empty()));
    guard.spin(started + Duration::from_millis(1_270), &pages, || {
        panic!("the event loop panics on purpose")
    });
    for page in pages.values() {
        assert_eq!(queued_codes(&page.mailbox), [WEB_STATE_CRASHED]);
    }
}

#[test]
fn a_successful_spin_forgets_earlier_failures() {
    let pages: HashMap<u64, FakePage> = HashMap::from([(0, FakePage::new(false))]);
    let mut guard = SpinGuard::default();
    let mut now = Instant::now();
    let mut runs = 0;
    for round in 0..3 {
        for _ in 0..7 {
            now += Duration::from_secs(10);
            guard.spin(now, &pages, || panic!("the event loop panics on purpose"));
        }
        now += Duration::from_secs(10);
        guard.spin(now, &pages, || runs += 1);
        guard.spin(now, &pages, || runs += 1);
        assert_eq!(runs, (round + 1) * 2);
    }
    assert!(queued_codes(&pages[&0].mailbox).is_empty());
}
