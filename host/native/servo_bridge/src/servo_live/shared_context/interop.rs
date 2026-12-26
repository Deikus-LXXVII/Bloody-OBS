use super::{context_attributes, CompletionStatus, GlContext};
use crate::backend::SurfaceRing;
use crate::servo_live::dxgi::{devices_host_adapter_first, with_producer_gpu, GlTexture, Gpu};
use crate::surface::SharedSurface;
use servo::{DeviceIntRect, DeviceIntSize};
use std::ffi::c_void;
use std::mem::ManuallyDrop;
use std::time::{Duration, Instant};
use surfman::wgl::device::NativeDevice;
use surfman::{Connection, Device, Error};
use windows::core::Interface;
use windows::Win32::Graphics::Direct3D11::ID3D11Device;

const COMPLETION_POLL_INTERVAL: Duration = Duration::from_millis(1);

type OpenInteropDevice = unsafe extern "system" fn(*mut c_void) -> *mut c_void;

thread_local! {
    static OPEN_INTEROP_DEVICE: Option<OpenInteropDevice> = load_open_interop_device();
}

fn adopt_device(device: &ID3D11Device, interop: *mut c_void) -> Result<Device, Error> {
    let native = NativeDevice {
        d3d11_device: device.as_raw().cast(),
        gl_dx_interop_device: interop.cast(),
    };
    unsafe { Connection::new()?.create_device_from_native_device(native) }
}

fn load_open_interop_device() -> Option<OpenInteropDevice> {
    let any_device = devices_host_adapter_first().next()?;
    let loader = ManuallyDrop::new(adopt_device(&any_device, std::ptr::null_mut()).ok()?);
    let descriptor = loader
        .create_context_descriptor(&context_attributes())
        .ok()?;
    let mut context = loader.create_context(&descriptor, None).ok()?;
    let address = loader
        .make_context_current(&context)
        .map(|()| loader.get_proc_address(&context, "wglDXOpenDeviceNV"));
    let _ = loader.destroy_context(&mut context);
    let address = address
        .ok()
        .filter(|address| !matches!(*address as isize, -1 | 0..=3))?;
    Some(unsafe { std::mem::transmute::<*const c_void, OpenInteropDevice>(address) })
}

fn open_device_among(candidates: impl Iterator<Item = ID3D11Device>) -> Result<Device, Error> {
    let open_interop_device = OPEN_INTEROP_DEVICE
        .with(|open| *open)
        .ok_or(Error::RequiredExtensionUnavailable)?;
    for device in candidates {
        let interop = unsafe { open_interop_device(device.as_raw()) };
        if !interop.is_null() {
            return adopt_device(&device, interop);
        }
    }
    Err(Error::DeviceOpenFailed)
}

pub fn open_device() -> Result<Device, Error> {
    open_device_among(devices_host_adapter_first())
}

pub struct Completion;

pub struct Presenter {
    gpu: Option<Gpu>,
    interop_available: bool,
    gl_texture: Option<GlTexture>,
}

impl Presenter {
    pub fn new(gl: &GlContext) -> Self {
        let native = gl.device.native_device().d3d11_device.cast();
        let gl_gpu = Gpu::on_host_adapter(unsafe { ID3D11Device::from_raw(native) });
        let interop_available = gl_gpu.is_some();
        if !interop_available {
            log::warn!("Servo renders on another adapter than the host; frames use CPU readback");
        }
        Self {
            gpu: gl_gpu.or_else(|| with_producer_gpu(Clone::clone)),
            interop_available,
            gl_texture: None,
        }
    }

    pub fn ring(width: u32, height: u32) -> SurfaceRing {
        SurfaceRing::new(width, height)
    }

    pub fn allocate(&mut self, _gl: &GlContext, width: u32, height: u32) -> Option<SharedSurface> {
        SharedSurface::create_on(self.gpu.as_ref()?, width, height)
    }

    pub fn attach(&mut self, gl: &GlContext, surface: &SharedSurface) -> bool {
        if gl.bound_framebuffer().is_some() {
            return true;
        }
        let descriptor = surface.descriptor();
        let Some(target) = gl.create_target(descriptor.w, descriptor.h) else {
            return false;
        };
        if let (true, Some(gpu)) = (self.interop_available, &self.gpu) {
            self.gl_texture = target
                .share_handle()
                .and_then(|handle| GlTexture::open(gpu, handle.cast()));
            self.interop_available = self.gl_texture.is_some();
        }
        gl.bind(target)
    }

    pub fn submit(&mut self, gl: &GlContext, surface: &SharedSurface) -> Option<Completion> {
        let recorded = self.copy_on_gpu(gl, surface) || Self::copy_on_cpu(gl, surface);
        if let Some(gpu) = &self.gpu {
            gpu.flush();
        }
        recorded.then_some(Completion)
    }

    fn copy_on_gpu(&mut self, gl: &GlContext, surface: &SharedSurface) -> bool {
        let Some(gl_texture) = &self.gl_texture else {
            return false;
        };
        let Some(target) = gl.unbind() else {
            return false;
        };
        let copied = surface.record_copy(gl_texture);
        let rebound = gl.bind(target);
        if !copied {
            log::warn!("The GL texture cannot be copied on the GPU; frames use CPU readback");
            self.interop_available = false;
        }
        if !copied || !rebound {
            self.gl_texture = None;
        }
        copied
    }

    fn copy_on_cpu(gl: &GlContext, surface: &SharedSurface) -> bool {
        let descriptor = surface.descriptor();
        let size = DeviceIntSize::new(descriptor.w as i32, descriptor.h as i32);
        gl.bound_framebuffer().is_some_and(|framebuffer| {
            let pixels = gl.read_rgba(framebuffer, DeviceIntRect::from_size(size));
            surface.record_upload(&pixels)
        })
    }

    pub fn status(
        _gl: &GlContext,
        _completion: &Completion,
        surface: &SharedSurface,
    ) -> CompletionStatus {
        surface.upload_status()
    }

    pub fn await_completion(
        _gl: &GlContext,
        _completion: &Completion,
        surface: &SharedSurface,
        deadline: Instant,
    ) -> CompletionStatus {
        loop {
            let status = surface.upload_status();
            if status != CompletionStatus::Pending || Instant::now() >= deadline {
                return status;
            }
            std::thread::sleep(COMPLETION_POLL_INTERVAL);
        }
    }

    pub fn dispose(_gl: &GlContext, _completion: Completion) {}

    pub fn discard_target(&mut self, _gl: &GlContext, _surface: &SharedSurface) {}

    pub fn read_rgba(&self, _gl: &GlContext, surface: &SharedSurface) -> Option<Vec<u8>> {
        surface.read_rgba()
    }

    pub fn release(&mut self, gl: &GlContext, _withheld: &[u64]) {
        self.gl_texture = None;
        if gl.bound_framebuffer().is_none() || gl.make_current().is_err() {
            return;
        }
        if let Some(target) = gl.unbind() {
            gl.discard(target);
        }
    }
}

#[cfg(test)]
#[path = "interop_tests.rs"]
mod tests;
