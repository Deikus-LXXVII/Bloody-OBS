use crate::abi::{
    BhSurface, BH_IMAGE_RGBA8, BH_SURFACE_DXGI_NT_HANDLE, SURFACE_FLAG_PREMULTIPLIED_ALPHA,
};
use std::ffi::c_void;
use std::mem::ManuallyDrop;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread::ThreadId;
use std::time::{Duration, Instant};
use windows::core::{Interface, BOOL, PCWSTR};
use windows::Win32::Foundation::{CloseHandle, HANDLE, HMODULE};
use windows::Win32::Graphics::Direct3D::D3D_DRIVER_TYPE_UNKNOWN;
use windows::Win32::Graphics::Direct3D11::{
    D3D11CreateDevice, ID3D11Device, ID3D11DeviceContext, ID3D11Query, ID3D11Texture2D,
    D3D11_ASYNC_GETDATA_DONOTFLUSH, D3D11_BIND_RENDER_TARGET, D3D11_BIND_SHADER_RESOURCE,
    D3D11_CREATE_DEVICE_BGRA_SUPPORT, D3D11_QUERY_DESC, D3D11_QUERY_EVENT,
    D3D11_RESOURCE_MISC_SHARED, D3D11_RESOURCE_MISC_SHARED_NTHANDLE, D3D11_SDK_VERSION,
    D3D11_TEXTURE2D_DESC, D3D11_USAGE_DEFAULT,
};
use windows::Win32::Graphics::Dxgi::Common::{DXGI_FORMAT_R8G8B8A8_UNORM, DXGI_SAMPLE_DESC};
use windows::Win32::Graphics::Dxgi::{
    CreateDXGIFactory1, IDXGIAdapter1, IDXGIFactory1, IDXGIResource1, DXGI_ADAPTER_FLAG_SOFTWARE,
    DXGI_SHARED_RESOURCE_READ,
};

const BYTES_PER_PIXEL: u32 = 4;
const UPLOAD_TIMEOUT: Duration = Duration::from_secs(1);

pub struct Gpu {
    device: ID3D11Device,
    context: ID3D11DeviceContext,
}

fn primary_adapter() -> Option<IDXGIAdapter1> {
    let factory: IDXGIFactory1 = unsafe { CreateDXGIFactory1() }.ok()?;
    (0..)
        .map_while(|index| unsafe { factory.EnumAdapters1(index) }.ok())
        .filter_map(|adapter| {
            let description = unsafe { adapter.GetDesc1() }.ok()?;
            let software = description.Flags & DXGI_ADAPTER_FLAG_SOFTWARE.0 as u32 != 0;
            (!software).then_some((description.DedicatedVideoMemory, adapter))
        })
        .reduce(|best, candidate| {
            if candidate.0 > best.0 {
                candidate
            } else {
                best
            }
        })
        .map(|(_, adapter)| adapter)
}

