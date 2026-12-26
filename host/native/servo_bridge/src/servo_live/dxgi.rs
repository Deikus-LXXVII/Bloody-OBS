use crate::abi::{
    BhSurface, BH_IMAGE_RGBA8, BH_SURFACE_DXGI_NT_HANDLE, SURFACE_FLAG_FLIP_Y,
    SURFACE_FLAG_PREMULTIPLIED_ALPHA,
};
use crate::servo_live::shared_context::CompletionStatus;
use std::cmp::Reverse;
use std::ffi::c_void;
use std::mem::ManuallyDrop;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread::ThreadId;
use windows::core::{Interface, BOOL, PCWSTR};
use windows::Win32::Foundation::{CloseHandle, HANDLE, HMODULE, LUID, S_OK};
use windows::Win32::Graphics::Direct3D::D3D_DRIVER_TYPE_UNKNOWN;
use windows::Win32::Graphics::Direct3D11::{
    D3D11CreateDevice, ID3D11Device, ID3D11DeviceContext, ID3D11Query, ID3D11Texture2D,
    D3D11_ASYNC_GETDATA_DONOTFLUSH, D3D11_BIND_RENDER_TARGET, D3D11_BIND_SHADER_RESOURCE,
    D3D11_CPU_ACCESS_READ, D3D11_CREATE_DEVICE_BGRA_SUPPORT, D3D11_MAPPED_SUBRESOURCE,
    D3D11_MAP_READ, D3D11_QUERY_DESC, D3D11_QUERY_EVENT, D3D11_RESOURCE_MISC_SHARED,
    D3D11_RESOURCE_MISC_SHARED_NTHANDLE, D3D11_SDK_VERSION, D3D11_TEXTURE2D_DESC,
    D3D11_USAGE_DEFAULT, D3D11_USAGE_STAGING,
};
use windows::Win32::Graphics::Dxgi::Common::{DXGI_FORMAT_R8G8B8A8_UNORM, DXGI_SAMPLE_DESC};
use windows::Win32::Graphics::Dxgi::{
    CreateDXGIFactory1, IDXGIAdapter1, IDXGIDevice, IDXGIFactory1, IDXGIKeyedMutex, IDXGIResource1,
    DXGI_ADAPTER_FLAG_SOFTWARE, DXGI_SHARED_RESOURCE_READ,
};

const BYTES_PER_PIXEL: u32 = 4;
const GETDATA_MAY_FLUSH: u32 = 0;
const GL_MUTEX_KEY: u64 = 0;
const GL_MUTEX_TIMEOUT_MS: u32 = 100;

#[derive(Clone)]
pub struct Gpu {
    device: ID3D11Device,
    context: ID3D11DeviceContext,
}

impl Gpu {
    pub fn on_host_adapter(device: ID3D11Device) -> Option<Self> {
        let adapter = unsafe { device.cast::<IDXGIDevice>().ok()?.GetAdapter() }.ok()?;
        let gl_adapter = unsafe { adapter.GetDesc() }.ok()?.AdapterLuid;
        let host_adapter = unsafe { primary_adapter()?.GetDesc1() }.ok()?.AdapterLuid;
        if !same_adapter(gl_adapter, host_adapter) {
            return None;
        }
        let context = unsafe { device.GetImmediateContext() }.ok()?;
        Some(Self { device, context })
    }

    pub fn flush(&self) {
        unsafe { self.context.Flush() };
    }
}

fn same_adapter(left: LUID, right: LUID) -> bool {
    (left.LowPart, left.HighPart) == (right.LowPart, right.HighPart)
}

pub struct GlTexture {
    texture: ID3D11Texture2D,
    mutex: IDXGIKeyedMutex,
}

impl GlTexture {
    pub fn open(gpu: &Gpu, share_handle: *mut c_void) -> Option<Self> {
        let mut opened: Option<ID3D11Texture2D> = None;
        unsafe {
            gpu.device
                .OpenSharedResource(HANDLE(share_handle), &mut opened)
        }
        .ok()?;
        let texture = opened?;
        let mutex = texture.cast().ok()?;
        Some(Self { texture, mutex })
    }

    fn while_acquired(&self, operation: impl FnOnce()) -> bool {
        let acquired = unsafe {
            (Interface::vtable(&self.mutex).AcquireSync)(
                self.mutex.as_raw(),
                GL_MUTEX_KEY,
                GL_MUTEX_TIMEOUT_MS,
            )
        };
        if acquired != S_OK {
            return false;
        }
        operation();
        unsafe { self.mutex.ReleaseSync(GL_MUTEX_KEY) }.is_ok()
    }
}

fn hardware_adapters() -> Vec<IDXGIAdapter1> {
    let Ok(factory) = (unsafe { CreateDXGIFactory1::<IDXGIFactory1>() }) else {
        return Vec::new();
    };
    let mut adapters: Vec<(usize, IDXGIAdapter1)> = (0..)
        .map_while(|index| unsafe { factory.EnumAdapters1(index) }.ok())
        .filter_map(|adapter| {
            let description = unsafe { adapter.GetDesc1() }.ok()?;
            let software = description.Flags & DXGI_ADAPTER_FLAG_SOFTWARE.0 as u32 != 0;
            (!software).then_some((description.DedicatedVideoMemory, adapter))
        })
        .collect();
    adapters.sort_by_key(|(video_memory, _)| Reverse(*video_memory));
    adapters.into_iter().map(|(_, adapter)| adapter).collect()
}

