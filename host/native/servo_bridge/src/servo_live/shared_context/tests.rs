use super::{
    CompletionStatus, FrameProgress, Presenter, SharedRenderingContext, COMPLETION_TIMEOUT,
};
use crate::abi::{SURFACE_FLAG_FLIP_Y, SURFACE_FLAG_PREMULTIPLIED_ALPHA, SURFACE_FORMAT_BGRA8};
use crate::servo_live::HostRefreshDriver;
use crate::surface::SharedSurface;
use crate::test_harness::{read_surface, surface_is_alive};
use dpi::PhysicalSize;
use gleam::gl;
use glow::HasContext;
use servo::{DeviceIntRect, DeviceIntSize, RenderingContext};
use std::collections::BTreeSet;
use std::rc::Rc;
use std::sync::Arc;
use std::time::{Duration, Instant};

const WIDTH: u32 = 62;
const HEIGHT: u32 = 34;
const PATIENCE: Duration = Duration::from_secs(10);
const TOP_BGRA: [u8; 4] = [0, 0, 255, 255];
const BOTTOM_BGRA: [u8; 4] = [128, 0, 0, 128];

fn context() -> SharedRenderingContext {
    let refresh = Rc::new(HostRefreshDriver::default());
    SharedRenderingContext::new(PhysicalSize::new(WIDTH, HEIGHT), refresh).expect("GL context")
}

fn paint_bottom_half(context: &SharedRenderingContext) {
    context.make_current().expect("current context");
    context.prepare_for_rendering();
    let size = context.size();
    let gl = context.gleam_gl_api();
    gl.disable(gl::SCISSOR_TEST);
    gl.clear_color(1.0, 0.0, 0.0, 1.0);
    gl.clear(gl::COLOR_BUFFER_BIT);
    gl.enable(gl::SCISSOR_TEST);
    gl.scissor(0, 0, size.width as i32, size.height as i32 / 2);
    gl.clear_color(0.0, 0.0, 128.0 / 255.0, 128.0 / 255.0);
    gl.clear(gl::COLOR_BUFFER_BIT);
    gl.disable(gl::SCISSOR_TEST);
    assert_eq!(gl.get_error(), gl::NO_ERROR);
}

fn finish(context: &SharedRenderingContext) -> (Arc<SharedSurface>, u64) {
    let started = Instant::now();
    loop {
        match context.poll(Instant::now()) {
            FrameProgress::Finished(surface, pts_ns) => return (surface, pts_ns),
            FrameProgress::InFlight => {
                assert!(started.elapsed() < PATIENCE, "the GPU never finished");
                std::thread::yield_now();
            }
            FrameProgress::Idle | FrameProgress::Lost => panic!("the frame was lost"),
        }
    }
}

fn render(context: &SharedRenderingContext) -> Arc<SharedSurface> {
    assert!(context.claim());
    paint_bottom_half(context);
    assert!(context.submit(0));
    finish(context).0
}

fn await_freed(handles: &[u64]) {
    let started = Instant::now();
    while handles.iter().any(|handle| surface_is_alive(*handle)) {
        assert!(started.elapsed() < PATIENCE, "a surface was never freed");
        std::thread::yield_now();
    }
}

#[test]
fn a_frame_is_shared_as_the_bottom_up_surface_it_was_drawn_into() {
    let context = context();
    assert!(context.claim());
    paint_bottom_half(&context);
    let bounds = DeviceIntRect::from_size(DeviceIntSize::new(WIDTH as i32, HEIGHT as i32));
    let image = context.read_to_image(bounds).expect("back buffer");
    assert_eq!(image.get_pixel(0, 0).0, [255, 0, 0, 255]);
    assert_eq!(image.get_pixel(0, HEIGHT - 1).0, [0, 0, 128, 128]);

    assert!(context.submit(77));
    assert!(context.has_frame_in_flight());
    let (surface, pts_ns) = finish(&context);
    assert!(!context.has_frame_in_flight());
    assert_eq!(pts_ns, 77);
    let descriptor = surface.descriptor();
    assert_eq!((descriptor.w, descriptor.h), (WIDTH, HEIGHT));
    assert_eq!(descriptor.format, SURFACE_FORMAT_BGRA8);
    assert_eq!(
        descriptor.flags,
        SURFACE_FLAG_PREMULTIPLIED_ALPHA | SURFACE_FLAG_FLIP_Y
    );
    let pixels = read_surface(&descriptor);
    assert_eq!(pixels[..4], BOTTOM_BGRA);
    assert_eq!(pixels[pixels.len() - 4..], TOP_BGRA);
}

