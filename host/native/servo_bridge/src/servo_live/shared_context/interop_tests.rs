use super::{open_device, open_device_among};
use crate::servo_live::dxgi::{devices_host_adapter_first, read_shared_texture, Gpu};
use crate::servo_live::shared_context::{FrameProgress, SharedRenderingContext};
use crate::servo_live::HostRefreshDriver;
use dpi::PhysicalSize;
use gleam::gl;
use servo::RenderingContext;
use std::rc::Rc;
use std::time::{Duration, Instant};
use surfman::Device;
use windows::core::Interface;
use windows::Win32::Graphics::Direct3D11::ID3D11Device;

const WIDTH: u32 = 64;
const HEIGHT: u32 = 32;
const SPARSE_POLL_INTERVAL: Duration = Duration::from_millis(20);

fn runs_on_host_adapter(device: &Device) -> bool {
    let native = device.native_device().d3d11_device.cast();
    Gpu::on_host_adapter(unsafe { ID3D11Device::from_raw(native) }).is_some()
}

#[test]
fn frames_drawn_with_gl_finish_on_the_host_adapter_without_readback() {
    let size = PhysicalSize::new(WIDTH, HEIGHT);
    let refresh = Rc::new(HostRefreshDriver::default());
    let context = SharedRenderingContext::new(size, refresh).expect("context");
    for (pts_ns, green) in [(1, 0.0), (2, 1.0), (3, 0.0)] {
        assert!(context.claim());
        context.prepare_for_rendering();
        let gleam = context.gleam_gl_api();
        gleam.clear_color(1.0, green, 0.0, 1.0);
        gleam.clear(gl::COLOR_BUFFER_BIT);
        assert!(context.submit(pts_ns));
        assert!(context.frames.borrow().presenter.gl_texture.is_some());
        let surface = loop {
            std::thread::sleep(SPARSE_POLL_INTERVAL);
            match context.poll(Instant::now()) {
                FrameProgress::InFlight => {}
                FrameProgress::Finished(surface, finished_pts_ns) => {
                    assert_eq!(finished_pts_ns, pts_ns);
                    break surface;
                }
                FrameProgress::Idle | FrameProgress::Lost => panic!("frame {pts_ns} was dropped"),
            }
        };
        let expected = [255, (green * 255.0) as u8, 0, 255];
        assert!(read_shared_texture(&surface.descriptor())
            .chunks_exact(4)
            .all(|pixel| pixel == expected));
    }
}

#[test]
fn an_adapter_the_gl_driver_cannot_share_with_is_skipped() {
    let host_adapter_last = devices_host_adapter_first().rev();
    let device = open_device_among(host_adapter_last).expect("a device shared with GL");
    assert!(runs_on_host_adapter(&device));
    assert!(runs_on_host_adapter(&open_device().expect("device")));
    assert!(open_device_among(std::iter::empty()).is_err());
}
