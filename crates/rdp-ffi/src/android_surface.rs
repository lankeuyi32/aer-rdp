use std::ffi::c_void;
use std::mem::{MaybeUninit, offset_of, size_of};
use std::ptr;
use std::sync::{Arc, Condvar, LazyLock, Mutex};
use std::thread;
use std::time::Instant;

use rdp_core::stats::{record_frame_dropped, record_frame_presented, session_stat};
use rdp_core::{
    FramePresentSink, active_session_id, latest_published_frame, set_global_frame_present_sink,
};

const WINDOW_FORMAT_RGBA_8888: i32 = 1;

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

const _: () = {
    assert!(offset_of!(ANativeWindow_Buffer, bits) == 16);
    assert!(offset_of!(ANativeWindow_Buffer, reserved) == 16 + size_of::<*mut c_void>());
    assert!(size_of::<ANativeWindow_Buffer>() == 40 + size_of::<*mut c_void>());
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
        in_out_dirty_bounds: *mut c_void,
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

    fn present_rgba(&mut self, width: u16, height: u16, rgba: &[u8]) -> bool {
        let source_stride = usize::from(width) * 4;
        if width == 0
            || height == 0
            || source_stride
                .checked_mul(usize::from(height))
                .is_none_or(|len| rgba.len() < len)
            || !self.configure(i32::from(width), i32::from(height))
        {
            return false;
        }

        let mut buffer = MaybeUninit::<ANativeWindow_Buffer>::zeroed();
        // SAFETY: The window is acquired and serialized. A null dirty rectangle requests the full buffer.
        if unsafe { ANativeWindow_lock(self.window, buffer.as_mut_ptr(), ptr::null_mut()) } != 0 {
            return false;
        }
        // SAFETY: A successful lock initializes the buffer and keeps its pixel memory
        // valid until posting. The RGBA source was validated above.
        let copied = unsafe {
            copy_rgba_rows(&buffer.assume_init(), width, height, source_stride, rgba)
        };
        // SAFETY: Every successful lock is paired with exactly one unlock, even on a copy failure.
        let posted = unsafe { ANativeWindow_unlockAndPost(self.window) } == 0;
        copied && posted
    }
}

// The buffer must come from a successful lock and remain locked for the duration of the copy.
unsafe fn copy_rgba_rows(
    buffer: &ANativeWindow_Buffer,
    width: u16,
    height: u16,
    source_stride: usize,
    rgba: &[u8],
) -> bool {
    if buffer.bits.is_null()
        || buffer.format != WINDOW_FORMAT_RGBA_8888
        || buffer.width <= 0
        || buffer.height <= 0
        || buffer.stride < buffer.width
    {
        return false;
    }

    let row_bytes = i32::from(width).min(buffer.width) as usize * 4;
    let rows = i32::from(height).min(buffer.height) as usize;
    let Some(destination_stride) = (buffer.stride as usize).checked_mul(4) else {
        return false;
    };
    let Some(total_dst_bytes) = destination_stride.checked_mul(rows) else {
        return false;
    };
    if total_dst_bytes > isize::MAX as usize {
        return false;
    }

    let destination = buffer.bits.cast::<u8>();
    if source_stride == destination_stride && row_bytes == source_stride {
        // SAFETY: Tightly packed matching strides allow a single contiguous copy.
        unsafe {
            ptr::copy_nonoverlapping(rgba.as_ptr(), destination, row_bytes * rows);
        }
        return true;
    }

    for (row, source) in rgba.chunks_exact(source_stride).take(rows).enumerate() {
        // SAFETY: The locked buffer supplies the destination dimensions and stride.
        // Each copy stays within one row, and the RGBA source is a separate allocation.
        unsafe {
            ptr::copy_nonoverlapping(
                source.as_ptr(),
                destination.add(row * destination_stride),
                row_bytes,
            );
        }
    }
    true
}

struct FrameSlot {
    width: u16,
    height: u16,
    generation: u64,
    rgba: Vec<u8>,
}

#[derive(Default)]
struct PresentQueue {
    has_window: bool,
    worker_alive: bool,
    generation: u64,
    session_id: Option<u64>,
    staging: Option<Arc<FrameSlot>>,
    staging_dirty: bool,
    redraw_requested: bool,
    in_flight: Option<Arc<FrameSlot>>,
    last_presented: Option<Arc<FrameSlot>>,
    recycle: Option<Vec<u8>>,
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
            let frame = {
                let Ok(mut q) = self.queue.lock() else {
                    return;
                };
                while !q.has_window || (!q.staging_dirty && !q.redraw_requested) {
                    let Ok(guard) = self.wake.wait(q) else {
                        return;
                    };
                    q = guard;
                }
                let picked = if q.staging_dirty {
                    q.staging_dirty = false;
                    q.redraw_requested = false;
                    q.staging.take()
                } else {
                    q.redraw_requested = false;
                    q.last_presented.take()
                };
                q.in_flight = picked.clone();
                picked
            };

            let Some(frame) = frame else {
                continue;
            };

            if let Ok(mut window) = self.window.lock() {
                // Re-check `generation` under `window -> queue` lock ordering so a
                // frame dequeued before a detach/session-switch is never flashed onto
                // a newly attached surface.
                let still_current = self
                    .queue
                    .lock()
                    .ok()
                    .is_some_and(|q| q.has_window && q.generation == frame.generation);
                if still_current && let Some(w) = window.as_mut() {
                    let started = Instant::now();
                    let presented = w.present_rgba(frame.width, frame.height, &frame.rgba);
                    record_frame_presented(started.elapsed(), presented);
                }
            }

