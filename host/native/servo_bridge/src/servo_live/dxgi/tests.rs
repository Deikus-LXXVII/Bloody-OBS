use super::{
    create_gpu, polled_status, read_shared_texture, texture_description, with_producer_gpu,
    GlTexture, Gpu, SharedSurface,
};
use crate::backend::SurfaceRing;
use crate::servo_live::shared_context::CompletionStatus;
use std::sync::Arc;
use std::time::{Duration, Instant};
use windows::core::{IUnknown, Interface};
use windows::Win32::Graphics::Direct3D11::{
    D3D11_RESOURCE_MISC_SHARED_KEYEDMUTEX, D3D11_TEXTURE2D_DESC,
};
use windows::Win32::Graphics::Dxgi::IDXGIResource;

const WIDTH: u32 = 64;
const HEIGHT: u32 = 32;
const PATIENCE: Duration = Duration::from_secs(10);
const PIXELS: [u8; (WIDTH * HEIGHT * 4) as usize] = [0x7f; (WIDTH * HEIGHT * 4) as usize];

fn record_without_submitting(surface: &SharedSurface) -> bool {
    surface.record_upload(&PIXELS)
}

fn submit() {
    with_producer_gpu(|gpu| gpu.flush()).expect("producer device");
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
    for weak in &surfaces {
        assert_eq!(weak.strong_count(), 1, "only the ring may own a slot");
        assert!(weak.upgrade().expect("ring still holds slot").in_use());
    }
    assert!(ring.publish(record_without_submitting).is_none());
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
    assert!(surfaces.iter().all(|weak| weak.strong_count() == 1));
    assert_eq!(
        ring.publish(|_| true)
            .map(|surface| surface.descriptor().handle),
        Some(oldest)
    );
}

#[test]
fn a_copied_gl_texture_reaches_the_shared_surface_and_reports_completion() {
    let gpu = with_producer_gpu(Clone::clone).expect("producer device");
    let source = keyed_texture(&gpu);
    let surface = SharedSurface::create_on(&gpu, WIDTH, HEIGHT).expect("surface");
    assert!(surface.record_copy(&source));
    assert!(!surface.record_copy(&source));
    gpu.flush();
    await_idle(&surface);
    assert_eq!(surface.upload_status(), CompletionStatus::Complete);
    assert_eq!(read_shared_texture(&surface.descriptor()), PIXELS);
}

#[test]
fn a_copy_is_refused_while_another_device_owns_the_gl_texture() {
    let gpu = with_producer_gpu(Clone::clone).expect("producer device");
    let source = keyed_texture(&gpu);
    let shared = unsafe {
        source
            .texture
            .cast::<IDXGIResource>()
            .expect("DXGI resource")
            .GetSharedHandle()
    }
    .expect("share handle");
    let elsewhere = create_gpu().expect("second device");
    let contender = GlTexture::open(&elsewhere, shared.0).expect("shared texture");
    let surface = SharedSurface::create_on(&gpu, WIDTH, HEIGHT).expect("surface");
    assert!(contender.while_acquired(|| assert!(!surface.record_copy(&source))));
    assert!(!surface.in_use());
    assert!(surface.record_copy(&source));
}

fn keyed_texture(gpu: &Gpu) -> GlTexture {
    let description = D3D11_TEXTURE2D_DESC {
        MiscFlags: D3D11_RESOURCE_MISC_SHARED_KEYEDMUTEX.0 as u32,
        ..texture_description(WIDTH, HEIGHT)
    };
    let mut texture = None;
    unsafe {
        gpu.device
            .CreateTexture2D(&description, None, Some(&mut texture))
    }
    .expect("keyed texture");
    let texture = texture.expect("keyed texture");
    let mutex = texture.cast().expect("keyed mutex");
    let source = GlTexture { texture, mutex };
    assert!(source.while_acquired(|| unsafe {
        gpu.context.UpdateSubresource(
            &source.texture,
            0,
            None,
            PIXELS.as_ptr().cast(),
            WIDTH * 4,
            0,
        );
    }));
    source
}

fn reference_count(texture: &IUnknown) -> u32 {
    unsafe {
        (Interface::vtable(texture).AddRef)(texture.as_raw());
        (Interface::vtable(texture).Release)(texture.as_raw())
    }
}

#[test]
fn a_surface_dropped_during_its_upload_keeps_its_texture() {
    for busy in [true, false] {
        let surface = SharedSurface::create(WIDTH, HEIGHT).expect("surface");
        assert!(record_without_submitting(&surface));
        if !busy {
            submit();
            await_idle(&surface);
        }
        let texture: IUnknown = surface.texture.cast().expect("texture identity");
        let held = reference_count(&texture);
        drop(surface);
        assert_eq!(reference_count(&texture) == held, busy);
    }
}

#[test]
fn a_failed_completion_query_never_frees_the_surface() {
    let failure = || Err(windows::Win32::Foundation::E_FAIL.into());
    for finished in [false, true] {
        assert_eq!(polled_status(failure(), finished), CompletionStatus::Lost);
    }
    assert_eq!(polled_status(Ok(()), false), CompletionStatus::Pending);
    assert_eq!(polled_status(Ok(()), true), CompletionStatus::Complete);
}

#[test]
fn a_committed_surface_reads_back_its_own_pixels_while_the_next_one_is_written() {
    let next_pixels = PIXELS.map(|channel| channel ^ 0xff);
    let committed = SharedSurface::create(WIDTH, HEIGHT).expect("surface");
    assert!(record_without_submitting(&committed));
    submit();
    await_idle(&committed);
    let next = SharedSurface::create(WIDTH, HEIGHT).expect("surface");
    assert!(next.record_upload(&next_pixels));
    assert_eq!(committed.read_rgba().expect("staging copy"), PIXELS);
    assert_eq!(next.read_rgba().expect("staging copy"), next_pixels);
}
