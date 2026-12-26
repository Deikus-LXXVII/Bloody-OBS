use std::sync::atomic::{AtomicPtr, Ordering};
use std::sync::Arc;

#[cfg(all(test, target_os = "macos"))]
pub use platform::mapped_rows;
pub use platform::SharedSurface;

pub const SURFACES_SUPPORTED: bool = cfg!(target_os = "macos");

const MAXIMUM_SURFACES: usize = 4;

#[cfg(target_os = "macos")]
mod platform {
    use crate::abi::{
        BhSurface, BH_SURFACE_IOSURFACE, SURFACE_FLAG_PREMULTIPLIED_ALPHA, SURFACE_FORMAT_BGRA8,
    };
    use std::ffi::c_void;
    use std::ptr;

    type CfRef = *const c_void;
    type IoSurfaceRef = *mut c_void;

    const CF_NUMBER_SINT32: isize = 3;
    const BYTES_PER_PIXEL: usize = 4;

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        static kCFTypeDictionaryKeyCallBacks: u8;
        static kCFTypeDictionaryValueCallBacks: u8;
        fn CFNumberCreate(allocator: CfRef, kind: isize, value: *const c_void) -> CfRef;
        fn CFDictionaryCreate(
            allocator: CfRef,
            keys: *const CfRef,
            values: *const CfRef,
            count: isize,
            key_callbacks: *const u8,
            value_callbacks: *const u8,
        ) -> CfRef;
        fn CFRelease(object: CfRef);
    }

    #[link(name = "IOSurface", kind = "framework")]
    extern "C" {
        static kIOSurfaceWidth: CfRef;
        static kIOSurfaceHeight: CfRef;
        static kIOSurfaceBytesPerElement: CfRef;
        static kIOSurfacePixelFormat: CfRef;
        fn IOSurfaceCreate(properties: CfRef) -> IoSurfaceRef;
        fn IOSurfaceGetID(surface: IoSurfaceRef) -> u32;
        fn IOSurfaceIsInUse(surface: IoSurfaceRef) -> u8;
        fn IOSurfaceLock(surface: IoSurfaceRef, options: u32, seed: *mut u32) -> i32;
        fn IOSurfaceUnlock(surface: IoSurfaceRef, options: u32, seed: *mut u32) -> i32;
        fn IOSurfaceGetBaseAddress(surface: IoSurfaceRef) -> *mut c_void;
        fn IOSurfaceGetBytesPerRow(surface: IoSurfaceRef) -> usize;
    }

    struct LockedSurface(Option<IoSurfaceRef>);

    impl LockedSurface {
        fn unlock(mut self) -> bool {
            let Some(surface) = self.0.take() else {
                return true;
            };
            let unlocked = unsafe { IOSurfaceUnlock(surface, 0, ptr::null_mut()) } == 0;
            if !unlocked {
                eprintln!("bloody_chrome_bridge: could not unlock a surface");
            }
            unlocked
        }
    }

    impl Drop for LockedSurface {
        fn drop(&mut self) {
            if let Some(surface) = self.0.take() {
                if unsafe { IOSurfaceUnlock(surface, 0, ptr::null_mut()) } != 0 {
                    eprintln!("bloody_chrome_bridge: could not unlock a surface");
                }
            }
        }
    }

    pub unsafe fn mapped_rows<'mapping>(
        base: *mut u8,
        stride: usize,
        row_bytes: usize,
        rows: usize,
    ) -> Option<&'mapping mut [u8]> {
        if base.is_null() || stride < row_bytes {
            return None;
        }
        Some(std::slice::from_raw_parts_mut(base, stride * rows))
    }

    pub struct SharedSurface {
        raw: IoSurfaceRef,
        width: u32,
        height: u32,
    }

    unsafe impl Send for SharedSurface {}
    unsafe impl Sync for SharedSurface {}

    impl SharedSurface {
        pub fn create(width: u32, height: u32) -> Option<Self> {
            let numbers = [
                width as i32,
                height as i32,
                BYTES_PER_PIXEL as i32,
                SURFACE_FORMAT_BGRA8 as i32,
            ];
            unsafe {
                let keys = [
                    kIOSurfaceWidth,
                    kIOSurfaceHeight,
                    kIOSurfaceBytesPerElement,
                    kIOSurfacePixelFormat,
                ];
                let values = numbers.map(|number| {
                    CFNumberCreate(ptr::null(), CF_NUMBER_SINT32, ptr::from_ref(&number).cast())
                });
                let properties = if values.iter().any(|value| value.is_null()) {
                    ptr::null()
                } else {
                    CFDictionaryCreate(
                        ptr::null(),
                        keys.as_ptr(),
                        values.as_ptr(),
                        keys.len() as isize,
                        &raw const kCFTypeDictionaryKeyCallBacks,
                        &raw const kCFTypeDictionaryValueCallBacks,
                    )
                };
                let raw = if properties.is_null() {
                    ptr::null_mut()
                } else {
                    let created = IOSurfaceCreate(properties);
                    CFRelease(properties);
                    created
                };
                for value in values.into_iter().filter(|value| !value.is_null()) {
                    CFRelease(value);
                }
                (!raw.is_null()).then_some(Self { raw, width, height })
            }
        }

        pub fn is_in_use(&self) -> bool {
            unsafe { IOSurfaceIsInUse(self.raw) != 0 }
        }

        pub fn paint(&self, paint: impl FnOnce(&mut [u8], usize)) -> bool {
            let row_bytes = self.width as usize * BYTES_PER_PIXEL;
            unsafe {
                if IOSurfaceLock(self.raw, 0, ptr::null_mut()) != 0 {
                    return false;
                }
                let locked = LockedSurface(Some(self.raw));
                let stride = IOSurfaceGetBytesPerRow(self.raw);
                let base = IOSurfaceGetBaseAddress(self.raw).cast::<u8>();
                let mapped = mapped_rows(base, stride, row_bytes, self.height as usize);
                let painted = mapped.map(|rows| paint(rows, stride)).is_some();
                let unlocked = locked.unlock();
                painted && unlocked
            }
        }

        pub fn descriptor(&self) -> BhSurface {
            BhSurface {
                kind: BH_SURFACE_IOSURFACE,
                format: SURFACE_FORMAT_BGRA8,
                handle: u64::from(unsafe { IOSurfaceGetID(self.raw) }),
                w: self.width,
                h: self.height,
                flags: SURFACE_FLAG_PREMULTIPLIED_ALPHA,
                reserved: 0,
            }
        }
    }

    impl Drop for SharedSurface {
        fn drop(&mut self) {
            unsafe { CFRelease(self.raw) }
        }
    }
}

