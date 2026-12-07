use std::ffi::c_void;
use std::mem::{MaybeUninit, offset_of, size_of};
use std::ptr;
use std::sync::{Arc, LazyLock, Mutex};

use rdp_core::{FramePresentSink, latest_published_frame, set_global_frame_present_sink};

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

// The acquired reference can cross threads. The sink mutex serializes all access.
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
    if destination_stride
        .checked_mul(rows)
        .is_none_or(|len| len > isize::MAX as usize)
    {
        return false;
    }

    let destination = buffer.bits.cast::<u8>();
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

struct AndroidSurfaceSink {
    window: Mutex<Option<NativeWindowState>>,
}

impl FramePresentSink for AndroidSurfaceSink {
    fn present_rgba(&self, width: u16, height: u16, rgba: &[u8]) -> bool {
        self.window.lock().ok().is_some_and(|mut window| {
            window
                .as_mut()
                .is_some_and(|window| window.present_rgba(width, height, rgba))
        })
    }
}

static SURFACE_SINK: LazyLock<Arc<AndroidSurfaceSink>> = LazyLock::new(|| {
    Arc::new(AndroidSurfaceSink {
        window: Mutex::new(None),
    })
});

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

    let Ok(mut current) = SURFACE_SINK.window.lock() else {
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
    let state = current.insert(state);
    let sink: Arc<dyn FramePresentSink> = (*SURFACE_SINK).clone();
    set_global_frame_present_sink(Some(sink));

    // Serialize the redraw with live presentations to keep a newer frame from being overwritten.
    if let Some((width, height, rgba)) = latest_published_frame() {
        state.present_rgba(width, height, &rgba);
    }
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
    if let Ok(mut current) = SURFACE_SINK.window.lock() {
        set_global_frame_present_sink(None);
        *current = None;
    }
}