#[test]
fn an_idle_surface_is_reused_before_another_is_allocated() {
    let context = context();
    let handles: Vec<u64> = (0..8)
        .map(|_| render(&context).descriptor().handle)
        .collect();
    assert!(handles.windows(2).all(|pair| pair[0] != pair[1]));
    assert_eq!(handles.iter().collect::<BTreeSet<_>>().len(), 2);
}

#[test]
fn a_stalled_consumer_is_noticed_before_anything_is_painted() {
    let context = context();
    let mut held: Vec<_> = (0..4).map(|_| render(&context)).collect();
    assert!(!context.claim());
    assert!(!context.submit(0));
    let freed = held.remove(0).descriptor().handle;
    assert_eq!(render(&context).descriptor().handle, freed);
}

#[test]
fn releasing_surfaces_frees_them_and_rendering_can_resume() {
    let context = context();
    let handles: Vec<u64> = {
        let surfaces: Vec<_> = (0..3).map(|_| render(&context)).collect();
        surfaces
            .iter()
            .map(|surface| surface.descriptor().handle)
            .collect()
    };
    assert!(handles.iter().all(|handle| surface_is_alive(*handle)));
    assert!(context.claim());
    paint_bottom_half(&context);
    assert!(context.submit(0));
    context.release_surfaces();
    context.release_surfaces();
    assert!(!context.has_frame_in_flight());
    assert!(context.read_latest_rgba().is_none());
    await_freed(&handles);
    let resumed = render(&context);
    assert_eq!(read_surface(&resumed.descriptor())[..4], BOTTOM_BGRA);
}

#[test]
fn a_surface_outlives_its_context_while_a_consumer_holds_it() {
    let context = context();
    let surface = render(&context);
    drop(context);
    assert_eq!(read_surface(&surface.descriptor())[..4], BOTTOM_BGRA);
    let handle = surface.descriptor().handle;
    std::thread::spawn(move || drop(surface))
        .join()
        .expect("consumer");
    await_freed(&[handle]);
}

#[test]
fn the_latest_frame_is_read_back_only_on_request() {
    let context = context();
    assert!(context.read_latest_rgba().is_none());
    render(&context);
    let pixels = context.read_latest_rgba().expect("latest frame");
    assert_eq!(pixels.len(), (WIDTH * HEIGHT * 4) as usize);
    assert_eq!(pixels[..4], [0, 0, 128, 128]);
    assert_eq!(pixels[pixels.len() - 4..], [255, 0, 0, 255]);
}

#[test]
fn resizing_replaces_the_surfaces() {
    let context = context();
    let before = render(&context).descriptor().handle;
    context.resize(PhysicalSize::new(WIDTH * 2, HEIGHT * 2));
    await_freed(&[before]);
    let after = render(&context).descriptor();
    assert_eq!((after.w, after.h), (WIDTH * 2, HEIGHT * 2));
    context.resize(PhysicalSize::new(0, HEIGHT));
    assert_eq!(context.size(), PhysicalSize::new(WIDTH * 2, HEIGHT * 2));
}

#[test]
fn releasing_one_context_leaves_the_others_intact() {
    let (first, second) = (context(), context());
    let kept = render(&second);
    render(&first);
    second.make_current().expect("current context");
    first.release_surfaces();
    drop(first);
    assert_eq!(read_surface(&kept.descriptor())[..4], BOTTOM_BGRA);
    let next = render(&second);
    assert_eq!(read_surface(&next.descriptor())[..4], BOTTOM_BGRA);
}

#[test]
fn a_poll_never_reports_a_frame_that_was_not_submitted() {
    let context = context();
    let later = Instant::now() + COMPLETION_TIMEOUT;
    assert!(matches!(context.poll(later), FrameProgress::Idle));
    assert!(!context.submit(0));
}