#[cfg(not(target_os = "macos"))]
mod platform {
    use crate::abi::BhSurface;

    pub enum SharedSurface {}

    impl SharedSurface {
        pub fn create(_width: u32, _height: u32) -> Option<Self> {
            None
        }

        pub fn is_in_use(&self) -> bool {
            match *self {}
        }

        pub fn paint(&self, _paint: impl FnOnce(&mut [u8], usize)) -> bool {
            match *self {}
        }

        pub fn descriptor(&self) -> BhSurface {
            match *self {}
        }
    }
}

#[derive(Default)]
pub struct FrameMailbox {
    latest: AtomicPtr<SharedSurface>,
}

impl FrameMailbox {
    pub fn publish(&self, surface: Arc<SharedSurface>) {
        self.replace(Arc::into_raw(surface).cast_mut());
    }

    pub fn take(&self) -> Option<Arc<SharedSurface>> {
        let taken = self.latest.swap(std::ptr::null_mut(), Ordering::AcqRel);
        (!taken.is_null()).then(|| unsafe { Arc::from_raw(taken) })
    }

    fn replace(&self, next: *mut SharedSurface) {
        let previous = self.latest.swap(next, Ordering::AcqRel);
        if !previous.is_null() {
            drop(unsafe { Arc::from_raw(previous) });
        }
    }
}

impl Drop for FrameMailbox {
    fn drop(&mut self) {
        self.replace(std::ptr::null_mut());
    }
}

pub struct SurfaceRing {
    width: u32,
    height: u32,
    surfaces: Vec<Arc<SharedSurface>>,
    last_published: Option<usize>,
}

impl SurfaceRing {
    pub fn new(width: u32, height: u32) -> Self {
        Self {
            width,
            height,
            surfaces: Vec::new(),
            last_published: None,
        }
    }

    pub fn publish(
        &mut self,
        mailbox: &FrameMailbox,
        paint: impl FnOnce(&mut [u8], usize),
    ) -> bool {
        let Some(slot) = self.free_slot() else {
            return false;
        };
        let surface = &self.surfaces[slot];
        if !surface.paint(paint) {
            return false;
        }
        mailbox.publish(Arc::clone(surface));
        self.last_published = Some(slot);
        true
    }

    pub fn release(&mut self) {
        self.surfaces = Vec::new();
        self.last_published = None;
    }

    fn free_slot(&mut self) -> Option<usize> {
        let idle = self
            .surfaces
            .iter()
            .enumerate()
            .position(|(slot, surface)| {
                Some(slot) != self.last_published
                    && Arc::strong_count(surface) == 1
                    && !surface.is_in_use()
            });
        if idle.is_some() || self.surfaces.len() == MAXIMUM_SURFACES {
            return idle;
        }
        let created = SharedSurface::create(self.width, self.height)?;
        self.surfaces.push(Arc::new(created));
        Some(self.surfaces.len() - 1)
    }
}
