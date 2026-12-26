use super::{CompletionStatus, GlContext};
use crate::backend::SurfaceRing;
use crate::surface::SharedSurface;
use glow::NativeFramebuffer;

pub type Completion = std::convert::Infallible;

pub struct Presenter;

impl Presenter {
    pub fn new(_gl: &GlContext) -> Self {
        Self
    }

    pub fn ring(width: u32, height: u32) -> SurfaceRing {
        SurfaceRing::new(width, height)
    }

    pub fn allocate(&mut self, _: &GlContext, _: u32, _: u32) -> Option<SharedSurface> {
        None
    }

    pub fn attach(&mut self, _: &GlContext, surface: &SharedSurface) -> bool {
        match *surface {}
    }

    pub fn submit(&mut self, _: &GlContext, surface: &SharedSurface) -> Option<Completion> {
        match *surface {}
    }

    pub fn status(_: &GlContext, _: &Completion, surface: &SharedSurface) -> CompletionStatus {
        match *surface {}
    }

    pub fn retire(_: &GlContext, completion: Completion) {
        match completion {}
    }

    pub fn framebuffer(&self, _: &GlContext, surface: &SharedSurface) -> Option<NativeFramebuffer> {
        match *surface {}
    }

    pub fn release(&mut self, _: &GlContext) {}
}
