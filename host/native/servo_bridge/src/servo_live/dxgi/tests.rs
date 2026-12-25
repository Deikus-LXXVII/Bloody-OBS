use super::{with_producer_gpu, SharedSurface};
use crate::backend::SurfaceRing;
use std::sync::Arc;
use std::time::{Duration, Instant};

const WIDTH: u32 = 64;
const HEIGHT: u32 = 32;
const PATIENCE: Duration = Duration::from_secs(10);
const PIXELS: [u8; (WIDTH * HEIGHT * 4) as usize] = [0x7f; (WIDTH * HEIGHT * 4) as usize];

fn record_without_submitting(surface: &SharedSurface) -> bool {
    with_producer_gpu(|gpu| surface.record_upload(gpu, &PIXELS)) == Some(true)
}

fn submit() {
    with_producer_gpu(|gpu| unsafe { gpu.context.Flush() }).expect("producer device");
}

fn await_idle(surface: &SharedSurface) {
    let started = Instant::now();
    while surface.in_use() {
        assert!(started.elapsed() < PATIENCE, "upload never completed");
        std::thread::yield_now();
    }
}

#[test]
fn a_surface_stays_in_use_until_the_gpu_finishes_its_upload() {
    let surface = Arc::new(SharedSurface::create(WIDTH, HEIGHT).expect("surface"));
    assert!(!surface.in_use());
    assert!(record_without_submitting(&surface));
    assert!(surface.in_use());
    let elsewhere = Arc::clone(&surface);
    assert!(std::thread::spawn(move || elsewhere.in_use())
        .join()
        .expect("observer"));
    submit();
    await_idle(&surface);
}

#[test]
fn the_ring_never_hands_out_a_slot_whose_upload_is_in_flight() {
    let mut ring = SurfaceRing::new(WIDTH, HEIGHT);
    let mut surfaces = Vec::new();
    while let Some(surface) = ring.publish(record_without_submitting) {
        surfaces.push(Arc::downgrade(&surface));
        assert!(surfaces.len() <= 4, "a pending slot was reused");
    }
    assert_eq!(surfaces.len(), 4);
    let oldest = surfaces[0]
        .upgrade()
        .expect("ring still holds slot 0")
        .descriptor()
        .handle;
    submit();
    for weak in &surfaces {
        let surface = weak.upgrade().expect("ring still holds slot");
        await_idle(&surface);
    }
    assert_eq!(
        ring.publish(|_| true)
            .map(|surface| surface.descriptor().handle),
        Some(oldest)
    );
}