fn replace_fence_with_an_unsubmitted_one(context: &SharedRenderingContext) -> u64 {
    context.make_current().expect("current context");
    let mut frames = context.frames.borrow_mut();
    let frame = frames.in_flight.as_mut().expect("frame in flight");
    let deadline = Instant::now() + PATIENCE;
    assert_eq!(
        Presenter::await_completion(&context.gl, &frame.completion, &frame.surface, deadline),
        CompletionStatus::Complete
    );
    Presenter::dispose(&context.gl, frame.completion);
    let glow = context.glow_gl_api();
    frame.completion =
        unsafe { glow.fence_sync(glow::SYNC_GPU_COMMANDS_COMPLETE, 0) }.expect("fence");
    frame.surface.descriptor().handle
}

#[test]
fn a_stalled_surface_is_withheld_until_the_gpu_finishes_with_it() {
    let context = context();
    render(&context);
    assert!(context.claim());
    paint_bottom_half(&context);
    assert!(context.submit(0));
    let busy = replace_fence_with_an_unsubmitted_one(&context);
    assert!(matches!(
        context.poll(Instant::now()),
        FrameProgress::InFlight
    ));
    let later = Instant::now() + COMPLETION_TIMEOUT;
    assert!(matches!(context.poll(later), FrameProgress::Lost));
    assert!(!context.has_frame_in_flight());
    assert!(surface_is_alive(busy));
    assert_eq!(context.frames.borrow().stalled.len(), 1);
    assert!(context.claim());
    let claimed = |context: &SharedRenderingContext| {
        let frames = context.frames.borrow();
        frames
            .claimed
            .as_ref()
            .map(|surface| surface.descriptor().handle)
    };
    assert_ne!(claimed(&context), Some(busy));
    paint_bottom_half(&context);
    assert!(context.submit(0));
    finish(&context);
    context.gleam_gl_api().finish();
    assert!(matches!(context.poll(later), FrameProgress::Idle));
    assert!(context.frames.borrow().stalled.is_empty());
    let handles: Vec<u64> = (0..3)
        .map(|_| render(&context).descriptor().handle)
        .collect();
    assert!(handles.contains(&busy));
}

#[test]
fn releasing_waits_for_submitted_work_even_when_its_fence_was_never_flushed() {
    let context = context();
    assert!(context.claim());
    paint_bottom_half(&context);
    assert!(context.submit(0));
    let busy = replace_fence_with_an_unsubmitted_one(&context);
    let glow = context.glow_gl_api();
    let last_fence =
        unsafe { glow.fence_sync(glow::SYNC_GPU_COMMANDS_COMPLETE, 0) }.expect("fence");
    let witness = {
        let mut frames = context.frames.borrow_mut();
        let frame = frames.in_flight.as_mut().expect("frame in flight");
        std::mem::replace(&mut frame.completion, last_fence)
    };
    {
        let mut frames = context.frames.borrow_mut();
        frames.settle_submitted(&context.gl);
        let surface = frames.ring.claim(|_, _| None).expect("settled surface");
        assert_eq!(surface.descriptor().handle, busy);
        assert_eq!(
            Presenter::status(&context.gl, &witness, &surface),
            CompletionStatus::Complete
        );
    }
    unsafe { glow.delete_sync(witness) };
    context.release_surfaces();
    await_freed(&[busy]);
}

fn lose_the_fence(context: &SharedRenderingContext) -> u64 {
    context.make_current().expect("current context");
    let mut frames = context.frames.borrow_mut();
    let frame = frames.in_flight.as_mut().expect("frame in flight");
    Presenter::dispose(&context.gl, frame.completion);
    assert_eq!(
        Presenter::status(&context.gl, &frame.completion, &frame.surface),
        CompletionStatus::Lost
    );
    frame.surface.descriptor().handle
}

fn submit_frame(context: &SharedRenderingContext) {
    assert!(context.claim());
    paint_bottom_half(context);
    assert!(context.submit(0));
}

fn quarantined(context: &SharedRenderingContext) -> Vec<u64> {
    let frames = context.frames.borrow();
    let handles = frames
        .quarantined
        .iter()
        .map(|quarantined| quarantined.frame.surface.descriptor().handle);
    handles.collect()
}