            if let Ok(mut q) = self.queue.lock() {
                if q.in_flight
                    .as_ref()
                    .is_some_and(|cur| Arc::ptr_eq(cur, &frame))
                {
                    q.in_flight = None;
                }
                if frame.generation == q.generation {
                    if let Some(old) = q.last_presented.replace(frame)
                        && let Ok(old_slot) = Arc::try_unwrap(old)
                    {
                        q.recycle = Some(old_slot.rgba);
                    }
                } else if q.session_id.is_some()
                    && let Ok(slot) = Arc::try_unwrap(frame)
                {
                    q.recycle = Some(slot.rgba);
                }
            }
        }
    }

    fn enqueue_frame(&self, width: u16, height: u16, rgba: &[u8]) -> bool {
        let Some(expected) = usize::from(width)
            .checked_mul(usize::from(height))
            .and_then(|px| px.checked_mul(4))
        else {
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
            q.generation = q.generation.wrapping_add(1);
            q.session_id = current_session;
            q.staging_dirty = false;
            q.redraw_requested = false;
            q.last_presented = None;
        }
        if q.staging_dirty {
            record_frame_dropped();
        }

        let mut buf = q
            .staging
            .take()
            .and_then(|arc| Arc::try_unwrap(arc).ok())
            .map(|slot| slot.rgba)
            .or_else(|| q.recycle.take())
            .unwrap_or_default();
        buf.clear();
        buf.extend_from_slice(&rgba[..expected]);

        let generation = q.generation;
        q.staging = Some(Arc::new(FrameSlot {
            width,
            height,
            generation,
            rgba: buf,
        }));
        q.staging_dirty = true;
        self.wake.notify_one();
        true
    }

    /// Seeds a newly attached surface with a fallback snapshot only if the session is still
    /// active and no live frame has been queued or presented yet.
    fn seed_snapshot_if_empty(&self, session_id: u64, width: u16, height: u16, rgba: Vec<u8>) {
        let Some(expected) = usize::from(width)
            .checked_mul(usize::from(height))
            .and_then(|px| px.checked_mul(4))
        else {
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
        if !q.has_window
            || !q.worker_alive
            || q.session_id != Some(session_id)
            || q.staging.is_some()
            || q.in_flight
                .as_ref()
                .is_some_and(|slot| slot.generation == q.generation)
            || q.last_presented.is_some()
        {
            return;
        }
        let generation = q.generation;
        q.staging = Some(Arc::new(FrameSlot {
            width,
            height,
            generation,
            rgba,
        }));
        q.staging_dirty = true;
        self.wake.notify_one();
    }
}

impl FramePresentSink for AndroidSurfaceSink {
    fn present_rgba(&self, width: u16, height: u16, rgba: &[u8]) -> bool {
        self.enqueue_frame(width, height, rgba)
    }

    fn retains_latest_frame(&self) -> bool {
        true
    }

    fn latest_frame(&self) -> Option<(u16, u16, Vec<u8>)> {
        let q = self.queue.lock().ok()?;
        let in_flight = q
            .in_flight
            .as_ref()
            .filter(|slot| slot.generation == q.generation);
        let slot = if q.staging_dirty {
            q.staging
                .as_ref()
                .or(in_flight)
                .or(q.last_presented.as_ref())
        } else {
            in_flight
                .or(q.last_presented.as_ref())
                .or(q.staging.as_ref())
        }?;
        Some((slot.width, slot.height, slot.rgba.clone()))
    }

    fn clear_latest_frame(&self) {
        if let Ok(mut q) = self.queue.lock() {
            q.generation = q.generation.wrapping_add(1);
            q.session_id = None;
            q.staging_dirty = false;
            q.redraw_requested = false;
            q.staging = None;
            q.last_presented = None;
            q.recycle = None;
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
            q.generation = q.generation.wrapping_add(1);
            q.session_id = current_session;
            q.staging_dirty = false;
            q.redraw_requested = false;
            q.staging = None;
            q.last_presented = None;
        }
        q.has_window = true;
        let has_retained = q.staging_dirty
            || q.last_presented.is_some()
            || q.in_flight
                .as_ref()
                .is_some_and(|slot| slot.generation == q.generation);
        if has_retained {
            q.redraw_requested = true;
            sink.wake.notify_one();
        }
        !has_retained && q.worker_alive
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
    //    cannot slip a newer frame in after `latest_frame()` is read and before buffers drop.
    if let Ok(mut q) = SURFACE_SINK.queue.lock() {
        q.has_window = false;
    }
    // 2. Unregister and flush the latest (including in-flight) frame to `PublishedFramebuffer`.
    set_global_frame_present_sink(None);
    // 3. Invalidate any in-flight generation and release all queued RGBA buffers.
    if let Ok(mut q) = SURFACE_SINK.queue.lock() {
        q.generation = q.generation.wrapping_add(1);
        q.session_id = None;
        q.staging_dirty = false;
        q.redraw_requested = false;
        q.staging = None;
        q.last_presented = None;
        q.recycle = None;
    }
    // 4. Release the native window after any active `present_rgba` finishes.
    if let Ok(mut current) = SURFACE_SINK.window.lock() {
        *current = None;
    }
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