fn create_gpu() -> Option<Gpu> {
    let adapter = primary_adapter()?;
    let mut device = None;
    let mut context = None;
    unsafe {
        D3D11CreateDevice(
            &adapter,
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

#[derive(PartialEq, Eq)]
enum UploadStatus {
    Complete,
    Pending,
    Lost,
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

pub struct SharedSurface {
    texture: ID3D11Texture2D,
    handle: HANDLE,
    uploaded: ID3D11Query,
    upload_pending: AtomicBool,
    producer: ThreadId,
    width: u32,
    height: u32,
}

unsafe impl Send for SharedSurface {}
unsafe impl Sync for SharedSurface {}

impl SharedSurface {
    pub fn create(width: u32, height: u32) -> Option<Self> {
        let mut texture = None;
        let uploaded = with_producer_gpu(|gpu| {
            unsafe {
                gpu.device.CreateTexture2D(
                    &texture_description(width, height),
                    None,
                    Some(&mut texture),
                )
            }
            .ok()?;
            create_event_query(&gpu.device)
        })??;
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
            texture,
            handle,
            uploaded,
            upload_pending: AtomicBool::new(false),
            producer: std::thread::current().id(),
            width,
            height,
        })
    }

    pub fn in_use(&self) -> bool {
        if !self.upload_pending.load(Ordering::Acquire) {
            return false;
        }
        if std::thread::current().id() != self.producer {
            return true;
        }
        with_producer_gpu(|gpu| self.poll_upload(gpu)) == Some(UploadStatus::Pending)
    }

    fn poll_upload(&self, gpu: &Gpu) -> UploadStatus {
        let mut finished = BOOL(0);
        let polled = unsafe {
            gpu.context.GetData(
                &self.uploaded,
                Some(std::ptr::from_mut(&mut finished).cast::<c_void>()),
                size_of::<BOOL>() as u32,
                D3D11_ASYNC_GETDATA_DONOTFLUSH.0 as u32,
            )
        };
        let status = match polled {
            Err(_) => UploadStatus::Lost,
            Ok(()) if finished.as_bool() => UploadStatus::Complete,
            Ok(()) => return UploadStatus::Pending,
        };
        self.upload_pending.store(false, Ordering::Release);
        status
    }

    fn wait_for_upload(&self, gpu: &Gpu) -> bool {
        let deadline = Instant::now() + UPLOAD_TIMEOUT;
        while Instant::now() < deadline {
            match self.poll_upload(gpu) {
                UploadStatus::Complete => return true,
                UploadStatus::Lost => return false,
                UploadStatus::Pending => std::thread::yield_now(),
            }
        }
        false
    }

    pub fn upload_rgba(&self, gpu: &Gpu, pixels: &[u8]) -> bool {
        if !self.record_upload(gpu, pixels) {
            return false;
        }
        unsafe { gpu.context.Flush() };
        self.wait_for_upload(gpu)
    }

    fn record_upload(&self, gpu: &Gpu, pixels: &[u8]) -> bool {
        if std::thread::current().id() != self.producer
            || self.upload_pending.load(Ordering::Acquire)
        {
            return false;
        }
        let stride = self.width * BYTES_PER_PIXEL;
        if pixels.len() != stride as usize * self.height as usize {
            return false;
        }
        let context = &gpu.context;
        unsafe {
            context.UpdateSubresource(&self.texture, 0, None, pixels.as_ptr().cast(), stride, 0);
            context.End(&self.uploaded);
        }
        self.upload_pending.store(true, Ordering::Release);
        true
    }

    pub fn descriptor(&self) -> BhSurface {
        BhSurface {
            kind: BH_SURFACE_DXGI_NT_HANDLE,
            format: BH_IMAGE_RGBA8,
            handle: self.handle.0 as usize as u64,
            w: self.width,
            h: self.height,
            flags: SURFACE_FLAG_PREMULTIPLIED_ALPHA,
            reserved: 0,
        }
    }
}

impl Drop for SharedSurface {
    fn drop(&mut self) {
        let _ = unsafe { CloseHandle(self.handle) };
    }
}

#[cfg(test)]
mod tests;

#[cfg(test)]
pub fn read_shared_texture(surface: &BhSurface) -> Vec<u8> {
    use windows::Win32::Graphics::Direct3D11::{
        ID3D11Device1, D3D11_CPU_ACCESS_READ, D3D11_MAPPED_SUBRESOURCE, D3D11_MAP_READ,
        D3D11_USAGE_STAGING,
    };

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
    description.Usage = D3D11_USAGE_STAGING;
    description.BindFlags = 0;
    description.MiscFlags = 0;
    description.CPUAccessFlags = D3D11_CPU_ACCESS_READ.0 as u32;
    let mut staging = None;
    let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
    let row_bytes = (surface.w * BYTES_PER_PIXEL) as usize;
    let mut pixels = Vec::new();
    unsafe {
        gpu.device
            .CreateTexture2D(&description, None, Some(&mut staging))
            .expect("staging texture");
        let staging = staging.expect("staging texture");
        gpu.context.CopyResource(&staging, &shared);
        gpu.context
            .Map(&staging, 0, D3D11_MAP_READ, 0, Some(&mut mapped))
            .expect("map staging texture");
        for row in 0..surface.h as usize {
            let start = mapped
                .pData
                .cast::<u8>()
                .add(row * mapped.RowPitch as usize);
            pixels.extend_from_slice(std::slice::from_raw_parts(start, row_bytes));
        }
        gpu.context.Unmap(&staging, 0);
    }
    pixels
}