fn primary_adapter() -> Option<IDXGIAdapter1> {
    hardware_adapters().into_iter().next()
}

pub fn devices_host_adapter_first() -> impl DoubleEndedIterator<Item = ID3D11Device> {
    hardware_adapters()
        .into_iter()
        .filter_map(|adapter| create_gpu_on(&adapter))
        .map(|gpu| gpu.device)
}

fn create_gpu() -> Option<Gpu> {
    create_gpu_on(&primary_adapter()?)
}

fn create_gpu_on(adapter: &IDXGIAdapter1) -> Option<Gpu> {
    let mut device = None;
    let mut context = None;
    unsafe {
        D3D11CreateDevice(
            adapter,
            D3D_DRIVER_TYPE_UNKNOWN,
            HMODULE::default(),
            D3D11_CREATE_DEVICE_BGRA_SUPPORT,
            None,
            D3D11_SDK_VERSION,
            Some(&mut device),
            None,
            Some(&mut context),
        )
    }
    .ok()?;
    Some(Gpu {
        device: device?,
        context: context?,
    })
}

fn create_event_query(device: &ID3D11Device) -> Option<ID3D11Query> {
    let description = D3D11_QUERY_DESC {
        Query: D3D11_QUERY_EVENT,
        MiscFlags: 0,
    };
    let mut query = None;
    unsafe { device.CreateQuery(&description, Some(&mut query)) }.ok()?;
    query
}

thread_local! {
    static GPU: Option<ManuallyDrop<Gpu>> = create_gpu().map(ManuallyDrop::new);
}

pub fn with_producer_gpu<T>(operation: impl FnOnce(&Gpu) -> T) -> Option<T> {
    GPU.with(|gpu| gpu.as_deref().map(operation))
}

fn texture_description(width: u32, height: u32) -> D3D11_TEXTURE2D_DESC {
    D3D11_TEXTURE2D_DESC {
        Width: width,
        Height: height,
        MipLevels: 1,
        ArraySize: 1,
        Format: DXGI_FORMAT_R8G8B8A8_UNORM,
        SampleDesc: DXGI_SAMPLE_DESC {
            Count: 1,
            Quality: 0,
        },
        Usage: D3D11_USAGE_DEFAULT,
        BindFlags: (D3D11_BIND_SHADER_RESOURCE.0 | D3D11_BIND_RENDER_TARGET.0) as u32,
        CPUAccessFlags: 0,
        MiscFlags: (D3D11_RESOURCE_MISC_SHARED.0 | D3D11_RESOURCE_MISC_SHARED_NTHANDLE.0) as u32,
    }
}

fn polled_status(polled: windows::core::Result<()>, finished: bool) -> CompletionStatus {
    match polled {
        Err(_) => CompletionStatus::Lost,
        Ok(()) if finished => CompletionStatus::Complete,
        Ok(()) => CompletionStatus::Pending,
    }
}

fn read_texture(gpu: &Gpu, texture: &ID3D11Texture2D) -> Option<Vec<u8>> {
    let mut description = D3D11_TEXTURE2D_DESC::default();
    unsafe { texture.GetDesc(&mut description) };
    let row_bytes = (description.Width * BYTES_PER_PIXEL) as usize;
    let rows = description.Height as usize;
    description.Usage = D3D11_USAGE_STAGING;
    description.BindFlags = 0;
    description.MiscFlags = 0;
    description.CPUAccessFlags = D3D11_CPU_ACCESS_READ.0 as u32;
    let mut staging = None;
    let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
    let mut pixels = Vec::with_capacity(row_bytes * rows);
    unsafe {
        gpu.device
            .CreateTexture2D(&description, None, Some(&mut staging))
            .ok()?;
        let staging = staging?;
        gpu.context.CopyResource(&staging, texture);
        gpu.context
            .Map(&staging, 0, D3D11_MAP_READ, 0, Some(&mut mapped))
            .ok()?;
        let base = mapped.pData.cast::<u8>().cast_const();
        for row in 0..rows {
            let start = base.add(row * mapped.RowPitch as usize);
            pixels.extend_from_slice(std::slice::from_raw_parts(start, row_bytes));
        }
        gpu.context.Unmap(&staging, 0);
    }
    Some(pixels)
}

pub struct SharedSurface {
    gpu: Gpu,
    texture: ManuallyDrop<ID3D11Texture2D>,
    handle: HANDLE,
    uploaded: ManuallyDrop<ID3D11Query>,
    upload_pending: AtomicBool,
    producer: ThreadId,
    width: u32,
    height: u32,
}

unsafe impl Send for SharedSurface {}
unsafe impl Sync for SharedSurface {}

