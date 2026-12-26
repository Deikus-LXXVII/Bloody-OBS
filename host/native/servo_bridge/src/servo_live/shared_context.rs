use crate::backend::SurfaceRing;
use crate::surface::SharedSurface;
use dpi::PhysicalSize;
use gleam::gl::{self, Gl};
use glow::NativeFramebuffer;
use servo::{DeviceIntRect, DeviceIntSize, RefreshDriver, RenderingContext, RgbaImage};
use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::sync::Arc;
use std::time::{Duration, Instant};
use surfman::{
    Adapter, Connection, Context, ContextAttributeFlags, ContextAttributes, Device, Error,
    GLVersion, Surface, SurfaceAccess, SurfaceType,
};

#[cfg_attr(target_os = "macos", path = "shared_context/iosurface.rs")]
#[cfg_attr(target_os = "windows", path = "shared_context/interop.rs")]
#[cfg_attr(
    not(any(target_os = "macos", target_os = "windows")),
    path = "shared_context/unsupported.rs"
)]
mod presenter;

#[cfg(target_os = "windows")]
use presenter::open_device;
use presenter::{Completion, Presenter};

const BYTES_PER_PIXEL: usize = 4;
const COMPLETION_TIMEOUT: Duration = Duration::from_secs(1);

fn context_attributes() -> ContextAttributes {
    ContextAttributes {
        flags: ContextAttributeFlags::ALPHA
            | ContextAttributeFlags::DEPTH
            | ContextAttributeFlags::STENCIL,
        version: GLVersion::new(3, 2),
    }
}

#[cfg(not(target_os = "windows"))]
fn open_device() -> Result<Device, Error> {
    let connection = Connection::new()?;
    connection.create_device(&connection.create_adapter()?)
}

pub struct GlContext {
    device: Device,
    context: RefCell<Context>,
    gleam: Rc<dyn Gl>,
    glow: Arc<glow::Context>,
}

#[cfg_attr(not(any(target_os = "macos", target_os = "windows")), allow(dead_code))]
impl GlContext {
    fn new() -> Result<Self, Error> {
        let device = open_device()?;
        let descriptor = device.create_context_descriptor(&context_attributes())?;
        let mut context = device.create_context(&descriptor, None)?;
        if let Err(error) = device.make_context_current(&context) {
            let _ = device.destroy_context(&mut context);
            return Err(error);
        }
        let symbol = |name: &str| device.get_proc_address(&context, name);
        let gleam = unsafe { gl::GlFns::load_with(symbol) };
        let glow = Arc::new(unsafe { glow::Context::from_loader_function(symbol) });
        Ok(Self {
            device,
            context: RefCell::new(context),
            gleam,
            glow,
        })
    }

    fn make_current(&self) -> Result<(), Error> {
        self.device.make_context_current(&self.context.borrow())
    }

    fn create_target(&self, width: u32, height: u32) -> Option<Surface> {
        let size = DeviceIntSize::new(width as i32, height as i32).to_untyped();
        self.device
            .create_surface(
                &self.context.borrow(),
                SurfaceAccess::GPUOnly,
                SurfaceType::Generic { size },
            )
            .ok()
    }

    fn bind(&self, target: Surface) -> bool {
        let bound = self
            .device
            .bind_surface_to_context(&mut self.context.borrow_mut(), target);
        match bound {
            Ok(()) => true,
            Err((_, target)) => {
                self.discard(target);
                false
            }
        }
    }

    fn unbind(&self) -> Option<Surface> {
        self.device
            .unbind_surface_from_context(&mut self.context.borrow_mut())
            .ok()
            .flatten()
    }

    fn discard(&self, mut target: Surface) {
        let destroyed = self.make_current().and_then(|()| {
            self.device
                .destroy_surface(&mut self.context.borrow_mut(), &mut target)
        });
        if destroyed.is_err() {
            std::mem::forget(target);
        }
    }

    fn bound_framebuffer(&self) -> Option<NativeFramebuffer> {
        self.device
            .context_surface_info(&self.context.borrow())
            .ok()??
            .framebuffer_object
    }

    fn read_rgba(&self, framebuffer: NativeFramebuffer, bounds: DeviceIntRect) -> Vec<u8> {
        self.gleam
            .bind_framebuffer(gl::READ_FRAMEBUFFER, framebuffer.0.get());
        self.gleam.read_pixels(
            bounds.min.x,
            bounds.min.y,
            bounds.width(),
            bounds.height(),
            gl::RGBA,
            gl::UNSIGNED_BYTE,
        )
    }
}

impl Drop for GlContext {
    fn drop(&mut self) {
        let _ = self.make_current();
        if let Some(target) = self.unbind() {
            self.discard(target);
        }
        let _ = self.device.destroy_context(self.context.get_mut());
    }
}

