use std::ffi::c_void;
use std::mem::{MaybeUninit, offset_of, size_of};
use std::ptr;
use std::sync::{Arc, Condvar, LazyLock, Mutex};
use std::thread;
use std::time::Instant;

use rdp_core::stats::{record_frame_dropped, record_frame_presented, session_stat};
use rdp_core::{
    DirtyRect, FramePresentSink, active_session_id, latest_published_frame,
    set_global_frame_present_sink,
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

#[derive(Default)]
struct DirtyAccum {
    full: bool,
    rects: Vec<DirtyRect>,
}

impl DirtyAccum {
    const MAX_RECTS: usize = 32;

    fn full() -> Self {
        Self {
            full: true,
            rects: Vec::new(),
        }
    }

    fn mark_full(&mut self) {
        self.full = true;
        self.rects.clear();
    }

    fn clear(&mut self) {
        self.full = false;
        self.rects.clear();
    }

    fn add_rect(&mut self, mut rect: DirtyRect) {
        if self.full || rect.w == 0 || rect.h == 0 {
            return;
        }
        let mut index = 0;
        while index < self.rects.len() {
            let other = self.rects[index];
            let union = rect.union(other);
            let union_area = u64::from(union.w) * u64::from(union.h);
            let sum_area = u64::from(rect.w) * u64::from(rect.h)
                + u64::from(other.w) * u64::from(other.h);
            if union_area <= sum_area {
                rect = union;
                self.rects.swap_remove(index);
                index = 0;
            } else {
                index += 1;
            }
        }
        if self.rects.len() >= Self::MAX_RECTS {
            self.mark_full();
        } else {
            self.rects.push(rect);
        }
    }

    fn add_slice(&mut self, dirty: &[DirtyRect]) {
        if self.full {
            return;
        }
        if dirty.is_empty() {
            self.mark_full();
            return;
        }
        for &rect in dirty {
            self.add_rect(rect);
            if self.full {
                return;
            }
        }
    }
}

struct FrameSlot {
    width: u16,
    height: u16,
    generation: u64,
    rgba: Vec<u8>,
}

fn copy_dirty_into_slot(
    slot: &mut FrameSlot,
    slot_missed: &mut DirtyAccum,
    width: u16,
    height: u16,
    rgba: &[u8],
    dirty: &[DirtyRect],
) {
    let expected = usize::from(width) * usize::from(height) * 4;
    let needs_full = slot_missed.full
        || slot.width != width
        || slot.height != height
        || slot.rgba.len() != expected
        || dirty.is_empty();

    if needs_full {
        if slot.rgba.len() == expected {
            slot.rgba.copy_from_slice(&rgba[..expected]);
        } else {
            slot.rgba.clear();
            slot.rgba.extend_from_slice(&rgba[..expected]);
        }
    } else {
        slot_missed.add_slice(dirty);
        let frame_area = u64::from(width) * u64::from(height);
        let dirty_area: u64 = if slot_missed.full {
            frame_area
        } else {
            slot_missed
                .rects
                .iter()
                .map(|r| {
                    if r.x >= width || r.y >= height {
                        return 0;
                    }
                    let cw = r.w.min(width - r.x);
                    let ch = r.h.min(height - r.y);
                    u64::from(cw) * u64::from(ch)
                })
                .fold(0u64, u64::saturating_add)
        };

        if slot_missed.full || dirty_area.saturating_mul(5) >= frame_area.saturating_mul(4) {
            slot.rgba.copy_from_slice(&rgba[..expected]);
        } else {
            let stride = usize::from(width) * 4;
            for &rect in &slot_missed.rects {
                if rect.x >= width || rect.y >= height || rect.w == 0 || rect.h == 0 {
                    continue;
                }
                let cw = rect.w.min(width - rect.x);
                let ch = rect.h.min(height - rect.y);
                let x_bytes = usize::from(rect.x) * 4;
                let row_bytes = usize::from(cw) * 4;
                if rect.x == 0 && cw == width {
                    let start = usize::from(rect.y) * stride;
                    let end = start + usize::from(ch) * stride;
                    slot.rgba[start..end].copy_from_slice(&rgba[start..end]);
                } else {
                    for row in 0..usize::from(ch) {
                        let offset = (usize::from(rect.y) + row) * stride + x_bytes;
                        slot.rgba[offset..offset + row_bytes]
                            .copy_from_slice(&rgba[offset..offset + row_bytes]);
                    }
                }
            }
        }
    }

    slot.width = width;
    slot.height = height;
    slot_missed.clear();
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
    standby: Option<FrameSlot>,
    staging_missed: DirtyAccum,
    in_flight_missed: DirtyAccum,
    last_presented_missed: DirtyAccum,
    standby_missed: DirtyAccum,
}

impl PresentQueue {
    fn reset_buffers_for_new_generation(&mut self, session_id: Option<u64>) {
        self.generation = self.generation.wrapping_add(1);
        self.session_id = session_id;
        self.staging_dirty = false;
        self.redraw_requested = false;
        self.staging = None;
        self.last_presented = None;
        self.standby = None;
        self.staging_missed.mark_full();
        self.in_flight_missed.mark_full();
        self.last_presented_missed.mark_full();
        self.standby_missed.mark_full();
    }

    fn take_writable_slot(&mut self) -> (FrameSlot, DirtyAccum) {
        if let Some(arc) = self.staging.take() {
            let missed = std::mem::take(&mut self.staging_missed);
            if let Ok(slot) = Arc::try_unwrap(arc) {
                return (slot, missed);
            }
        }
        if let Some(slot) = self.standby.take() {
            let missed = std::mem::take(&mut self.standby_missed);
            return (slot, missed);
        }
        if let Some(arc) = self.last_presented.take() {
            match Arc::try_unwrap(arc) {
                Ok(slot) => {
                    let missed = std::mem::take(&mut self.last_presented_missed);
                    return (slot, missed);
                }
                Err(arc) => {
                    self.last_presented = Some(arc);
                }
            }
        }
        (
            FrameSlot {
                width: 0,
                height: 0,
                generation: 0,
                rgba: Vec::new(),
            },
            DirtyAccum::full(),
        )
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
                let (picked, missed) = if q.staging_dirty {
                    q.staging_dirty = false;
                    q.redraw_requested = false;
                    (q.staging.take(), std::mem::take(&mut q.staging_missed))
                } else {
                    q.redraw_requested = false;
                    (
                        q.last_presented.take(),
                        std::mem::take(&mut q.last_presented_missed),
                    )
                };
                q.in_flight = picked.clone();
                if picked.is_some() {
                    q.in_flight_missed = missed;
                } else {
                    q.in_flight_missed.clear();
                }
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
                let in_flight_missed = if q
                    .in_flight
                    .as_ref()
                    .is_some_and(|cur| Arc::ptr_eq(cur, &frame))
                {
                    q.in_flight = None;
                    std::mem::take(&mut q.in_flight_missed)
                } else {
                    DirtyAccum::full()
                };
                if frame.generation == q.generation {
                    let old_missed =
                        std::mem::replace(&mut q.last_presented_missed, in_flight_missed);
                    if let Some(old) = q.last_presented.replace(frame)
                        && let Ok(old_slot) = Arc::try_unwrap(old)
                    {
                        q.standby = Some(old_slot);
                        q.standby_missed = old_missed;
                    }
                } else if q.session_id.is_some()
                    && q.standby.is_none()
                    && let Ok(slot) = Arc::try_unwrap(frame)
                {
                    q.standby = Some(slot);
                    q.standby_missed.mark_full();
                }
            }
        }
    }

    fn enqueue_frame(
        &self,
        session_id: u64,
        width: u16,
        height: u16,
        rgba: &[u8],
        dirty: &[DirtyRect],
    ) -> bool {
        let Some(expected) = usize::from(width)
            .checked_mul(usize::from(height))
            .and_then(|px| px.checked_mul(4))
        else {
            return false;
        };
        if width == 0 || height == 0 || rgba.len() < expected {
            return false;
        }

        let Ok(mut q) = self.queue.lock() else {
            return false;
        };
        if !q.has_window || !q.worker_alive {
            return false;
        }
        if q.session_id != Some(session_id) {
            q.reset_buffers_for_new_generation(Some(session_id));
        }
        if q.staging_dirty {
            record_frame_dropped();
        }

        let generation = q.generation;
        let (mut slot, mut slot_missed) = q.take_writable_slot();
        if slot.generation != generation {
            slot_missed.mark_full();
        }
        copy_dirty_into_slot(&mut slot, &mut slot_missed, width, height, rgba, dirty);
        slot.generation = generation;

        if let Some(in_flight) = q.in_flight.as_ref()
            && in_flight.generation == generation
        {
            if in_flight.width != width || in_flight.height != height {
                q.in_flight_missed.mark_full();
            } else {
                q.in_flight_missed.add_slice(dirty);
            }
        }
        if let Some(last) = q.last_presented.as_ref() {
            if last.width != width || last.height != height {
                q.last_presented_missed.mark_full();
            } else {
                q.last_presented_missed.add_slice(dirty);
            }
        }
        if let Some(standby) = q.standby.as_ref() {
            if standby.width != width || standby.height != height {
                q.standby_missed.mark_full();
            } else {
                q.standby_missed.add_slice(dirty);
            }
        }

        q.staging = Some(Arc::new(slot));
        q.staging_missed.clear();
        q.staging_dirty = true;
        self.wake.notify_one();
        true
    }

    /// Seeds a newly attached surface with a fallback snapshot only if the session is still
    /// active and no live frame has been queued or presented yet.
    fn seed_snapshot_if_empty(&self, session_id: u64, width: u16, height: u16, mut rgba: Vec<u8>) {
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
        rgba.truncate(expected);
        let generation = q.generation;
        q.staging = Some(Arc::new(FrameSlot {
            width,
            height,
            generation,
            rgba,
        }));
        q.staging_missed.clear();
        q.in_flight_missed.mark_full();
        q.last_presented_missed.mark_full();
        q.standby_missed.mark_full();
        q.staging_dirty = true;
        self.wake.notify_one();
    }
}

