use std::ffi::c_void;
use std::mem::{MaybeUninit, offset_of, size_of};
use std::ptr;
use std::sync::{Arc, Condvar, LazyLock, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use rdp_core::stats::{record_frame_dropped, record_frame_presented, session_stat};
use rdp_core::{
    DirtyRect, FramePresentSink, active_session_id, latest_published_frame,
    set_global_frame_present_sink,
};

const WINDOW_FORMAT_RGBA_8888: i32 = 1;
/// Back-off after a presentation attempt fails, so a missing window cannot spin the thread.
const RETRY_DELAY: Duration = Duration::from_millis(5);

#[repr(C)]
struct ANativeWindow {
    _private: [u8; 0],
}

#[allow(non_camel_case_types)]
#[repr(C)]
struct ANativeWindow_Buffer {
    width: i32,
    height: i32,
    stride: i32,
    format: i32,
    bits: *mut c_void,
    reserved: [u32; 6],
}

/// Android `ARect`; `right` and `bottom` are exclusive.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct ARect {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
}

const _: () = {
    assert!(offset_of!(ANativeWindow_Buffer, bits) == 16);
    assert!(offset_of!(ANativeWindow_Buffer, reserved) == 16 + size_of::<*mut c_void>());
    assert!(size_of::<ANativeWindow_Buffer>() == 40 + size_of::<*mut c_void>());
    assert!(size_of::<ARect>() == 16);
};

#[link(name = "android")]
unsafe extern "C" {
    fn ANativeWindow_fromSurface(env: *mut c_void, surface: *mut c_void) -> *mut ANativeWindow;
    fn ANativeWindow_release(window: *mut ANativeWindow);
    fn ANativeWindow_setBuffersGeometry(
        window: *mut ANativeWindow,
        width: i32,
        height: i32,
        format: i32,
    ) -> i32;
    fn ANativeWindow_lock(
        window: *mut ANativeWindow,
        out_buffer: *mut ANativeWindow_Buffer,
        in_out_dirty_bounds: *mut ARect,
    ) -> i32;
    fn ANativeWindow_unlockAndPost(window: *mut ANativeWindow) -> i32;
}

struct NativeWindowState {
    window: *mut ANativeWindow,
    configured_size: Option<(i32, i32)>,
}

// The acquired reference can cross threads. The window mutex serializes all access.
unsafe impl Send for NativeWindowState {}

impl Drop for NativeWindowState {
    fn drop(&mut self) {
        // SAFETY: This state owns one reference acquired by ANativeWindow_fromSurface.
        unsafe { ANativeWindow_release(self.window) };
    }
}

impl NativeWindowState {
    fn configure(&mut self, width: i32, height: i32) -> bool {
        if self.configured_size != Some((width, height)) {
            // SAFETY: This state owns the window reference and has exclusive access.
            if unsafe {
                ANativeWindow_setBuffersGeometry(self.window, width, height, WINDOW_FORMAT_RGBA_8888)
            } != 0
            {
                return false;
            }
            self.configured_size = Some((width, height));
        }
        true
    }
}

fn full_rect(width: u16, height: u16) -> DirtyRect {
    DirtyRect {
        x: 0,
        y: 0,
        w: width,
        h: height,
    }
}

fn rect_contains(outer: ARect, inner: DirtyRect) -> bool {
    outer.left <= i32::from(inner.x)
        && outer.top <= i32::from(inner.y)
        && outer.right >= i32::from(inner.x) + i32::from(inner.w)
        && outer.bottom >= i32::from(inner.y) + i32::from(inner.h)
}

/// Copies `rect`, clamped to both images, between two RGBA images given their strides in bytes.
///
/// # Safety
/// `dst` must be valid for writes of `dst_stride * dst_height` bytes and must not overlap `src`.
unsafe fn copy_rgba_rect(
    src: &[u8],
    src_width: usize,
    src_height: usize,
    dst: *mut u8,
    dst_stride: usize,
    dst_width: usize,
    dst_height: usize,
    rect: ARect,
) {
    let src_stride = src_width * 4;
    let left = usize::try_from(rect.left).unwrap_or(0);
    let top = usize::try_from(rect.top).unwrap_or(0);
    let right = usize::try_from(rect.right).unwrap_or(0).min(src_width).min(dst_width);
    let bottom = usize::try_from(rect.bottom).unwrap_or(0).min(src_height).min(dst_height);
    if left >= right || top >= bottom || src.len() < src_stride * src_height {
        return;
    }
    let row_bytes = (right - left) * 4;
    if left == 0 && row_bytes == src_stride && src_stride == dst_stride {
        // SAFETY: Whole rows with matching strides form one contiguous span inside both images.
        unsafe {
            ptr::copy_nonoverlapping(
                src.as_ptr().add(top * src_stride),
                dst.add(top * dst_stride),
                row_bytes * (bottom - top),
            );
        }
        return;
    }
    for row in top..bottom {
        // SAFETY: Each row segment lies within `src` and within the caller-validated `dst`.
        unsafe {
            ptr::copy_nonoverlapping(
                src.as_ptr().add(row * src_stride + left * 4),
                dst.add(row * dst_stride + left * 4),
                row_bytes,
            );
        }
    }
}