#[test]
fn releasing_quarantines_a_surface_the_gpu_never_reports_finished() {
    let context = context();
    let idle = render(&context).descriptor().handle;
    submit_frame(&context);
    let busy = lose_the_fence(&context);
    let started = Instant::now();
    context.release_surfaces();
    assert!(started.elapsed() < COMPLETION_TIMEOUT * 3);
    await_freed(&[idle]);
    assert!(surface_is_alive(busy));
    assert_eq!(quarantined(&context), [busy]);
    context.release_surfaces();
    assert_eq!(quarantined(&context), [busy]);
    assert!((0..6).all(|_| render(&context).descriptor().handle != busy));
    assert!(surface_is_alive(busy));
    drop(context);
}

#[test]
fn a_lost_frame_is_quarantined_while_rendering_continues() {
    let context = context();
    submit_frame(&context);
    let busy = lose_the_fence(&context);
    assert!(matches!(context.poll(Instant::now()), FrameProgress::Lost));
    assert_eq!(quarantined(&context), [busy]);
    assert!((0..6).all(|_| render(&context).descriptor().handle != busy));
}

#[test]
fn releasing_without_a_current_context_keeps_submitted_surfaces_until_they_finish() {
    let context = context();
    submit_frame(&context);
    let busy = replace_fence_with_an_unsubmitted_one(&context);
    context.frames.borrow_mut().release(&context.gl, false);
    assert!(!context.has_frame_in_flight());
    assert_eq!(quarantined(&context), [busy]);
    assert!(surface_is_alive(busy));
    assert_eq!(context.frames.borrow().presenter.unbound_targets.len(), 1);
    context.make_current().expect("current context");
    context.gleam_gl_api().finish();
    assert!(matches!(context.poll(Instant::now()), FrameProgress::Idle));
    assert!(quarantined(&context).is_empty());
    assert!(context.frames.borrow().presenter.unbound_targets.is_empty());
    await_freed(&[busy]);
}

#[test]
fn only_a_completed_frame_frees_its_surface() {
    assert!(CompletionStatus::Complete.frees_surface());
    assert!(!CompletionStatus::Pending.frees_surface());
    assert!(!CompletionStatus::Lost.frees_surface());
}

#[test]
fn a_surface_that_cannot_be_attached_is_replaced() {
    let (context, stranger) = (context(), context());
    let first = render(&context).descriptor().handle;
    render(&context);
    let foreign = stranger.gl.create_target(WIDTH, HEIGHT).expect("target");
    let displaced = {
        let mut frames = context.frames.borrow_mut();
        let target = frames
            .presenter
            .unbound_targets
            .iter_mut()
            .find(|(handle, _)| *handle == first)
            .expect("idle target");
        std::mem::replace(&mut target.1, foreign)
    };
    context.gl.discard(displaced);
    assert!(!context.claim());
    assert_eq!(context.frames.borrow().presenter.unbound_targets.len(), 1);
    for _ in 0..4 {
        let surface = render(&context);
        assert_eq!(read_surface(&surface.descriptor())[..4], BOTTOM_BGRA);
    }
    assert_eq!(context.frames.borrow().presenter.unbound_targets.len(), 2);
}

#[test]
fn the_latest_frame_stays_readable_while_the_next_one_is_painted() {
    let context = context();
    render(&context);
    let published = context.read_latest_rgba().expect("latest frame");
    assert!(context.claim());
    context.prepare_for_rendering();
    let gl = context.gleam_gl_api();
    gl.clear_color(0.0, 1.0, 0.0, 1.0);
    gl.clear(gl::COLOR_BUFFER_BIT);
    assert_eq!(context.read_latest_rgba().as_ref(), Some(&published));
    assert!(context.submit(0));
    assert_eq!(context.read_latest_rgba().as_ref(), Some(&published));
    finish(&context);
    let next = context.read_latest_rgba().expect("latest frame");
    assert_eq!(next[..4], [0, 255, 0, 255]);
}

#[test]
fn preparing_a_claimed_frame_restores_its_own_gl_context() {
    let (first, second) = (context(), context());
    assert!(first.claim());
    assert!(second.claim());
    first.prepare_for_rendering();
    let gl = first.gleam_gl_api();
    gl.clear_color(0.0, 1.0, 0.0, 1.0);
    gl.clear(gl::COLOR_BUFFER_BIT);
    assert!(first.submit(0));
    let (surface, _) = finish(&first);
    assert_eq!(read_surface(&surface.descriptor())[..4], [0, 255, 0, 255]);
}