impl SharedSurface {
    pub fn create(width: u32, height: u32) -> Option<Self> {
        with_producer_gpu(|gpu| Self::create_on(gpu, width, height))?
    }

    pub fn create_on(gpu: &Gpu, width: u32, height: u32) -> Option<Self> {
        let mut texture = None;
        unsafe {
            gpu.device.CreateTexture2D(
                &texture_description(width, height),
                None,
                Some(&mut texture),
            )
        }
        .ok()?;
        let uploaded = create_event_query(&gpu.device)?;
        let texture = texture?;
        let handle = unsafe {
            texture.cast::<IDXGIResource1>().ok()?.CreateSharedHandle(
                None,
                DXGI_SHARED_RESOURCE_READ.0,
                PCWSTR::null(),
            )
        }
        .ok()?;
        Some(Self {
            gpu: gpu.clone(),
            texture: ManuallyDrop::new(texture),
            handle,
            uploaded: ManuallyDrop::new(uploaded),
            upload_pending: AtomicBool::new(false),
            producer: std::thread::current().id(),
            width,
            height,
        })
    }

    pub fn in_use(&self) -> bool {
        !self
            .query_upload(D3D11_ASYNC_GETDATA_DONOTFLUSH.0 as u32)
            .frees_surface()
    }

    pub fn upload_status(&self) -> CompletionStatus {
        self.query_upload(GETDATA_MAY_FLUSH)
    }

    fn query_upload(&self, flags: u32) -> CompletionStatus {
        if !self.upload_pending.load(Ordering::Acquire) {
            return CompletionStatus::Complete;
        }
        if std::thread::current().id() != self.producer {
            return CompletionStatus::Pending;
        }
        let mut finished = BOOL(0);
        let polled = unsafe {
            self.gpu.context.GetData(
                &*self.uploaded,
                Some(std::ptr::from_mut(&mut finished).cast::<c_void>()),
                size_of::<BOOL>() as u32,
                flags,
            )
        };
        let status = polled_status(polled, finished.as_bool());
        self.upload_pending
            .store(!status.frees_surface(), Ordering::Release);
        status
    }

    pub fn read_rgba(&self) -> Option<Vec<u8>> {
        read_texture(&self.gpu, &self.texture)
    }

    fn accepts_upload(&self) -> bool {
        std::thread::current().id() == self.producer && !self.upload_pending.load(Ordering::Acquire)
    }

    fn mark_upload(&self) {
        unsafe { self.gpu.context.End(&*self.uploaded) };
        self.upload_pending.store(true, Ordering::Release);
    }

    pub fn record_copy(&self, source: &GlTexture) -> bool {
        let copied = self.accepts_upload()
            && source.while_acquired(|| unsafe {
                self.gpu
                    .context
                    .CopyResource(&*self.texture, &source.texture);
            });
        if copied {
            self.mark_upload();
        }
        copied
    }

    pub fn record_upload(&self, pixels: &[u8]) -> bool {
        let stride = self.width * BYTES_PER_PIXEL;
        if !self.accepts_upload() || pixels.len() != stride as usize * self.height as usize {
            return false;
        }
        unsafe {
            self.gpu.context.UpdateSubresource(
                &*self.texture,
                0,
                None,
                pixels.as_ptr().cast(),
                stride,
                0,
            );
        }
        self.mark_upload();
        true
    }

    pub fn descriptor(&self) -> BhSurface {
        BhSurface {
            kind: BH_SURFACE_DXGI_NT_HANDLE,
            format: BH_IMAGE_RGBA8,
            handle: self.handle.0 as usize as u64,
            w: self.width,
            h: self.height,
            flags: SURFACE_FLAG_PREMULTIPLIED_ALPHA | SURFACE_FLAG_FLIP_Y,
            reserved: 0,
        }
    }
}

impl Drop for SharedSurface {
    fn drop(&mut self) {
        if self.in_use() {
            log::warn!("The GPU may still use a released surface; its texture is kept");
            return;
        }
        unsafe {
            let _ = CloseHandle(self.handle);
            ManuallyDrop::drop(&mut self.uploaded);
            ManuallyDrop::drop(&mut self.texture);
        }
    }
}

#[cfg(test)]
mod tests;

#[cfg(test)]
pub fn read_shared_texture(surface: &BhSurface) -> Vec<u8> {
    use windows::Win32::Graphics::Direct3D11::ID3D11Device1;

    let gpu = create_gpu().expect("second D3D11 device");
    let device: ID3D11Device1 = gpu.device.cast().expect("D3D11.1 device");
    let shared: ID3D11Texture2D =
        unsafe { device.OpenSharedResource1(HANDLE(surface.handle as usize as *mut c_void)) }
            .expect("NT handle opens on a second device");
    let mut description = D3D11_TEXTURE2D_DESC::default();
    unsafe { shared.GetDesc(&mut description) };
    assert_eq!(
        (description.Width, description.Height),
        (surface.w, surface.h)
    );
    read_texture(&gpu, &shared).expect("staging copy")
}