impl FramePresentSink for AndroidSurfaceSink {
    fn present_rgba(
        &self,
        session_id: u64,
        width: u16,
        height: u16,
        rgba: &[u8],
        dirty: &[DirtyRect],
    ) -> bool {
        self.enqueue_frame(session_id, width, height, rgba, dirty)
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
            q.reset_buffers_for_new_generation(None);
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
            q.reset_buffers_for_new_generation(current_session);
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
        q.reset_buffers_for_new_generation(None);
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dirty_accum_merges_overlapping_and_promotes_on_overflow() {
        let mut accum = DirtyAccum::default();
        accum.add_slice(&[
            DirtyRect {
                x: 0,
                y: 0,
                w: 4,
                h: 4,
            },
            DirtyRect {
                x: 2,
                y: 0,
                w: 4,
                h: 4,
            },
            DirtyRect {
                x: 1,
                y: 1,
                w: 0,
                h: 4,
            },
        ]);
        assert!(!accum.full);
        assert_eq!(
            accum.rects,
            vec![DirtyRect {
                x: 0,
                y: 0,
                w: 6,
                h: 4,
            }]
        );

        accum.clear();
        for i in 0..=DirtyAccum::MAX_RECTS {
            accum.add_rect(DirtyRect {
                x: (i as u16) * 4,
                y: (i as u16) * 4,
                w: 1,
                h: 1,
            });
        }
        assert!(accum.full);
        assert!(accum.rects.is_empty());

        accum.clear();
        accum.add_slice(&[]);
        assert!(accum.full);
    }

    #[test]
    fn copy_dirty_into_slot_copies_only_accumulated_and_new_damage() {
        let w = 16u16;
        let h = 16u16;
        let mut slot = FrameSlot {
            width: w,
            height: h,
            generation: 1,
            rgba: [1u8, 2, 3, 4].repeat(usize::from(w) * usize::from(h)),
        };
        let mut missed = DirtyAccum::default();
        missed.add_rect(DirtyRect {
            x: 2,
            y: 2,
            w: 2,
            h: 2,
        });
        let incoming = [9u8, 8, 7, 6].repeat(usize::from(w) * usize::from(h));
        let dirty = [DirtyRect {
            x: 10,
            y: 10,
            w: 2,
            h: 2,
        }];

        copy_dirty_into_slot(&mut slot, &mut missed, w, h, &incoming, &dirty);
        assert!(!missed.full && missed.rects.is_empty());

        let px = |x: u16, y: u16| {
            let idx = (usize::from(y) * usize::from(w) + usize::from(x)) * 4;
            &slot.rgba[idx..idx + 4]
        };
        assert_eq!(px(2, 2), &[9, 8, 7, 6]);
        assert_eq!(px(3, 3), &[9, 8, 7, 6]);
        assert_eq!(px(10, 10), &[9, 8, 7, 6]);
        assert_eq!(px(11, 11), &[9, 8, 7, 6]);
        assert_eq!(px(0, 0), &[1, 2, 3, 4]);
        assert_eq!(px(5, 5), &[1, 2, 3, 4]);
    }

    #[test]
    fn copy_dirty_into_slot_promotes_large_damage_and_resizes() {
        let mut slot = FrameSlot {
            width: 10,
            height: 10,
            generation: 1,
            rgba: [1u8, 1, 1, 1].repeat(100),
        };
        let mut missed = DirtyAccum::default();
        let incoming = [7u8, 7, 7, 7].repeat(100);
        // 80% coverage promotes to full copy.
        copy_dirty_into_slot(
            &mut slot,
            &mut missed,
            10,
            10,
            &incoming,
            &[DirtyRect {
                x: 0,
                y: 0,
                w: 8,
                h: 10,
            }],
        );
        assert_eq!(slot.rgba, incoming);

        // Resize triggers reallocation + full copy.
        let resized = [5u8, 4, 3, 2].repeat(6 * 4);
        copy_dirty_into_slot(
            &mut slot,
            &mut missed,
            6,
            4,
            &resized,
            &[DirtyRect {
                x: 0,
                y: 0,
                w: 1,
                h: 1,
            }],
        );
        assert_eq!((slot.width, slot.height), (6, 4));
        assert_eq!(slot.rgba, resized);
    }
}
