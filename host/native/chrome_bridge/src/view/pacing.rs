use std::time::{Duration, Instant};

const DISPLAY_FRAMES_PER_SECOND: u32 = 60;
const FRAMES_BEFORE_THINNING: u32 = 8;
const MINIMUM_QUIET: Duration = Duration::from_millis(150);
const QUIET_PERIODS: u32 = 3;

pub struct CapturePacer {
    step: u32,
    quiet: Duration,
    burst: u32,
    last_frame: Option<Instant>,
    thinned: bool,
}

impl CapturePacer {
    pub fn new(frames_per_second: u32) -> Self {
        let period = Duration::from_secs(1) / frames_per_second;
        Self {
            step: (DISPLAY_FRAMES_PER_SECOND / frames_per_second).max(1),
            quiet: (period * QUIET_PERIODS).max(MINIMUM_QUIET),
            burst: 0,
            last_frame: None,
            thinned: false,
        }
    }

    pub fn every_nth_frame(&self) -> u32 {
        if self.thinned {
            self.step
        } else {
            1
        }
    }

    pub fn observe_frame(&mut self, now: Instant) -> bool {
        let continues = self
            .last_frame
            .is_some_and(|last| now.saturating_duration_since(last) < self.quiet);
        self.burst = if continues {
            self.burst.saturating_add(1)
        } else {
            1
        };
        self.last_frame = Some(now);
        let thins = !self.thinned && self.step > 1 && self.burst >= FRAMES_BEFORE_THINNING;
        self.thinned |= thins;
        thins
    }

    pub fn resync_due(&self) -> Option<Instant> {
        let may_have_missed_frames = self.thinned || self.burst > 1;
        self.last_frame
            .filter(|_| may_have_missed_frames)
            .map(|last| last + self.quiet)
    }

    pub fn reset(&mut self) {
        self.burst = 0;
        self.last_frame = None;
        self.thinned = false;
    }
}
