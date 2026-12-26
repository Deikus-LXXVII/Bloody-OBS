use super::{CompletionStatus, GlContext};
use crate::backend::SurfaceRing;
use crate::surface::SharedSurface;
use gleam::gl;
use glow::{HasContext, NativeFramebuffer};
use surfman::Surface;

pub type Completion = glow::NativeFence;

pub struct Presenter {
    bound_handle: u64,
    unbound_targets: Vec<(u64, Surface)>,
}

impl Presenter {
    pub fn new(_gl: &GlContext) -> Self {
        Self {
            bound_handle: 0,
            unbound_targets: Vec::new(),
        }
    }

    pub fn ring(width: u32, height: u32) -> SurfaceRing {
        SurfaceRing::reusing_idle_surfaces(width, height)
    }

    pub fn allocate(&mut self, gl: &GlContext, width: u32, height: u32) -> Option<SharedSurface> {
        let target = gl.create_target(width, height)?;
        let native = gl.device.native_surface(&target);
        let io_surface = std::ptr::from_ref(&*native.0).cast_mut().cast();
        let shared = unsafe { SharedSurface::sharing_gl_target(io_surface, width, height) };
        self.unbound_targets
            .push((shared.descriptor().handle, target));
        Some(shared)
    }

    pub fn attach(&mut self, gl: &GlContext, surface: &SharedSurface) -> bool {
        self.detach(gl);
        let handle = surface.descriptor().handle;
        self.bound_handle = handle;
        self.unbound_targets
            .iter()
            .position(|(target, _)| *target == handle)
            .map(|index| self.unbound_targets.swap_remove(index).1)
            .is_some_and(|target| gl.bind(target))
    }

    pub fn submit(&mut self, gl: &GlContext, _surface: &SharedSurface) -> Option<Completion> {
        let fence = unsafe { gl.glow.fence_sync(glow::SYNC_GPU_COMMANDS_COMPLETE, 0) };
        self.detach(gl);
        fence.ok()
    }

    fn detach(&mut self, gl: &GlContext) {
        if let Some(target) = gl.unbind() {
            self.unbound_targets.push((self.bound_handle, target));
        }
    }

    pub fn status(
        gl: &GlContext,
        fence: &Completion,
        _surface: &SharedSurface,
    ) -> CompletionStatus {
        match unsafe { gl.glow.client_wait_sync(*fence, 0, 0) } {
            glow::ALREADY_SIGNALED | glow::CONDITION_SATISFIED => CompletionStatus::Complete,
            glow::TIMEOUT_EXPIRED => CompletionStatus::Pending,
            _ => CompletionStatus::Lost,
        }
    }

    pub fn retire(gl: &GlContext, fence: Completion) {
        unsafe { gl.glow.delete_sync(fence) };
    }

    pub fn framebuffer(
        &self,
        gl: &GlContext,
        surface: &SharedSurface,
    ) -> Option<NativeFramebuffer> {
        let handle = surface.descriptor().handle;
        self.unbound_targets
            .iter()
            .find(|(target, _)| *target == handle)
            .and_then(|(_, target)| gl.device.surface_info(target).framebuffer_object)
    }

    pub fn release(&mut self, gl: &GlContext) {
        self.detach(gl);
        if self.unbound_targets.is_empty() {
            return;
        }
        let placeholder = Self::draw_into_placeholder(gl);
        for (_, target) in self.unbound_targets.drain(..) {
            gl.discard(target);
        }
        if let Some(placeholder) = placeholder {
            gl.discard(placeholder);
        }
    }

    fn draw_into_placeholder(gl: &GlContext) -> Option<Surface> {
        gl.make_current().ok()?;
        let placeholder = gl.create_target(1, 1)?;
        let framebuffer = gl.device.surface_info(&placeholder).framebuffer_object;
        gl.gleam.bind_framebuffer(
            gl::FRAMEBUFFER,
            framebuffer.map_or(0, |framebuffer| framebuffer.0.get()),
        );
        gl.gleam.disable(gl::SCISSOR_TEST);
        gl.gleam.clear(gl::COLOR_BUFFER_BIT);
        gl.gleam.flush();
        Some(placeholder)
    }
}