/// Latest frame of the current session plus the area not yet posted to the window.
#[derive(Default)]
struct PresentQueue {
    has_window: bool,
    worker_alive: bool,
    generation: u64,
    session_id: Option<u64>,
    width: u16,
    height: u16,
    /// Tightly packed RGBA copy of the latest frame; valid only when `has_frame`.
    mirror: Vec<u8>,
    has_frame: bool,
    /// Union of the regions changed since the window was last posted.
    pending: Option<DirtyRect>,
}

impl PresentQueue {
    fn expected_len(width: u16, height: u16) -> Option<usize> {
        usize::from(width)
            .checked_mul(usize::from(height))
            .and_then(|px| px.checked_mul(4))
    }

    fn mark_pending(&mut self, rect: DirtyRect) {
        self.pending = Some(self.pending.map_or(rect, |pending| pending.union(rect)));
    }

    fn reset_frame(&mut self) {
        self.generation = self.generation.wrapping_add(1);
        self.has_frame = false;
        self.pending = None;
        self.mirror = Vec::new();
    }

    fn replace_frame(&mut self, width: u16, height: u16, rgba: &[u8]) {
        self.mirror.clear();
        self.mirror.extend_from_slice(rgba);
        self.width = width;
        self.height = height;
        self.has_frame = true;
        self.pending = Some(full_rect(width, height));
    }
}

/// Lock ordering invariant: never acquire `window` while holding `queue`.
struct AndroidSurfaceSink {
    window: Mutex<Option<NativeWindowState>>,
    queue: Mutex<PresentQueue>,
    wake: Condvar,
}

impl AndroidSurfaceSink {
    fn new() -> Arc<Self> {
        let sink = Arc::new(Self {
            window: Mutex::new(None),
            queue: Mutex::new(PresentQueue::default()),
            wake: Condvar::new(),
        });
        let worker = Arc::clone(&sink);
        if thread::Builder::new()
            .name("aer-rdp-present".to_owned())
            .spawn(move || worker.present_loop())
            .is_ok()
            && let Ok(mut q) = sink.queue.lock()
        {
            q.worker_alive = true;
        }
        sink
    }

    fn present_loop(self: Arc<Self>) {
        loop {
            // Wait for pending pixels, then lock the window buffer for that area without
            // holding `queue`, since dequeuing a buffer can block on the compositor.
            let (width, height, wanted) = {
                let Ok(mut q) = self.queue.lock() else {
                    return;
                };
                loop {
                    if q.has_window && q.has_frame && let Some(pending) = q.pending {
                        break (q.width, q.height, pending);
                    }
                    let Ok(guard) = self.wake.wait(q) else {
                        return;
                    };
                    q = guard;
                }
            };

            let Ok(mut window) = self.window.lock() else {
                return;
            };
            let Some(state) = window.as_mut() else {
                drop(window);
                thread::sleep(RETRY_DELAY);
                continue;
            };
            if !state.configure(i32::from(width), i32::from(height)) {
                drop(window);
                thread::sleep(RETRY_DELAY);
                continue;
            }

            let started = Instant::now();
            let mut bounds = ARect {
                left: i32::from(wanted.x),
                top: i32::from(wanted.y),
                right: i32::from(wanted.x) + i32::from(wanted.w),
                bottom: i32::from(wanted.y) + i32::from(wanted.h),
            };
            let mut buffer = MaybeUninit::<ANativeWindow_Buffer>::zeroed();
            // SAFETY: The window is acquired and serialized. Android may enlarge `bounds`
            // and copies the previous frame back outside it.
            if unsafe { ANativeWindow_lock(state.window, buffer.as_mut_ptr(), &mut bounds) } != 0 {
                record_frame_presented(started.elapsed(), false);
                drop(window);
                thread::sleep(RETRY_DELAY);
                continue;
            }
            // SAFETY: A successful lock initializes the buffer.
            let buffer = unsafe { buffer.assume_init() };

            let copied = match self.queue.lock() {
                Ok(mut q) => {
                    let usable = !buffer.bits.is_null()
                        && buffer.format == WINDOW_FORMAT_RGBA_8888
                        && buffer.width > 0
                        && buffer.height > 0
                        && buffer.stride >= buffer.width
                        && q.has_frame
                        && (q.width, q.height) == (width, height);
                    if usable {
                        let dst_stride = buffer.stride as usize * 4;
                        let dst_height = buffer.height as usize;
                        // SAFETY: The locked buffer spans `stride * height` pixels and stays
                        // valid until posting; `mirror` is a separate allocation.
                        unsafe {
                            copy_rgba_rect(
                                &q.mirror,
                                usize::from(width),
                                usize::from(height),
                                buffer.bits.cast::<u8>(),
                                dst_stride,
                                buffer.width as usize,
                                dst_height,
                                bounds,
                            );
                        }
                        // Anything changed outside the locked bounds is posted next round.
                        if q.pending.is_some_and(|pending| rect_contains(bounds, pending)) {
                            q.pending = None;
                        }
                    }
                    usable
                }
                Err(_) => false,
            };
            // SAFETY: Every successful lock is paired with exactly one unlock.
            let posted = unsafe { ANativeWindow_unlockAndPost(state.window) } == 0;
            record_frame_presented(started.elapsed(), copied && posted);
            if !copied {
                drop(window);
                thread::sleep(RETRY_DELAY);
            }
        }
    }

