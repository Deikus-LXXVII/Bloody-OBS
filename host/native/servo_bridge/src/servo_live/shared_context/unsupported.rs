use super::{CompletionStatus, GlContext};
use crate::backend::SurfaceRing;
use crate::surface::SharedSurface;
use std::time::Instant;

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

    pub fn await_completion(
        _: &GlContext,
        completion: &Completion,
        _: &SharedSurface,
        _: Instant,
    ) -> CompletionStatus {
        match *completion {}
    }

    pub fn dispose(_: &GlContext, completion: Completion) {
        match completion {}
    }

    pub fn discard_target(&mut self, _: &GlContext, surface: &SharedSurface) {
        match *surface {}
    }

    pub fn read_rgba(&self, _: &GlContext, surface: &SharedSurface) -> Option<Vec<u8>> {
        match *surface {}
    }

    pub fn release(&mut self, _: &GlContext, _: &[u64]) {}
}