#[cfg_attr(not(any(target_os = "macos", target_os = "windows")), allow(dead_code))]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CompletionStatus {
    Pending,
    Complete,
    Lost,
}

impl CompletionStatus {
    pub fn frees_surface(self) -> bool {
        self == Self::Complete
    }
}

pub enum FrameProgress {
    Idle,
    InFlight,
    Finished(Arc<SharedSurface>, u64),
    Lost,
}

struct InFlightFrame {
    surface: Arc<SharedSurface>,
    completion: Completion,
    submitted_at: Instant,
    pts_ns: u64,
}

struct QuarantinedFrame {
    frame: InFlightFrame,
    last_status: CompletionStatus,
}

struct Frames {
    presenter: Presenter,
    ring: SurfaceRing,
    claimed: Option<Arc<SharedSurface>>,
    in_flight: Option<InFlightFrame>,
    stalled: Vec<InFlightFrame>,
    quarantined: Vec<QuarantinedFrame>,
}

impl Frames {
    fn retire_finished_stalls(&mut self, gl: &GlContext) {
        for frame in std::mem::take(&mut self.stalled) {
            match Presenter::status(gl, &frame.completion, &frame.surface) {
                CompletionStatus::Pending => self.stalled.push(frame),
                CompletionStatus::Lost => self.quarantine(frame, CompletionStatus::Lost),
                CompletionStatus::Complete => Presenter::dispose(gl, frame.completion),
            }
        }
        if self.claimed.is_none() {
            self.retire_finished_quarantine(gl);
        }
    }

    fn quarantine(&mut self, frame: InFlightFrame, last_status: CompletionStatus) {
        self.quarantined
            .push(QuarantinedFrame { frame, last_status });
    }

    fn retire_finished_quarantine(&mut self, gl: &GlContext) {
        for QuarantinedFrame { frame, last_status } in std::mem::take(&mut self.quarantined) {
            let status = match last_status {
                CompletionStatus::Lost => CompletionStatus::Lost,
                _ => Presenter::status(gl, &frame.completion, &frame.surface),
            };
            if !status.frees_surface() {
                self.quarantine(frame, status);
                continue;
            }
            Presenter::dispose(gl, frame.completion);
            if Arc::strong_count(&frame.surface) == 1 {
                self.presenter.discard_target(gl, &frame.surface);
            }
        }
    }

    fn take_submitted(&mut self) -> Vec<InFlightFrame> {
        let mut submitted = std::mem::take(&mut self.stalled);
        submitted.extend(self.in_flight.take());
        submitted
    }

    fn settle_submitted(&mut self, gl: &GlContext) {
        let deadline = Instant::now() + COMPLETION_TIMEOUT;
        for frame in self.take_submitted() {
            let status =
                Presenter::await_completion(gl, &frame.completion, &frame.surface, deadline);
            if status.frees_surface() {
                Presenter::dispose(gl, frame.completion);
            } else {
                self.quarantine(frame, status);
            }
        }
    }

    fn release(&mut self, gl: &GlContext, gl_is_current: bool) {
        self.claimed = None;
        if gl_is_current {
            self.settle_submitted(gl);
        } else {
            for frame in self.take_submitted() {
                self.quarantine(frame, CompletionStatus::Pending);
            }
        }
        self.ring.release();
        let withheld: Vec<u64> = self
            .quarantined
            .iter()
            .map(|quarantined| quarantined.frame.surface.descriptor().handle)
            .collect();
        if !withheld.is_empty() {
            log::warn!(
                "{} surfaces stay allocated until the GPU finishes with them",
                withheld.len()
            );
        }
        self.presenter.release(gl, &withheld);
    }
}

pub struct SharedRenderingContext {
    gl: GlContext,
    size: Cell<PhysicalSize<u32>>,
    refresh: Rc<dyn RefreshDriver>,
    frames: RefCell<Frames>,
}

impl SharedRenderingContext {
    pub fn new(size: PhysicalSize<u32>, refresh: Rc<dyn RefreshDriver>) -> Result<Self, Error> {
        let gl = GlContext::new()?;
        let presenter = Presenter::new(&gl);
        Ok(Self {
            gl,
            size: Cell::new(size),
            refresh,
            frames: RefCell::new(Frames {
                presenter,
                ring: Presenter::ring(size.width, size.height),
                claimed: None,
                in_flight: None,
                stalled: Vec::new(),
                quarantined: Vec::new(),
            }),
        })
    }

    pub fn claim(&self) -> bool {
        let frames = &mut *self.frames.borrow_mut();
        if self.gl.make_current().is_err() {
            return false;
        }
        if frames.claimed.is_some() {
            return true;
        }
        let presenter = &mut frames.presenter;
        let Some(surface) = frames
            .ring
            .claim(|width, height| presenter.allocate(&self.gl, width, height))
        else {
            return false;
        };
        if !presenter.attach(&self.gl, &surface) {
            frames.ring.evict(&surface);
            return false;
        }
        frames.claimed = Some(surface);
        true
    }