    fn enqueue_frame(&self, width: u16, height: u16, rgba: &[u8], dirty: &[DirtyRect]) -> bool {
        let Some(expected) = PresentQueue::expected_len(width, height) else {
            return false;
        };
        if width == 0 || height == 0 || rgba.len() < expected {
            return false;
        }

        let current_session = active_session_id();
        let Ok(mut q) = self.queue.lock() else {
            return false;
        };
        if !q.has_window || !q.worker_alive {
            return false;
        }
        if q.session_id != current_session {
            q.session_id = current_session;
            q.reset_frame();
        }
        if q.pending.is_some() {
            record_frame_dropped();
        }

        let rgba = &rgba[..expected];
        if !q.has_frame || (q.width, q.height) != (width, height) || q.mirror.len() != expected {
            q.replace_frame(width, height, rgba);
        } else {
            let stride = usize::from(width) * 4;
            for &rect in dirty {
                let Some(rect) = clamp_rect(rect, width, height) else {
                    continue;
                };
                let row_bytes = usize::from(rect.w) * 4;
                for row in usize::from(rect.y)..usize::from(rect.y) + usize::from(rect.h) {
                    let start = row * stride + usize::from(rect.x) * 4;
                    q.mirror[start..start + row_bytes].copy_from_slice(&rgba[start..start + row_bytes]);
                }
                q.mark_pending(rect);
            }
        }
        self.wake.notify_one();
        true
    }

    /// Seeds a newly attached surface with a fallback snapshot only if the session is still
    /// active and no live frame has been queued yet.
    fn seed_snapshot_if_empty(&self, session_id: u64, width: u16, height: u16, rgba: Vec<u8>) {
        let Some(expected) = PresentQueue::expected_len(width, height) else {
            return;
        };
        if width == 0 || height == 0 || rgba.len() < expected {
            return;
        }
        if active_session_id() != Some(session_id) {
            return;
        }
        let Ok(mut q) = self.queue.lock() else {
            return;
        };
        if !q.has_window || !q.worker_alive || q.session_id != Some(session_id) || q.has_frame {
            return;
        }
        q.replace_frame(width, height, &rgba[..expected]);
        self.wake.notify_one();
    }
}

fn clamp_rect(rect: DirtyRect, width: u16, height: u16) -> Option<DirtyRect> {
    if rect.x >= width || rect.y >= height || rect.w == 0 || rect.h == 0 {
        return None;
    }
    Some(DirtyRect {
        x: rect.x,
        y: rect.y,
        w: rect.w.min(width - rect.x),
        h: rect.h.min(height - rect.y),
    })
}

impl FramePresentSink for AndroidSurfaceSink {
    fn present_rgba(&self, width: u16, height: u16, rgba: &[u8], dirty: &[DirtyRect]) -> bool {
        self.enqueue_frame(width, height, rgba, dirty)
    }

    fn retains_latest_frame(&self) -> bool {
        true
    }

    fn latest_frame(&self) -> Option<(u16, u16, Vec<u8>)> {
        let q = self.queue.lock().ok()?;
        q.has_frame.then(|| (q.width, q.height, q.mirror.clone()))
    }