    pub fn submit(&self, pts_ns: u64) -> bool {
        let frames = &mut *self.frames.borrow_mut();
        let Some(surface) = frames.claimed.take() else {
            return false;
        };
        if self.gl.make_current().is_err() {
            return false;
        }
        let Some(completion) = frames.presenter.submit(&self.gl, &surface) else {
            return false;
        };
        frames.in_flight = Some(InFlightFrame {
            surface,
            completion,
            submitted_at: Instant::now(),
            pts_ns,
        });
        true
    }

    pub fn has_frame_in_flight(&self) -> bool {
        self.frames.borrow().in_flight.is_some()
    }

    pub fn poll(&self, now: Instant) -> FrameProgress {
        let frames = &mut *self.frames.borrow_mut();
        let current = self.gl.make_current().is_ok();
        if current {
            frames.retire_finished_stalls(&self.gl);
        }
        let Some(frame) = frames.in_flight.take() else {
            return FrameProgress::Idle;
        };
        let status = if current {
            Presenter::status(&self.gl, &frame.completion, &frame.surface)
        } else {
            CompletionStatus::Pending
        };
        if status == CompletionStatus::Pending {
            let waited = now.saturating_duration_since(frame.submitted_at);
            if current && waited < COMPLETION_TIMEOUT {
                frames.in_flight = Some(frame);
                return FrameProgress::InFlight;
            }
            log::warn!("The GPU did not finish a frame in time; the frame is dropped");
            frames.stalled.push(frame);
            return FrameProgress::Lost;
        }
        if !status.frees_surface() {
            frames.quarantine(frame, status);
            return FrameProgress::Lost;
        }
        Presenter::dispose(&self.gl, frame.completion);
        frames.ring.commit(&frame.surface);
        FrameProgress::Finished(frame.surface, frame.pts_ns)
    }

    pub fn read_latest_rgba(&self) -> Option<Vec<u8>> {
        let frames = self.frames.borrow();
        let latest = frames.ring.latest()?;
        self.gl.make_current().ok()?;
        frames.presenter.read_rgba(&self.gl, latest)
    }

    pub fn release_surfaces(&self) {
        let frames = &mut *self.frames.borrow_mut();
        let has_submitted = frames.in_flight.is_some() || !frames.stalled.is_empty();
        let gl_is_current = !has_submitted || self.gl.make_current().is_ok();
        frames.release(&self.gl, gl_is_current);
    }
}

impl Drop for SharedRenderingContext {
    fn drop(&mut self) {
        self.release_surfaces();
    }
}

impl RenderingContext for SharedRenderingContext {
    fn prepare_for_rendering(&self) {
        self.claim();
        let framebuffer = self
            .gl
            .bound_framebuffer()
            .map_or(0, |framebuffer| framebuffer.0.get());
        self.gl.gleam.bind_framebuffer(gl::FRAMEBUFFER, framebuffer);
    }

    fn read_to_image(&self, source_rectangle: DeviceIntRect) -> Option<RgbaImage> {
        let framebuffer = self.gl.bound_framebuffer()?;
        let bottom_up = self.gl.read_rgba(framebuffer, source_rectangle);
        let width = u32::try_from(source_rectangle.width()).ok()?;
        let height = u32::try_from(source_rectangle.height()).ok()?;
        let top_down = bottom_up
            .rchunks_exact((width as usize * BYTES_PER_PIXEL).max(1))
            .flatten()
            .copied()
            .collect();
        RgbaImage::from_raw(width, height, top_down)
    }

    fn size(&self) -> PhysicalSize<u32> {
        self.size.get()
    }

    fn resize(&self, size: PhysicalSize<u32>) {
        if size.width == 0 || size.height == 0 || size == self.size.get() {
            return;
        }
        self.release_surfaces();
        self.size.set(size);
        self.frames.borrow_mut().ring = Presenter::ring(size.width, size.height);
    }

    fn present(&self) {}

    fn make_current(&self) -> Result<(), Error> {
        self.gl.make_current()
    }

    fn gleam_gl_api(&self) -> Rc<dyn Gl> {
        self.gl.gleam.clone()
    }

    fn glow_gl_api(&self) -> Arc<glow::Context> {
        self.gl.glow.clone()
    }

    fn connection(&self) -> Option<Connection> {
        Some(self.gl.device.connection())
    }

    fn refresh_driver(&self) -> Option<Rc<dyn RefreshDriver>> {
        Some(self.refresh.clone())
    }

    fn adapter(&self) -> Option<Adapter> {
        Some(self.gl.device.adapter())
    }
}

#[cfg(all(test, target_os = "macos"))]
mod tests;