    fn clear_latest_frame(&self) {
        if let Ok(mut q) = self.queue.lock() {
            q.session_id = None;
            q.reset_frame();
        }
    }
}

static SURFACE_SINK: LazyLock<Arc<AndroidSurfaceSink>> = LazyLock::new(AndroidSurfaceSink::new);

/// Attaches a Java Surface to the native frame presenter.
///
/// # Safety
/// `env` must be the calling thread's JNI environment, and `surface` must be a valid
/// JNI reference to a Surface if non-null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Java_dev_aer_rdp_MainActivity_nativeAttachSurface(
    env: *mut c_void,
    _obj: *mut c_void,
    surface: *mut c_void,
    width: i32,
    height: i32,
) -> u8 {
    if env.is_null() || surface.is_null() || width <= 0 || height <= 0 {
        return 0;
    }

    // Force sink initialization before grabbing locks.
    let sink: Arc<AndroidSurfaceSink> = (*SURFACE_SINK).clone();
    let current_session = active_session_id();

    let needs_fallback_snapshot = {
        let Ok(mut current) = sink.window.lock() else {
            return 0;
        };
        // SAFETY: JNI supplies the environment and Surface reference for this call.
        let window = unsafe { ANativeWindow_fromSurface(env, surface) };
        if window.is_null() {
            return 0;
        }

        let mut state = NativeWindowState {
            window,
            configured_size: None,
        };
        if !state.configure(width, height) {
            return 0;
        }
        *current = Some(state);

        let Ok(mut q) = sink.queue.lock() else {
            *current = None;
            return 0;
        };
        if !q.worker_alive {
            *current = None;
            return 0;
        }
        if current_session.is_none() || q.session_id != current_session {
            q.session_id = current_session;
            q.reset_frame();
        }
        q.has_window = true;
        // A new surface starts empty, so repaint the whole retained frame.
        if q.has_frame {
            let full = full_rect(q.width, q.height);
            q.mark_pending(full);
            sink.wake.notify_one();
        }
        !q.has_frame
    };

    // Pull any fallback snapshot BEFORE registering as the global sink so a stale
    // snapshot cannot overwrite a newer live frame published right after registration.
    if needs_fallback_snapshot
        && let Some(session_id) = current_session
        && let Some((w, h, rgba)) = latest_published_frame()
    {
        sink.seed_snapshot_if_empty(session_id, w, h, rgba);
    }

    let dyn_sink: Arc<dyn FramePresentSink> = sink.clone();
    set_global_frame_present_sink(Some(dyn_sink));
    1
}

/// Detaches the surface and releases its native window reference.
///
/// # Safety
/// This entry point must be called using the JNI calling convention.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Java_dev_aer_rdp_MainActivity_nativeDetachSurface(
    _env: *mut c_void,
    _obj: *mut c_void,
) {
    // 1. Stop accepting new frames before flushing the sink so a concurrent `publish`
    //    cannot slip a newer frame in after `latest_frame()` is read.
    if let Ok(mut q) = SURFACE_SINK.queue.lock() {
        q.has_window = false;
    }
    // 2. Unregister and flush the retained frame to `PublishedFramebuffer`.
    set_global_frame_present_sink(None);
    // 3. Release the retained frame.
    if let Ok(mut q) = SURFACE_SINK.queue.lock() {
        q.session_id = None;
        q.reset_frame();
    }
    // 4. Release the native window after any active presentation finishes.
    if let Ok(mut current) = SURFACE_SINK.window.lock() {
        *current = None;
    }
}

/// Toggles remote network auto-detection for subsequent RDP connections.
#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_aer_rdp_MainActivity_nativeSetNetworkAutoDetect(
    _env: *mut c_void,
    _obj: *mut c_void,
    enabled: u8,
) {
    rdp_core::set_network_autodetect(enabled != 0);
}

/// Toggles Android MediaCodec hardware H.264 decoding for subsequent RDP connections.
#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_aer_rdp_MainActivity_nativeSetHardwareH264Decode(
    _env: *mut c_void,
    _obj: *mut c_void,
    enabled: u8,
) {
    rdp_core::set_hardware_h264_decode(enabled != 0);
}

/// Reads one performance counter for the in-app overlay; see `rdp_core::stats::stat`.
#[unsafe(no_mangle)]
pub extern "C" fn Java_dev_aer_rdp_MainActivity_nativeReadStat(
    _env: *mut c_void,
    _obj: *mut c_void,
    id: i32,
) -> i64 {
    u32::try_from(id)
        .map(|id| i64::try_from(session_stat(id)).unwrap_or(i64::MAX))
        .unwrap_or(0)
}
