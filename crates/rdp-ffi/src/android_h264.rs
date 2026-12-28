use std::ffi::{CStr, c_char, c_int, c_void};
use std::mem::offset_of;
use std::ptr;
use std::sync::{Once, OnceLock};
use std::time::{Duration, Instant};

use rdp_core::BandwidthMode;
use rdp_core::h264::{
    DecodedFrame, DecoderError, DecoderResult, H264Decoder, Yuv420Frame,
    create_software_h264_decoder, set_h264_decoder_factory,
};
use rdp_core::stats::{h264_backend, h264_fallback, record_h264_backend, record_h264_fallback};
use tracing::{info, warn};

// Android Bionic `<dlfcn.h>` defines different `RTLD_NOW` values for LP64 vs ILP32.
#[cfg(target_pointer_width = "64")]
const RTLD_NOW: c_int = 0x00002;
#[cfg(target_pointer_width = "32")]
const RTLD_NOW: c_int = 0x00000;

const ANDROID_LOG_INFO: c_int = 4;
const ANDROID_LOG_WARN: c_int = 5;

const AMEDIA_OK: i32 = 0;
const AMEDIACODEC_INFO_TRY_AGAIN_LATER: isize = -1;
const AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED: isize = -2;
const AMEDIACODEC_INFO_OUTPUT_BUFFERS_CHANGED: isize = -3;
const AMEDIACODEC_BUFFER_FLAG_CODEC_CONFIG: u32 = 2;

const COLOR_FORMAT_YUV420_PLANAR: i32 = 19;
const COLOR_FORMAT_YUV420_PACKED_PLANAR: i32 = 20;
const COLOR_FORMAT_YUV420_SEMI_PLANAR: i32 = 21;
const COLOR_FORMAT_YUV420_PACKED_SEMI_PLANAR: i32 = 39;
const COLOR_FORMAT_YUV420_FLEXIBLE: i32 = 0x7F42_0888;
const QOMX_COLOR_FORMAT_YUV420_PACKED_SEMI_PLANAR_32M: i32 = 0x7FA3_0C06;
const QOMX_COLOR_FORMAT_YUV420_PACKED_SEMI_PLANAR_32M_MULTI_VIEW: i32 = 0x7FA3_0C09;

const CANDIDATE_COLOR_FORMATS: [i32; 3] = [
    COLOR_FORMAT_YUV420_SEMI_PLANAR,
    COLOR_FORMAT_YUV420_PLANAR,
    COLOR_FORMAT_YUV420_FLEXIBLE,
];

const INPUT_DEQUEUE_TIMEOUT_US: i64 = 10_000;
const FIRST_FRAME_OUTPUT_BUDGET: Duration = Duration::from_millis(150);
const STEADY_FRAME_OUTPUT_BUDGET: Duration = Duration::from_millis(50);
const MAX_CONSECUTIVE_TIMEOUTS: u32 = 4;

#[link(name = "dl")]
unsafe extern "C" {
    fn dlopen(filename: *const c_char, flags: c_int) -> *mut c_void;
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
}

#[link(name = "log")]
unsafe extern "C" {
    fn __android_log_print(prio: c_int, tag: *const c_char, fmt: *const c_char, ...) -> c_int;
}

fn log_info(msg: &str) {
    info!("{msg}");
    let len = msg.len().min(c_int::MAX as usize) as c_int;
    // SAFETY: Tag and format are static NUL-terminated C strings; `%.*s` reads at most `len` bytes.
    unsafe {
        let _ = __android_log_print(
            ANDROID_LOG_INFO,
            c"AerRdpH264".as_ptr(),
            c"%.*s".as_ptr(),
            len,
            msg.as_ptr().cast::<c_char>(),
        );
    }
}

fn log_warn(msg: &str) {
    warn!("{msg}");
    let len = msg.len().min(c_int::MAX as usize) as c_int;
    // SAFETY: Tag and format are static NUL-terminated C strings; `%.*s` reads at most `len` bytes.
    unsafe {
        let _ = __android_log_print(
            ANDROID_LOG_WARN,
            c"AerRdpH264".as_ptr(),
            c"%.*s".as_ptr(),
            len,
            msg.as_ptr().cast::<c_char>(),
        );
    }
}

#[repr(C)]
struct AMediaCodec {
    _private: [u8; 0],
}

#[repr(C)]
struct AMediaFormat {
    _private: [u8; 0],
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct AMediaCodecBufferInfo {
    offset: i32,
    size: i32,
    presentation_time_us: i64,
    flags: u32,
}

const _: () = {
    assert!(offset_of!(AMediaCodecBufferInfo, offset) == 0);
    assert!(offset_of!(AMediaCodecBufferInfo, size) == 4);
    assert!(offset_of!(AMediaCodecBufferInfo, presentation_time_us) == 8);
    assert!(offset_of!(AMediaCodecBufferInfo, flags) == 16);
    #[cfg(not(target_arch = "x86"))]
    assert!(std::mem::size_of::<AMediaCodecBufferInfo>() == 24);
};

struct MediaNdkApi {
    codec_create_decoder_by_type: unsafe extern "C" fn(*const c_char) -> *mut AMediaCodec,
    codec_delete: unsafe extern "C" fn(*mut AMediaCodec) -> i32,
    codec_configure: unsafe extern "C" fn(
        *mut AMediaCodec,
        *const AMediaFormat,
        *mut c_void,
        *mut c_void,
        u32,
    ) -> i32,
    codec_start: unsafe extern "C" fn(*mut AMediaCodec) -> i32,
    codec_stop: unsafe extern "C" fn(*mut AMediaCodec) -> i32,
    #[allow(dead_code)]
    codec_flush: unsafe extern "C" fn(*mut AMediaCodec) -> i32,
    codec_dequeue_input_buffer: unsafe extern "C" fn(*mut AMediaCodec, i64) -> isize,
    codec_get_input_buffer: unsafe extern "C" fn(*mut AMediaCodec, usize, *mut usize) -> *mut u8,
    codec_queue_input_buffer:
        unsafe extern "C" fn(*mut AMediaCodec, usize, isize, usize, u64, u32) -> i32,
    codec_dequeue_output_buffer:
        unsafe extern "C" fn(*mut AMediaCodec, *mut AMediaCodecBufferInfo, i64) -> isize,
    codec_get_output_buffer: unsafe extern "C" fn(*mut AMediaCodec, usize, *mut usize) -> *mut u8,
    codec_release_output_buffer: unsafe extern "C" fn(*mut AMediaCodec, usize, bool) -> i32,
    codec_get_output_format: unsafe extern "C" fn(*mut AMediaCodec) -> *mut AMediaFormat,
    // Optional API 28+ codec introspection symbols.
    codec_get_name: Option<unsafe extern "C" fn(*mut AMediaCodec, *mut *mut c_char) -> i32>,
    codec_release_name: Option<unsafe extern "C" fn(*mut AMediaCodec, *mut c_char)>,
    format_new: unsafe extern "C" fn() -> *mut AMediaFormat,
    format_delete: unsafe extern "C" fn(*mut AMediaFormat) -> i32,
    format_set_string: unsafe extern "C" fn(*mut AMediaFormat, *const c_char, *const c_char),
    format_set_int32: unsafe extern "C" fn(*mut AMediaFormat, *const c_char, i32),
    format_set_buffer: unsafe extern "C" fn(*mut AMediaFormat, *const c_char, *const c_void, usize),
    format_get_int32: unsafe extern "C" fn(*mut AMediaFormat, *const c_char, *mut i32) -> u8,
}

fn load_mediandk_api() -> Option<&'static MediaNdkApi> {
    static API: OnceLock<Option<MediaNdkApi>> = OnceLock::new();
    API.get_or_init(|| {
        // SAFETY: `c"libmediandk.so"` is a static NUL-terminated string. The handle is
        // intentionally retained for process lifetime because the function pointers live in `'static`.
        let handle = unsafe { dlopen(c"libmediandk.so".as_ptr(), RTLD_NOW) };
        if handle.is_null() {
            log_warn("dlopen(libmediandk.so) failed; falling back to OpenH264");
            return None;
        }

        macro_rules! load_fn {
            ($sym:expr, $ty:ty) => {{
                let sym: &CStr = $sym;
                // SAFETY: `handle` is a valid dlopen handle and `sym` is NUL-terminated.
                let ptr = unsafe { dlsym(handle, sym.as_ptr()) };
                if ptr.is_null() {
                    log_warn(&format!("missing required NDK symbol in libmediandk.so: {sym:?}"));
                    return None;
                }
                // SAFETY: `ptr` is non-null and matches the Android NDK C ABI signature `$ty`.
                unsafe { std::mem::transmute::<*mut c_void, $ty>(ptr) }
            }};
        }

        macro_rules! load_opt {
            ($sym:expr, $ty:ty) => {{
                let sym: &CStr = $sym;
                // SAFETY: `handle` is a valid dlopen handle and `sym` is NUL-terminated.
                let ptr = unsafe { dlsym(handle, sym.as_ptr()) };
                if ptr.is_null() {
                    None
                } else {
                    // SAFETY: `ptr` is non-null and matches the Android NDK C ABI signature `$ty`.
                    Some(unsafe { std::mem::transmute::<*mut c_void, $ty>(ptr) })
                }
            }};
        }

        Some(MediaNdkApi {
            codec_create_decoder_by_type: load_fn!(
                c"AMediaCodec_createDecoderByType",
                unsafe extern "C" fn(*const c_char) -> *mut AMediaCodec
            ),
            codec_delete: load_fn!(
                c"AMediaCodec_delete",
                unsafe extern "C" fn(*mut AMediaCodec) -> i32
            ),
            codec_configure: load_fn!(
                c"AMediaCodec_configure",
                unsafe extern "C" fn(
                    *mut AMediaCodec,
                    *const AMediaFormat,
                    *mut c_void,
                    *mut c_void,
                    u32,
                ) -> i32
            ),
            codec_start: load_fn!(
                c"AMediaCodec_start",
                unsafe extern "C" fn(*mut AMediaCodec) -> i32
            ),
            codec_stop: load_fn!(
                c"AMediaCodec_stop",
                unsafe extern "C" fn(*mut AMediaCodec) -> i32
            ),
            codec_flush: load_fn!(
                c"AMediaCodec_flush",
                unsafe extern "C" fn(*mut AMediaCodec) -> i32
            ),
            codec_dequeue_input_buffer: load_fn!(
                c"AMediaCodec_dequeueInputBuffer",
                unsafe extern "C" fn(*mut AMediaCodec, i64) -> isize
            ),
            codec_get_input_buffer: load_fn!(
                c"AMediaCodec_getInputBuffer",
                unsafe extern "C" fn(*mut AMediaCodec, usize, *mut usize) -> *mut u8
            ),
            codec_queue_input_buffer: load_fn!(
                c"AMediaCodec_queueInputBuffer",
                unsafe extern "C" fn(*mut AMediaCodec, usize, isize, usize, u64, u32) -> i32
            ),
            codec_dequeue_output_buffer: load_fn!(
                c"AMediaCodec_dequeueOutputBuffer",
                unsafe extern "C" fn(*mut AMediaCodec, *mut AMediaCodecBufferInfo, i64) -> isize
            ),
            codec_get_output_buffer: load_fn!(
                c"AMediaCodec_getOutputBuffer",
                unsafe extern "C" fn(*mut AMediaCodec, usize, *mut usize) -> *mut u8
            ),
            codec_release_output_buffer: load_fn!(
                c"AMediaCodec_releaseOutputBuffer",
                unsafe extern "C" fn(*mut AMediaCodec, usize, bool) -> i32
            ),
            codec_get_output_format: load_fn!(
                c"AMediaCodec_getOutputFormat",
                unsafe extern "C" fn(*mut AMediaCodec) -> *mut AMediaFormat
            ),
            codec_get_name: load_opt!(
                c"AMediaCodec_getName",
                unsafe extern "C" fn(*mut AMediaCodec, *mut *mut c_char) -> i32
            ),
            codec_release_name: load_opt!(
                c"AMediaCodec_releaseName",
                unsafe extern "C" fn(*mut AMediaCodec, *mut c_char)
            ),
            format_new: load_fn!(
                c"AMediaFormat_new",
                unsafe extern "C" fn() -> *mut AMediaFormat
            ),
            format_delete: load_fn!(
                c"AMediaFormat_delete",
                unsafe extern "C" fn(*mut AMediaFormat) -> i32
            ),
            format_set_string: load_fn!(
                c"AMediaFormat_setString",
                unsafe extern "C" fn(*mut AMediaFormat, *const c_char, *const c_char)
            ),
            format_set_int32: load_fn!(
                c"AMediaFormat_setInt32",
                unsafe extern "C" fn(*mut AMediaFormat, *const c_char, i32)
            ),
            format_set_buffer: load_fn!(
                c"AMediaFormat_setBuffer",
                unsafe extern "C" fn(*mut AMediaFormat, *const c_char, *const c_void, usize)
            ),
            format_get_int32: load_fn!(
                c"AMediaFormat_getInt32",
                unsafe extern "C" fn(*mut AMediaFormat, *const c_char, *mut i32) -> u8
            ),
        })
    })
    .as_ref()
}

fn get_codec_name(api: &MediaNdkApi, codec: *mut AMediaCodec) -> Option<String> {
    let get_name = api.codec_get_name?;
    let release_name = api.codec_release_name?;
    let mut name_ptr: *mut c_char = ptr::null_mut();
    // SAFETY: `codec` is a valid AMediaCodec pointer and `name_ptr` is a valid out-pointer.
    let status = unsafe { get_name(codec, &mut name_ptr) };
    if status != AMEDIA_OK || name_ptr.is_null() {
        return None;
    }
    // SAFETY: `name_ptr` is a NUL-terminated string owned by MediaCodec until `releaseName`.
    let name = unsafe { CStr::from_ptr(name_ptr) }
        .to_string_lossy()
        .into_owned();
    // SAFETY: `name_ptr` was allocated by `AMediaCodec_getName` and must be released once.
    unsafe {
        release_name(codec, name_ptr);
    }
    Some(name)
}

fn is_platform_software_codec_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    lower.starts_with("c2.android.") || lower.starts_with("omx.google.")
}

static REGISTERED: Once = Once::new();

/// Registers the Android MediaCodec H.264 decoder factory once per process.
pub fn ensure_registered() {
    REGISTERED.call_once(|| {
        set_h264_decoder_factory(create_android_h264_decoder);
    });
}

fn create_android_h264_decoder(_bandwidth_mode: BandwidthMode) -> Option<Box<dyn H264Decoder>> {
    let Some(api) = load_mediandk_api() else {
        record_h264_fallback(h264_fallback::LIB_MISSING, 0);
        return None;
    };

    // Probe whether `video/avc` decoder instantiation succeeds and resolves to hardware.
    // SAFETY: `c"video/avc"` is a static NUL-terminated string.
    let probe = unsafe { (api.codec_create_decoder_by_type)(c"video/avc".as_ptr()) };
    if probe.is_null() {
        log_warn("AMediaCodec_createDecoderByType(video/avc) returned null; falling back to OpenH264");
        record_h264_fallback(h264_fallback::CREATE_FAILED, 0);
        return None;
    }

    let codec_name = get_codec_name(api, probe);
    // SAFETY: `probe` was just created and never started, so only delete is required.
    unsafe {
        let _ = (api.codec_delete)(probe);
    }

    if let Some(name) = codec_name {
        if is_platform_software_codec_name(&name) {
            log_warn(&format!(
                "MediaCodec resolved to software codec {name}, falling back to OpenH264"
            ));
            record_h264_fallback(h264_fallback::PLATFORM_SW_CODEC, 0);
            return None;
        }
        log_info(&format!("MediaCodec probe created: {name}"));
    } else {
        log_info("MediaCodec probe created (codec name unavailable on this API level)");
    }

    Some(Box::new(AndroidH264Decoder::new(api)))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum YuvLayout {
    Nv12,
    I420,
}

fn classify_color_format(color_format: i32) -> Option<YuvLayout> {
    match color_format {
        COLOR_FORMAT_YUV420_SEMI_PLANAR
        | COLOR_FORMAT_YUV420_PACKED_SEMI_PLANAR
        | QOMX_COLOR_FORMAT_YUV420_PACKED_SEMI_PLANAR_32M
        | QOMX_COLOR_FORMAT_YUV420_PACKED_SEMI_PLANAR_32M_MULTI_VIEW
        | COLOR_FORMAT_YUV420_FLEXIBLE => Some(YuvLayout::Nv12),
        COLOR_FORMAT_YUV420_PLANAR | COLOR_FORMAT_YUV420_PACKED_PLANAR => Some(YuvLayout::I420),
        _ => None,
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct OutputFormat {
    color_format: i32,
    layout: YuvLayout,
    stride: usize,
    slice_height: usize,
    crop_left: usize,
    crop_top: usize,
    out_w: usize,
    out_h: usize,
}

fn format_get_i32(api: &MediaNdkApi, format: *mut AMediaFormat, key: &CStr) -> Option<i32> {
    let mut value: i32 = 0;
    // SAFETY: `format` is a valid non-null AMediaFormat pointer and `key` is NUL-terminated.
    let ok = unsafe { (api.format_get_int32)(format, key.as_ptr(), &mut value) };
    if ok != 0 { Some(value) } else { None }
}

fn parse_output_format(
    api: &MediaNdkApi,
    format: *mut AMediaFormat,
) -> Result<OutputFormat, (u64, u64, &'static str)> {
    let color_format = format_get_i32(api, format, c"color-format")
        .ok_or((h264_fallback::CODEC_ERROR, 0, "missing MediaCodec color-format"))?;
    let color_detail = color_format as u32 as u64;

    let raw_width = format_get_i32(api, format, c"width");
    let raw_height = format_get_i32(api, format, c"height");
    let raw_stride = format_get_i32(api, format, c"stride");
    let raw_slice_height = format_get_i32(api, format, c"slice-height");
    let raw_crop_left = format_get_i32(api, format, c"crop-left");
    let raw_crop_top = format_get_i32(api, format, c"crop-top");
    let raw_crop_right = format_get_i32(api, format, c"crop-right");
    let raw_crop_bottom = format_get_i32(api, format, c"crop-bottom");

    log_info(&format!(
        "MediaCodec output format: color-format=0x{:08x} ({color_format}) width={raw_width:?} height={raw_height:?} stride={raw_stride:?} slice-height={raw_slice_height:?} crop=({raw_crop_left:?},{raw_crop_top:?},{raw_crop_right:?},{raw_crop_bottom:?})",
        color_format as u32
    ));

    let layout = classify_color_format(color_format).ok_or((
        h264_fallback::UNSUPPORTED_COLOR_FORMAT,
        color_detail,
        "unsupported MediaCodec YUV color format",
    ))?;

    let width = raw_width
        .and_then(|v| usize::try_from(v).ok())
        .filter(|&v| v > 0)
        .ok_or((
            h264_fallback::CODEC_ERROR,
            color_detail,
            "invalid MediaCodec output width",
        ))?;
    let height = raw_height
        .and_then(|v| usize::try_from(v).ok())
        .filter(|&v| v > 0)
        .ok_or((
            h264_fallback::CODEC_ERROR,
            color_detail,
            "invalid MediaCodec output height",
        ))?;

    let (crop_left, crop_top, out_w, out_h) = match (
        raw_crop_left,
        raw_crop_top,
        raw_crop_right,
        raw_crop_bottom,
    ) {
        (Some(cl), Some(ct), Some(cr), Some(cb)) if cl >= 0 && ct >= 0 && cr >= cl && cb >= ct => {
            let w = usize::try_from(i64::from(cr) - i64::from(cl) + 1)
                .map_err(|_| (h264_fallback::CODEC_ERROR, color_detail, "invalid crop width"))?;
            let h = usize::try_from(i64::from(cb) - i64::from(ct) + 1)
                .map_err(|_| (h264_fallback::CODEC_ERROR, color_detail, "invalid crop height"))?;
            (cl as usize, ct as usize, w, h)
        }
        _ => (0, 0, width, height),
    };

    let min_w = crop_left.checked_add(out_w).ok_or((
        h264_fallback::CODEC_ERROR,
        color_detail,
        "MediaCodec crop width overflow",
    ))?;
    let min_h = crop_top.checked_add(out_h).ok_or((
        h264_fallback::CODEC_ERROR,
        color_detail,
        "MediaCodec crop height overflow",
    ))?;

    let reported_stride = raw_stride.and_then(|v| usize::try_from(v).ok()).unwrap_or(0);
    let reported_slice_height = raw_slice_height
        .and_then(|v| usize::try_from(v).ok())
        .unwrap_or(0);

    let stride = reported_stride.max(width).max(min_w);
    let slice_height = reported_slice_height.max(height).max(min_h);

    Ok(OutputFormat {
        color_format,
        layout,
        stride,
        slice_height,
        crop_left,
        crop_top,
        out_w,
        out_h,
    })
}

enum CodecStartError {
    CreateFailed,
    PlatformSoftware,
    ConfigureFailed(i32),
}

fn try_create_and_start_codec(
    api: &MediaNdkApi,
    width: i32,
    height: i32,
    color_format: i32,
    low_latency: bool,
    csd_0: Option<&[u8]>,
    csd_1: Option<&[u8]>,
) -> Result<*mut AMediaCodec, CodecStartError> {
    // SAFETY: Static C string literal.
    let codec = unsafe { (api.codec_create_decoder_by_type)(c"video/avc".as_ptr()) };
    if codec.is_null() {
        return Err(CodecStartError::CreateFailed);
    }

    let codec_name = get_codec_name(api, codec);
    if let Some(ref name) = codec_name
        && is_platform_software_codec_name(name)
    {
        log_warn(&format!(
            "MediaCodec resolved to software codec {name}, falling back to OpenH264"
        ));
        // SAFETY: `codec` was never started.
        unsafe {
            let _ = (api.codec_delete)(codec);
        }
        return Err(CodecStartError::PlatformSoftware);
    }

    // SAFETY: Constructor takes no arguments.
    let format = unsafe { (api.format_new)() };
    if format.is_null() {
        // SAFETY: `codec` was created and never started.
        unsafe {
            let _ = (api.codec_delete)(codec);
        }
        return Err(CodecStartError::ConfigureFailed(0));
    }

    // SAFETY: `format` is valid and all keys/values are static NUL-terminated strings, i32s,
    // or valid byte slices copied by `AMediaFormat_setBuffer`.
    unsafe {
        (api.format_set_string)(format, c"mime".as_ptr(), c"video/avc".as_ptr());
        (api.format_set_int32)(format, c"width".as_ptr(), width);
        (api.format_set_int32)(format, c"height".as_ptr(), height);
        (api.format_set_int32)(format, c"color-format".as_ptr(), color_format);
        if let Some(sps) = csd_0
            && !sps.is_empty()
        {
            (api.format_set_buffer)(
                format,
                c"csd-0".as_ptr(),
                sps.as_ptr().cast::<c_void>(),
                sps.len(),
            );
        }
        if let Some(pps) = csd_1
            && !pps.is_empty()
        {
            (api.format_set_buffer)(
                format,
                c"csd-1".as_ptr(),
                pps.as_ptr().cast::<c_void>(),
                pps.len(),
            );
        }
        if low_latency {
            (api.format_set_int32)(format, c"low-latency".as_ptr(), 1);
            (api.format_set_int32)(
                format,
                c"vendor.qti-ext-dec-low-latency.enable".as_ptr(),
                1,
            );
            (api.format_set_int32)(format, c"vendor.low-latency.enable".as_ptr(), 1);
            (api.format_set_int32)(
                format,
                c"vendor.rtc-ext-dec-low-latency.enable".as_ptr(),
                1,
            );
            (api.format_set_int32)(format, c"priority".as_ptr(), 0);
        }
    }

    // SAFETY: `codec` and `format` are valid; null surface/crypto selects CPU ByteBuffer output.
    let cfg_status =
        unsafe { (api.codec_configure)(codec, format, ptr::null_mut(), ptr::null_mut(), 0) };
    // SAFETY: `AMediaCodec_configure` copies needed entries; `format` can be deleted immediately.
    unsafe {
        let _ = (api.format_delete)(format);
    }
    if cfg_status != AMEDIA_OK {
        log_warn(&format!(
            "AMediaCodec_configure failed: status={cfg_status} size={width}x{height} color_format=0x{:08x} low_latency={low_latency}",
            color_format as u32
        ));
        // SAFETY: `codec` was never started.
        unsafe {
            let _ = (api.codec_delete)(codec);
        }
        return Err(CodecStartError::ConfigureFailed(cfg_status));
    }

    // SAFETY: `codec` was configured successfully.
    let start_status = unsafe { (api.codec_start)(codec) };
    if start_status != AMEDIA_OK {
        log_warn(&format!(
            "AMediaCodec_start failed: status={start_status} size={width}x{height} color_format=0x{:08x} low_latency={low_latency}",
            color_format as u32
        ));
        // SAFETY: `start` failed so codec is not running; delete only.
        unsafe {
            let _ = (api.codec_delete)(codec);
        }
        return Err(CodecStartError::ConfigureFailed(start_status));
    }

    let name_display = codec_name.as_deref().unwrap_or("<unknown>");
    log_info(&format!(
        "MediaCodec created: {name_display} ({width}x{height}, color_format=0x{:08x}, low_latency={low_latency}, csd0={}, csd1={})",
        color_format as u32,
        csd_0.is_some(),
        csd_1.is_some(),
    ));
    Ok(codec)
}

struct AndroidH264Decoder {
    api: &'static MediaNdkApi,
    /// INVARIANT: Whenever `Some(codec)`, `codec` is in the started state and owned exclusively.
    codec: Option<*mut AMediaCodec>,
    configured_size: Option<(u32, u32)>,
    output_format: Option<OutputFormat>,
    annex_b_buf: Vec<u8>,
    fallback_seed_buf: Vec<u8>,
    cached_sps: Option<Vec<u8>>,
    cached_pps: Option<Vec<u8>>,
    pts_us: u64,
    first_frame_pending: bool,
    consecutive_timeouts: u32,
    fallback: Option<Box<dyn H264Decoder>>,
    fallback_info: Option<(u64, u64)>,
}

// SAFETY: `AndroidH264Decoder` owns its `*mut AMediaCodec` handle exclusively and all mutations
// require `&mut self` (or `Drop`).
unsafe impl Send for AndroidH264Decoder {}

impl Drop for AndroidH264Decoder {
    fn drop(&mut self) {
        self.destroy_codec();
    }
}

impl AndroidH264Decoder {
    fn new(api: &'static MediaNdkApi) -> Self {
        Self {
            api,
            codec: None,
            configured_size: None,
            output_format: None,
            annex_b_buf: Vec::new(),
            fallback_seed_buf: Vec::new(),
            cached_sps: None,
            cached_pps: None,
            pts_us: 0,
            first_frame_pending: true,
            consecutive_timeouts: 0,
            fallback: None,
            fallback_info: None,
        }
    }

    fn destroy_codec(&mut self) {
        if let Some(codec) = self.codec.take() {
            // SAFETY: Invariant guarantees `codec` is started and owned exclusively.
            unsafe {
                let _ = (self.api.codec_stop)(codec);
                let _ = (self.api.codec_delete)(codec);
            }
        }
        self.configured_size = None;
        self.output_format = None;
        self.first_frame_pending = true;
    }

    fn configure_codec(&mut self, width: u32, height: u32) -> Result<(), (u64, u64, &'static str)> {
        self.destroy_codec();
        let w = i32::try_from(width)
            .map_err(|_| (h264_fallback::SPS_PARSE_FAILED, 0, "SPS width exceeds i32"))?;
        let h = i32::try_from(height)
            .map_err(|_| (h264_fallback::SPS_PARSE_FAILED, 0, "SPS height exceeds i32"))?;
        if w <= 0 || h <= 0 {
            return Err((
                h264_fallback::SPS_PARSE_FAILED,
                0,
                "SPS dimensions must be positive",
            ));
        }

        let csd_0 = self.cached_sps.as_deref();
        let csd_1 = self.cached_pps.as_deref();
        let mut last_status: i32 = 0;

        for color_format in CANDIDATE_COLOR_FORMATS {
            for low_latency in [true, false] {
                match try_create_and_start_codec(
                    self.api,
                    w,
                    h,
                    color_format,
                    low_latency,
                    csd_0,
                    csd_1,
                ) {
                    Ok(codec) => {
                        self.codec = Some(codec);
                        self.configured_size = Some((width, height));
                        self.output_format = None;
                        self.first_frame_pending = true;
                        self.consecutive_timeouts = 0;
                        return Ok(());
                    }
                    Err(CodecStartError::CreateFailed) => {
                        return Err((
                            h264_fallback::CREATE_FAILED,
                            0,
                            "AMediaCodec_createDecoderByType returned null",
                        ));
                    }
                    Err(CodecStartError::PlatformSoftware) => {
                        return Err((
                            h264_fallback::PLATFORM_SW_CODEC,
                            0,
                            "MediaCodec resolved to platform software codec",
                        ));
                    }
                    Err(CodecStartError::ConfigureFailed(status)) => {
                        last_status = status;
                    }
                }
            }
        }

        Err((
            h264_fallback::CONFIGURE_FAILED,
            last_status as u32 as u64,
            "failed to configure/start MediaCodec video/avc decoder",
        ))
    }

    fn query_output_format(
        &mut self,
        codec: *mut AMediaCodec,
    ) -> Result<OutputFormat, (u64, u64, &'static str)> {
        // SAFETY: `codec` is started and valid.
        let fmt_ptr = unsafe { (self.api.codec_get_output_format)(codec) };
        if fmt_ptr.is_null() {
            return Err((
                h264_fallback::CODEC_ERROR,
                0,
                "AMediaCodec_getOutputFormat returned null",
            ));
        }
        let parsed = parse_output_format(self.api, fmt_ptr);
        // SAFETY: `fmt_ptr` was returned by `AMediaCodec_getOutputFormat` and must be deleted.
        unsafe {
            let _ = (self.api.format_delete)(fmt_ptr);
        }
        let fmt = parsed?;
        self.output_format = Some(fmt);
        Ok(fmt)
    }

    fn queue_input_packet(
        &mut self,
        codec: *mut AMediaCodec,
        from_avc: bool,
        raw_data: &[u8],
        flags: u32,
    ) -> Result<i64, QueueInputFailure> {
        // SAFETY: `codec` is started and valid.
        let idx = unsafe { (self.api.codec_dequeue_input_buffer)(codec, INPUT_DEQUEUE_TIMEOUT_US) };
        if idx == AMEDIACODEC_INFO_TRY_AGAIN_LATER {
            return Err(QueueInputFailure::Busy);
        }
        if idx < 0 {
            return Err(QueueInputFailure::Fatal(
                idx as i32 as u32 as u64,
                "AMediaCodec_dequeueInputBuffer failed",
            ));
        }

        let input = if from_avc {
            self.annex_b_buf.as_slice()
        } else {
            raw_data
        };
        let mut buf_size: usize = 0;
        // SAFETY: `idx >= 0` was just returned by `dequeueInputBuffer`.
        let buf_ptr =
            unsafe { (self.api.codec_get_input_buffer)(codec, idx as usize, &mut buf_size) };
        if buf_ptr.is_null() || buf_size < input.len() {
            return Err(QueueInputFailure::Fatal(
                0,
                "MediaCodec input buffer null or smaller than H.264 packet",
            ));
        }

        // SAFETY: `buf_ptr` is valid for `buf_size >= input.len()` bytes and non-overlapping.
        unsafe {
            ptr::copy_nonoverlapping(input.as_ptr(), buf_ptr, input.len());
        }

        let pts = if flags & AMEDIACODEC_BUFFER_FLAG_CODEC_CONFIG != 0 {
            0
        } else {
            let p = self.pts_us;
            self.pts_us = self.pts_us.saturating_add(16_667);
            p
        };

        // SAFETY: `idx` is owned by caller until `queueInputBuffer` succeeds; offset 0, len <= buf_size.
        let status = unsafe {
            (self.api.codec_queue_input_buffer)(codec, idx as usize, 0, input.len(), pts, flags)
        };
        if status != AMEDIA_OK {
            return Err(QueueInputFailure::Fatal(
                status as u32 as u64,
                "AMediaCodec_queueInputBuffer failed",
            ));
        }
        Ok(pts.min(i64::MAX as u64) as i64)
    }

    #[allow(clippy::too_many_arguments)]
    fn handle_output_timeout<T>(
        &mut self,
        timeout_msg: &'static str,
        downgrade_msg: &'static str,
        detail: u64,
        from_avc: bool,
        raw_data: &[u8],
        has_sps: bool,
        has_pps: bool,
        sw_decode: fn(&mut dyn H264Decoder, &[u8]) -> DecoderResult<T>,
    ) -> DecoderResult<T> {
        self.consecutive_timeouts += 1;
        if self.consecutive_timeouts >= MAX_CONSECUTIVE_TIMEOUTS {
            return self.downgrade_and_decode(
                h264_fallback::OUTPUT_TIMEOUT,
                detail,
                downgrade_msg,
                from_avc,
                raw_data,
                has_sps,
                has_pps,
                sw_decode,
            );
        }
        Err(DecoderError::msg(timeout_msg))
    }

    #[allow(clippy::too_many_arguments)]
    fn downgrade_and_decode<T>(
        &mut self,
        fallback_reason: u64,
        detail: u64,
        reason_msg: &str,
        from_avc: bool,
        raw_data: &[u8],
        has_sps: bool,
        has_pps: bool,
        sw_decode: fn(&mut dyn H264Decoder, &[u8]) -> DecoderResult<T>,
    ) -> DecoderResult<T> {
        log_warn(&format!(
            "Android MediaCodec H.264 decoder downgrading permanently to OpenH264: reason={fallback_reason} detail=0x{detail:x} ({reason_msg})"
        ));
        record_h264_fallback(fallback_reason, detail);
        self.fallback_info = Some((fallback_reason, detail));
        self.destroy_codec();

        let mut sw = create_software_h264_decoder()?;
        self.fallback_seed_buf.clear();
        if !has_sps
            && let Some(sps) = self.cached_sps.as_ref()
        {
            self.fallback_seed_buf.extend_from_slice(sps);
        }
        if !has_pps
            && let Some(pps) = self.cached_pps.as_ref()
        {
            self.fallback_seed_buf.extend_from_slice(pps);
        }
        let packet = if from_avc {
            self.annex_b_buf.as_slice()
        } else {
            raw_data
        };
        self.fallback_seed_buf.extend_from_slice(packet);

        let result = sw_decode(sw.as_mut(), &self.fallback_seed_buf);
        self.fallback = Some(sw);
        result
    }

    fn decode_mediacodec_picture<T>(
        &mut self,
        data: &[u8],
        convert: impl FnOnce(&[u8], OutputFormat) -> Result<T, (u64, u64, &'static str)>,
        sw_decode: fn(&mut dyn H264Decoder, &[u8]) -> DecoderResult<T>,
    ) -> DecoderResult<T> {
        if let Some(ref mut sw) = self.fallback {
            if let Some((reason, detail)) = self.fallback_info {
                record_h264_fallback(reason, detail);
            } else {
                record_h264_backend(h264_backend::BUNDLED_SOFTWARE);
            }
            return sw_decode(sw.as_mut(), data);
        }
        if data.is_empty() {
            return Err(DecoderError::msg("empty H.264 packet"));
        }

        let from_avc = is_avc_format(data);
        if from_avc {
            avc_to_annex_b_into(data, &mut self.annex_b_buf);
        }

        let scan = {
            let annex_b = if from_avc {
                self.annex_b_buf.as_slice()
            } else {
                data
            };
            scan_annex_b_packet(annex_b)
        };

        let mut new_sps_dims: Option<(u32, u32)> = None;
        let mut sps_parse_failed = false;
        if let Some((start, end)) = scan.sps {
            let nal = if from_avc {
                &self.annex_b_buf[start..end]
            } else {
                &data[start..end]
            };
            let mut cached = Vec::with_capacity(4 + nal.len());
            cached.extend_from_slice(&[0x00, 0x00, 0x00, 0x01]);
            cached.extend_from_slice(nal);
            self.cached_sps = Some(cached);
            match parse_sps_dimensions(nal) {
                Some(dims) => new_sps_dims = Some(dims),
                None => sps_parse_failed = true,
            }
        }
        if let Some((start, end)) = scan.pps {
            let nal = if from_avc {
                &self.annex_b_buf[start..end]
            } else {
                &data[start..end]
            };
            let mut cached = Vec::with_capacity(4 + nal.len());
            cached.extend_from_slice(&[0x00, 0x00, 0x00, 0x01]);
            cached.extend_from_slice(nal);
            self.cached_pps = Some(cached);
        }

        let has_sps = scan.sps.is_some();
        let has_pps = scan.pps.is_some();

        if sps_parse_failed {
            return self.downgrade_and_decode(
                h264_fallback::SPS_PARSE_FAILED,
                0,
                "failed to parse H.264 SPS dimensions",
                from_avc,
                data,
                has_sps,
                has_pps,
                sw_decode,
            );
        }

        if let Some(dims) = new_sps_dims
            && (self.configured_size != Some(dims) || self.codec.is_none())
            && let Err((reason, detail, msg)) = self.configure_codec(dims.0, dims.1)
        {
            return self.downgrade_and_decode(
                reason, detail, msg, from_avc, data, has_sps, has_pps, sw_decode,
            );
        }

        let Some(codec) = self.codec else {
            return Err(DecoderError::msg(
                "waiting for H.264 SPS before configuring MediaCodec",
            ));
        };

        if !scan.has_vcl_slice {
            if (has_sps || has_pps)
                && let Err(QueueInputFailure::Fatal(detail, msg)) = self.queue_input_packet(
                    codec,
                    from_avc,
                    data,
                    AMEDIACODEC_BUFFER_FLAG_CODEC_CONFIG,
                )
            {
                return self.downgrade_and_decode(
                    h264_fallback::CODEC_ERROR,
                    detail,
                    msg,
                    from_avc,
                    data,
                    has_sps,
                    has_pps,
                    sw_decode,
                );
            }
            return Err(DecoderError::msg(
                "H.264 codec config packet without video slice",
            ));
        }

        let expected_pts_us = match self.queue_input_packet(codec, from_avc, data, 0) {
            Ok(pts) => pts,
            Err(QueueInputFailure::Busy) => {
                self.consecutive_timeouts += 1;
                if self.consecutive_timeouts >= MAX_CONSECUTIVE_TIMEOUTS {
                    return self.downgrade_and_decode(
                        h264_fallback::OUTPUT_TIMEOUT,
                        1,
                        "MediaCodec input buffer repeatedly busy",
                        from_avc,
                        data,
                        has_sps,
                        has_pps,
                        sw_decode,
                    );
                }
                return Err(DecoderError::msg("MediaCodec input buffer busy"));
            }
            Err(QueueInputFailure::Fatal(detail, msg)) => {
                return self.downgrade_and_decode(
                    h264_fallback::CODEC_ERROR,
                    detail,
                    msg,
                    from_avc,
                    data,
                    has_sps,
                    has_pps,
                    sw_decode,
                );
            }
        };

        let budget = if self.first_frame_pending {
            FIRST_FRAME_OUTPUT_BUDGET
        } else {
            STEADY_FRAME_OUTPUT_BUDGET
        };
        let deadline = Instant::now() + budget;

        let (out_idx, info) = loop {
            let remaining_us = deadline
                .saturating_duration_since(Instant::now())
                .as_micros()
                .min(i64::MAX as u128) as i64;
            let mut info = AMediaCodecBufferInfo::default();
            // SAFETY: `codec` is started and `info` is a valid mutable pointer.
            let status =
                unsafe { (self.api.codec_dequeue_output_buffer)(codec, &mut info, remaining_us) };

            if status == AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED {
                if let Err((reason, detail, msg)) = self.query_output_format(codec) {
                    return self.downgrade_and_decode(
                        reason, detail, msg, from_avc, data, has_sps, has_pps, sw_decode,
                    );
                }
                continue;
            }
            if status == AMEDIACODEC_INFO_OUTPUT_BUFFERS_CHANGED {
                continue;
            }
            if status == AMEDIACODEC_INFO_TRY_AGAIN_LATER {
                if Instant::now() < deadline {
                    continue;
                }
                return self.handle_output_timeout(
                    "MediaCodec output buffer timed out",
                    "MediaCodec exceeded consecutive synchronous output timeouts",
                    2,
                    from_avc,
                    data,
                    has_sps,
                    has_pps,
                    sw_decode,
                );
            }
            if status < 0 {
                return self.downgrade_and_decode(
                    h264_fallback::CODEC_ERROR,
                    status as i32 as u32 as u64,
                    "AMediaCodec_dequeueOutputBuffer returned error",
                    from_avc,
                    data,
                    has_sps,
                    has_pps,
                    sw_decode,
                );
            }

            let out_idx = status as usize;

            if info.size == 0 || (info.flags & AMEDIACODEC_BUFFER_FLAG_CODEC_CONFIG) != 0 {
                // SAFETY: Release empty/config output buffer back to MediaCodec.
                unsafe {
                    let _ = (self.api.codec_release_output_buffer)(codec, out_idx, false);
                }
                if Instant::now() < deadline {
                    continue;
                }
                return self.handle_output_timeout(
                    "MediaCodec produced no picture",
                    "MediaCodec produced no decoded frame within timeout",
                    3,
                    from_avc,
                    data,
                    has_sps,
                    has_pps,
                    sw_decode,
                );
            }

            if info.presentation_time_us < expected_pts_us {
                // Discard stale output frames left in the HW pipeline after an earlier timeout
                // so partial-region blits never stay 1 frame behind.
                // SAFETY: `out_idx` was dequeued and must be released back to MediaCodec.
                unsafe {
                    let _ = (self.api.codec_release_output_buffer)(codec, out_idx, false);
                }
                if Instant::now() < deadline {
                    continue;
                }
                return self.handle_output_timeout(
                    "MediaCodec output buffer lagged behind expected PTS",
                    "MediaCodec stayed lagged behind expected PTS within output budget",
                    4,
                    from_avc,
                    data,
                    has_sps,
                    has_pps,
                    sw_decode,
                );
            }

            break (out_idx, info);
        };

        let format_result = match self.output_format {
            Some(fmt) => Ok(fmt),
            None => self.query_output_format(codec),
        };

        let mut buf_cap: usize = 0;
        // SAFETY: `out_idx` was dequeued and remains valid until `releaseOutputBuffer`.
        let buf_ptr = unsafe { (self.api.codec_get_output_buffer)(codec, out_idx, &mut buf_cap) };

        let convert_result: Result<T, (u64, u64, &'static str)> = (|| {
            let fmt = format_result?;
            let cf_detail = fmt.color_format as u32 as u64;
            if buf_ptr.is_null() {
                return Err((
                    h264_fallback::CODEC_ERROR,
                    cf_detail,
                    "AMediaCodec_getOutputBuffer returned null",
                ));
            }
            let offset = usize::try_from(info.offset).map_err(|_| {
                (
                    h264_fallback::CODEC_ERROR,
                    cf_detail,
                    "negative MediaCodec buffer offset",
                )
            })?;
            let size = usize::try_from(info.size).map_err(|_| {
                (
                    h264_fallback::CODEC_ERROR,
                    cf_detail,
                    "negative MediaCodec buffer size",
                )
            })?;
            let end = offset.checked_add(size).ok_or((
                h264_fallback::CODEC_ERROR,
                cf_detail,
                "MediaCodec buffer range overflow",
            ))?;
            if end > buf_cap {
                return Err((
                    h264_fallback::CODEC_ERROR,
                    cf_detail,
                    "MediaCodec buffer info exceeds buffer capacity",
                ));
            }
            // SAFETY: `buf_ptr` is valid for `buf_cap >= offset + size` bytes until release.
            let slice = unsafe { std::slice::from_raw_parts(buf_ptr.add(offset), size) };
            convert(slice, fmt)
        })();

        // SAFETY: Every dequeued output buffer MUST be released before returning or stopping.
        let release_status =
            unsafe { (self.api.codec_release_output_buffer)(codec, out_idx, false) };
        if release_status != AMEDIA_OK {
            log_warn(&format!(
                "AMediaCodec_releaseOutputBuffer returned non-OK status: {release_status}"
            ));
        }

        match convert_result {
            Ok(output) => {
                self.first_frame_pending = false;
                self.consecutive_timeouts = 0;
                record_h264_backend(h264_backend::HARDWARE);
                Ok(output)
            }
            Err((reason, detail, msg)) => self.downgrade_and_decode(
                reason, detail, msg, from_avc, data, has_sps, has_pps, sw_decode,
            ),
        }
    }
}

enum QueueInputFailure {
    Busy,
    Fatal(u64, &'static str),
}

impl H264Decoder for AndroidH264Decoder {
    fn decode(&mut self, data: &[u8]) -> DecoderResult<DecodedFrame> {
        self.decode_mediacodec_picture(data, convert_yuv_to_rgba, |sw, packet| sw.decode(packet))
    }

    fn decode_yuv420(&mut self, data: &[u8]) -> DecoderResult<Yuv420Frame> {
        self.decode_mediacodec_picture(data, convert_yuv_to_yuv420_frame, |sw, packet| {
            sw.decode_yuv420(packet)
        })
    }

    fn supports_yuv420(&self) -> bool {
        true
    }

    fn reset(&mut self) {
        if let Some(ref mut sw) = self.fallback {
            sw.reset();
            return;
        }
        self.destroy_codec();
        self.cached_sps = None;
        self.cached_pps = None;
        self.consecutive_timeouts = 0;
    }
}

// ============================================================================
// Color Conversion: NV12 & I420 -> RGBA8888 (MS-RDPEGFX 3.3.8.3.1) & Yuv420Frame
// ============================================================================

#[inline(always)]
fn clamp_u8(value: i32) -> u8 {
    value.clamp(0, 255) as u8
}

#[cfg(target_arch = "aarch64")]
#[inline(always)]
unsafe fn convert_8px_yuv_to_rgba_neon(
    y_ptr: *const u8,
    u_dup: std::arch::aarch64::uint8x8_t,
    v_dup: std::arch::aarch64::uint8x8_t,
    dst_ptr: *mut u8,
) {
    use std::arch::aarch64::{
        uint8x8x4_t, vcombine_s16, vdup_n_u8, vdupq_n_s16, vget_high_s16, vget_low_s16, vld1_u8,
        vmlal_n_s16, vmovl_u8, vqmovun_s16, vreinterpretq_s16_u16, vshll_n_s16, vshrn_n_s32,
        vst4_u8, vsubq_s16,
    };

    // SAFETY: Caller guarantees `y_ptr` is valid for 8 readable bytes and `dst_ptr` is valid for
    // 32 writable bytes (8 RGBA pixels). Bit-exact MS-RDPEGFX 3.3.8.3.1 BT.709 full-range math.
    unsafe {
        let y_u8 = vld1_u8(y_ptr);
        let y_s16 = vreinterpretq_s16_u16(vmovl_u8(y_u8));
        let bias = vdupq_n_s16(128);
        let u_s16 = vsubq_s16(vreinterpretq_s16_u16(vmovl_u8(u_dup)), bias);
        let v_s16 = vsubq_s16(vreinterpretq_s16_u16(vmovl_u8(v_dup)), bias);

        let luma_lo = vshll_n_s16::<8>(vget_low_s16(y_s16));
        let u_lo = vget_low_s16(u_s16);
        let v_lo = vget_low_s16(v_s16);
        let r_lo = vshrn_n_s32::<8>(vmlal_n_s16(luma_lo, v_lo, 403));
        let g_lo = vshrn_n_s32::<8>(vmlal_n_s16(vmlal_n_s16(luma_lo, u_lo, -48), v_lo, -120));
        let b_lo = vshrn_n_s32::<8>(vmlal_n_s16(luma_lo, u_lo, 475));

        let luma_hi = vshll_n_s16::<8>(vget_high_s16(y_s16));
        let u_hi = vget_high_s16(u_s16);
        let v_hi = vget_high_s16(v_s16);
        let r_hi = vshrn_n_s32::<8>(vmlal_n_s16(luma_hi, v_hi, 403));
        let g_hi = vshrn_n_s32::<8>(vmlal_n_s16(vmlal_n_s16(luma_hi, u_hi, -48), v_hi, -120));
        let b_hi = vshrn_n_s32::<8>(vmlal_n_s16(luma_hi, u_hi, 475));

        let r_u8 = vqmovun_s16(vcombine_s16(r_lo, r_hi));
        let g_u8 = vqmovun_s16(vcombine_s16(g_lo, g_hi));
        let b_u8 = vqmovun_s16(vcombine_s16(b_lo, b_hi));
        let a_u8 = vdup_n_u8(0xFF);

        vst4_u8(dst_ptr, uint8x8x4_t(r_u8, g_u8, b_u8, a_u8));
    }
}

fn validate_yuv_bounds(
    data_len: usize,
    fmt: OutputFormat,
) -> Result<(usize, usize, usize), (u64, u64, &'static str)> {
    let cf_detail = fmt.color_format as u32 as u64;
    if fmt.out_w == 0 || fmt.out_h == 0 {
        return Err((
            h264_fallback::CODEC_ERROR,
            cf_detail,
            "empty MediaCodec output dimensions",
        ));
    }
    let end_x = fmt.crop_left.checked_add(fmt.out_w).ok_or((
        h264_fallback::CODEC_ERROR,
        cf_detail,
        "crop_left + out_w overflow",
    ))?;
    let end_y = fmt.crop_top.checked_add(fmt.out_h).ok_or((
        h264_fallback::CODEC_ERROR,
        cf_detail,
        "crop_top + out_h overflow",
    ))?;
    if end_x > fmt.stride || end_y > fmt.slice_height {
        return Err((
            h264_fallback::CODEC_ERROR,
            cf_detail,
            "MediaCodec crop rectangle exceeds stride/slice-height",
        ));
    }
    let y_plane_size = fmt.stride.checked_mul(fmt.slice_height).ok_or((
        h264_fallback::CODEC_ERROR,
        cf_detail,
        "Y plane size overflow",
    ))?;
    if y_plane_size > data_len {
        return Err((
            h264_fallback::CODEC_ERROR,
            cf_detail,
            "MediaCodec output buffer shorter than Y plane",
        ));
    }
    let max_uv_row = (end_y - 1) >> 1;
    let max_uv_col = (end_x - 1) >> 1;
    Ok((y_plane_size, max_uv_row, max_uv_col))
}

/// Converts a MediaCodec I420 or NV12 output buffer to tightly packed RGBA8888 using
/// MS-RDPEGFX 3.3.8.3.1 BT.709 full-range integer fixed-point coefficients (matching `avc444.rs`).
fn convert_yuv_to_rgba(
    data: &[u8],
    fmt: OutputFormat,
) -> Result<DecodedFrame, (u64, u64, &'static str)> {
    let cf_detail = fmt.color_format as u32 as u64;
    let (y_plane_size, max_uv_row, max_uv_col) = validate_yuv_bounds(data.len(), fmt)?;
    let out_w_u32 = u32::try_from(fmt.out_w).map_err(|_| {
        (
            h264_fallback::CODEC_ERROR,
            cf_detail,
            "output width exceeds u32",
        )
    })?;
    let out_h_u32 = u32::try_from(fmt.out_h).map_err(|_| {
        (
            h264_fallback::CODEC_ERROR,
            cf_detail,
            "output height exceeds u32",
        )
    })?;

    let rgba_len = fmt
        .out_w
        .checked_mul(fmt.out_h)
        .and_then(|px| px.checked_mul(4))
        .ok_or((
            h264_fallback::CODEC_ERROR,
            cf_detail,
            "RGBA allocation size overflow",
        ))?;
    let row_bytes = fmt.out_w * 4;

    match fmt.layout {
        YuvLayout::Nv12 => {
            let uv_offset = y_plane_size;
            let uv_needed = uv_offset
                .checked_add(max_uv_row.checked_mul(fmt.stride).ok_or((
                    h264_fallback::CODEC_ERROR,
                    cf_detail,
                    "NV12 UV row offset overflow",
                ))?)
                .and_then(|v| v.checked_add(max_uv_col.checked_mul(2)?))
                .and_then(|v| v.checked_add(2))
                .ok_or((
                    h264_fallback::CODEC_ERROR,
                    cf_detail,
                    "NV12 UV bounds overflow",
                ))?;
            if uv_needed > data.len() {
                return Err((
                    h264_fallback::CODEC_ERROR,
                    cf_detail,
                    "NV12 output buffer shorter than required UV plane",
                ));
            }

            let mut rgba = vec![0u8; rgba_len];
            for row in 0..fmt.out_h {
                let src_y_row = fmt.crop_top + row;
                let y_start = src_y_row * fmt.stride + fmt.crop_left;
                let y_row = &data[y_start..y_start + fmt.out_w];
                let uv_row_start = uv_offset + (src_y_row >> 1) * fmt.stride;
                let dst_row = &mut rgba[row * row_bytes..(row + 1) * row_bytes];

                let mut col = 0usize;
                if (fmt.crop_left & 1) == 1 && col < fmt.out_w {
                    let uv_idx = uv_row_start + ((fmt.crop_left >> 1) << 1);
                    let u = i32::from(data[uv_idx]) - 128;
                    let v = i32::from(data[uv_idx + 1]) - 128;
                    let luma = i32::from(y_row[0]) << 8;
                    dst_row[0] = clamp_u8((luma + 403 * v) >> 8);
                    dst_row[1] = clamp_u8((luma - 48 * u - 120 * v) >> 8);
                    dst_row[2] = clamp_u8((luma + 475 * u) >> 8);
                    dst_row[3] = 0xFF;
                    col = 1;
                }

                #[cfg(target_arch = "aarch64")]
                {
                    use std::arch::aarch64::{vld2_u8, vzip1_u8, vzip2_u8};
                    while col + 16 <= fmt.out_w {
                        let uv_idx = uv_row_start + (((fmt.crop_left + col) >> 1) << 1);
                        // SAFETY: `(crop_left + col)` is even and `col + 16 <= out_w`, so
                        // `data[uv_idx..uv_idx + 16]`, `y_row[col..col + 16]`, and
                        // `dst_row[col * 4..col * 4 + 64]` are all in bounds.
                        unsafe {
                            let uv = vld2_u8(data.as_ptr().add(uv_idx));
                            let u_lo = vzip1_u8(uv.0, uv.0);
                            let v_lo = vzip1_u8(uv.1, uv.1);
                            let u_hi = vzip2_u8(uv.0, uv.0);
                            let v_hi = vzip2_u8(uv.1, uv.1);
                            let y_p = y_row.as_ptr().add(col);
                            let d_p = dst_row.as_mut_ptr().add(col * 4);
                            convert_8px_yuv_to_rgba_neon(y_p, u_lo, v_lo, d_p);
                            convert_8px_yuv_to_rgba_neon(y_p.add(8), u_hi, v_hi, d_p.add(32));
                        }
                        col += 16;
                    }
                    if col + 8 <= fmt.out_w {
                        let uv_idx = uv_row_start + (((fmt.crop_left + col) >> 1) << 1);
                        let mut uv_tmp = [0u8; 16];
                        uv_tmp[..8].copy_from_slice(&data[uv_idx..uv_idx + 8]);
                        // SAFETY: `uv_tmp` is 16 bytes; `y_row[col..col + 8]` has 8 bytes;
                        // `dst_row[col * 4..col * 4 + 32]` has 32 bytes.
                        unsafe {
                            let uv = vld2_u8(uv_tmp.as_ptr());
                            let u_lo = vzip1_u8(uv.0, uv.0);
                            let v_lo = vzip1_u8(uv.1, uv.1);
                            convert_8px_yuv_to_rgba_neon(
                                y_row.as_ptr().add(col),
                                u_lo,
                                v_lo,
                                dst_row.as_mut_ptr().add(col * 4),
                            );
                        }
                        col += 8;
                    }
                }

                while col + 1 < fmt.out_w {
                    let uv_idx = uv_row_start + (((fmt.crop_left + col) >> 1) << 1);
                    let u = i32::from(data[uv_idx]) - 128;
                    let v = i32::from(data[uv_idx + 1]) - 128;
                    let r_delta = 403 * v;
                    let g_delta = -48 * u - 120 * v;
                    let b_delta = 475 * u;

                    let d = col * 4;
                    let luma0 = i32::from(y_row[col]) << 8;
                    dst_row[d] = clamp_u8((luma0 + r_delta) >> 8);
                    dst_row[d + 1] = clamp_u8((luma0 + g_delta) >> 8);
                    dst_row[d + 2] = clamp_u8((luma0 + b_delta) >> 8);
                    dst_row[d + 3] = 0xFF;

                    let luma1 = i32::from(y_row[col + 1]) << 8;
                    dst_row[d + 4] = clamp_u8((luma1 + r_delta) >> 8);
                    dst_row[d + 5] = clamp_u8((luma1 + g_delta) >> 8);
                    dst_row[d + 6] = clamp_u8((luma1 + b_delta) >> 8);
                    dst_row[d + 7] = 0xFF;

                    col += 2;
                }

                if col < fmt.out_w {
                    let uv_idx = uv_row_start + (((fmt.crop_left + col) >> 1) << 1);
                    let u = i32::from(data[uv_idx]) - 128;
                    let v = i32::from(data[uv_idx + 1]) - 128;
                    let luma = i32::from(y_row[col]) << 8;
                    let d = col * 4;
                    dst_row[d] = clamp_u8((luma + 403 * v) >> 8);
                    dst_row[d + 1] = clamp_u8((luma - 48 * u - 120 * v) >> 8);
                    dst_row[d + 2] = clamp_u8((luma + 475 * u) >> 8);
                    dst_row[d + 3] = 0xFF;
                }
            }
            Ok(DecodedFrame::new(rgba, out_w_u32, out_h_u32))
        }
        YuvLayout::I420 => {
            let u_stride = fmt.stride.div_ceil(2);
            let chroma_slice_height = fmt.slice_height.div_ceil(2);
            let u_plane_size = u_stride.checked_mul(chroma_slice_height).ok_or((
                h264_fallback::CODEC_ERROR,
                cf_detail,
                "I420 chroma plane size overflow",
            ))?;
            let u_offset = y_plane_size;
            let v_offset = u_offset.checked_add(u_plane_size).ok_or((
                h264_fallback::CODEC_ERROR,
                cf_detail,
                "I420 V plane offset overflow",
            ))?;

            let chroma_last = max_uv_row
                .checked_mul(u_stride)
                .and_then(|v| v.checked_add(max_uv_col))
                .and_then(|v| v.checked_add(1))
                .ok_or((
                    h264_fallback::CODEC_ERROR,
                    cf_detail,
                    "I420 chroma bounds overflow",
                ))?;
            let u_needed = u_offset.checked_add(chroma_last).ok_or((
                h264_fallback::CODEC_ERROR,
                cf_detail,
                "I420 U bounds overflow",
            ))?;
            let v_needed = v_offset.checked_add(chroma_last).ok_or((
                h264_fallback::CODEC_ERROR,
                cf_detail,
                "I420 V bounds overflow",
            ))?;
            if u_needed > v_offset || v_needed > data.len() {
                return Err((
                    h264_fallback::CODEC_ERROR,
                    cf_detail,
                    "I420 output buffer shorter than required chroma planes",
                ));
            }

            let mut rgba = vec![0u8; rgba_len];
            for row in 0..fmt.out_h {
                let src_y_row = fmt.crop_top + row;
                let y_start = src_y_row * fmt.stride + fmt.crop_left;
                let y_row = &data[y_start..y_start + fmt.out_w];
                let chroma_row_off = (src_y_row >> 1) * u_stride;
                let u_row_start = u_offset + chroma_row_off;
                let v_row_start = v_offset + chroma_row_off;
                let dst_row = &mut rgba[row * row_bytes..(row + 1) * row_bytes];

                let mut col = 0usize;
                if (fmt.crop_left & 1) == 1 && col < fmt.out_w {
                    let c = fmt.crop_left >> 1;
                    let u = i32::from(data[u_row_start + c]) - 128;
                    let v = i32::from(data[v_row_start + c]) - 128;
                    let luma = i32::from(y_row[0]) << 8;
                    dst_row[0] = clamp_u8((luma + 403 * v) >> 8);
                    dst_row[1] = clamp_u8((luma - 48 * u - 120 * v) >> 8);
                    dst_row[2] = clamp_u8((luma + 475 * u) >> 8);
                    dst_row[3] = 0xFF;
                    col = 1;
                }

                #[cfg(target_arch = "aarch64")]
                {
                    use std::arch::aarch64::{vld1_u8, vzip1_u8, vzip2_u8};
                    while col + 16 <= fmt.out_w {
                        let c = (fmt.crop_left + col) >> 1;
                        // SAFETY: `(crop_left + col)` is even and `col + 16 <= out_w`, so
                        // `c + 7 <= max_uv_col`, giving 8 readable bytes in U and V rows,
                        // 16 readable bytes in `y_row`, and 64 writable bytes in `dst_row`.
                        unsafe {
                            let u_vec = vld1_u8(data.as_ptr().add(u_row_start + c));
                            let v_vec = vld1_u8(data.as_ptr().add(v_row_start + c));
                            let u_lo = vzip1_u8(u_vec, u_vec);
                            let v_lo = vzip1_u8(v_vec, v_vec);
                            let u_hi = vzip2_u8(u_vec, u_vec);
                            let v_hi = vzip2_u8(v_vec, v_vec);
                            let y_p = y_row.as_ptr().add(col);
                            let d_p = dst_row.as_mut_ptr().add(col * 4);
                            convert_8px_yuv_to_rgba_neon(y_p, u_lo, v_lo, d_p);
                            convert_8px_yuv_to_rgba_neon(y_p.add(8), u_hi, v_hi, d_p.add(32));
                        }
                        col += 16;
                    }
                    if col + 8 <= fmt.out_w {
                        let c = (fmt.crop_left + col) >> 1;
                        let mut u_tmp = [0u8; 8];
                        let mut v_tmp = [0u8; 8];
                        u_tmp[..4].copy_from_slice(&data[u_row_start + c..u_row_start + c + 4]);
                        v_tmp[..4].copy_from_slice(&data[v_row_start + c..v_row_start + c + 4]);
                        // SAFETY: `u_tmp`/`v_tmp` are 8 bytes; `y_row[col..col + 8]` has 8 bytes;
                        // `dst_row[col * 4..col * 4 + 32]` has 32 bytes.
                        unsafe {
                            let u_vec = vld1_u8(u_tmp.as_ptr());
                            let v_vec = vld1_u8(v_tmp.as_ptr());
                            let u_lo = vzip1_u8(u_vec, u_vec);
                            let v_lo = vzip1_u8(v_vec, v_vec);
                            convert_8px_yuv_to_rgba_neon(
                                y_row.as_ptr().add(col),
                                u_lo,
                                v_lo,
                                dst_row.as_mut_ptr().add(col * 4),
                            );
                        }
                        col += 8;
                    }
                }

                while col + 1 < fmt.out_w {
                    let c = (fmt.crop_left + col) >> 1;
                    let u = i32::from(data[u_row_start + c]) - 128;
                    let v = i32::from(data[v_row_start + c]) - 128;
                    let r_delta = 403 * v;
                    let g_delta = -48 * u - 120 * v;
                    let b_delta = 475 * u;

                    let d = col * 4;
                    let luma0 = i32::from(y_row[col]) << 8;
                    dst_row[d] = clamp_u8((luma0 + r_delta) >> 8);
                    dst_row[d + 1] = clamp_u8((luma0 + g_delta) >> 8);
                    dst_row[d + 2] = clamp_u8((luma0 + b_delta) >> 8);
                    dst_row[d + 3] = 0xFF;

                    let luma1 = i32::from(y_row[col + 1]) << 8;
                    dst_row[d + 4] = clamp_u8((luma1 + r_delta) >> 8);
                    dst_row[d + 5] = clamp_u8((luma1 + g_delta) >> 8);
                    dst_row[d + 6] = clamp_u8((luma1 + b_delta) >> 8);
                    dst_row[d + 7] = 0xFF;

                    col += 2;
                }

                if col < fmt.out_w {
                    let c = (fmt.crop_left + col) >> 1;
                    let u = i32::from(data[u_row_start + c]) - 128;
                    let v = i32::from(data[v_row_start + c]) - 128;
                    let luma = i32::from(y_row[col]) << 8;
                    let d = col * 4;
                    dst_row[d] = clamp_u8((luma + 403 * v) >> 8);
                    dst_row[d + 1] = clamp_u8((luma - 48 * u - 120 * v) >> 8);
                    dst_row[d + 2] = clamp_u8((luma + 475 * u) >> 8);
                    dst_row[d + 3] = 0xFF;
                }
            }
            Ok(DecodedFrame::new(rgba, out_w_u32, out_h_u32))
        }
    }
}

fn deinterleave_nv12_row(src_uv: &[u8], dst_u: &mut [u8], dst_v: &mut [u8]) {
    debug_assert_eq!(dst_u.len(), dst_v.len());
    debug_assert_eq!(src_uv.len(), dst_u.len() * 2);
    let n = dst_u.len();
    let mut i = 0usize;

    #[cfg(target_arch = "aarch64")]
    {
        use std::arch::aarch64::{vld2q_u8, vst1q_u8};
        let src_ptr = src_uv.as_ptr();
        let u_ptr = dst_u.as_mut_ptr();
        let v_ptr = dst_v.as_mut_ptr();
        while i + 16 <= n {
            // SAFETY: `i + 16 <= n`, so `src_ptr.add(i * 2)` has 32 readable bytes
            // and `u_ptr.add(i)` / `v_ptr.add(i)` each have 16 writable bytes.
            unsafe {
                let uv = vld2q_u8(src_ptr.add(i * 2));
                vst1q_u8(u_ptr.add(i), uv.0);
                vst1q_u8(v_ptr.add(i), uv.1);
            }
            i += 16;
        }
    }

    while i < n {
        dst_u[i] = src_uv[i * 2];
        dst_v[i] = src_uv[i * 2 + 1];
        i += 1;
    }
}

/// Extracts cropped tightly-packed Y, U, and V planes from a MediaCodec NV12 or I420 buffer
/// into a [`Yuv420Frame`] for `HighQuality` / AVC444 recombination.
fn convert_yuv_to_yuv420_frame(
    data: &[u8],
    fmt: OutputFormat,
) -> Result<Yuv420Frame, (u64, u64, &'static str)> {
    let cf_detail = fmt.color_format as u32 as u64;
    let (y_plane_size, max_uv_row, max_uv_col) = validate_yuv_bounds(data.len(), fmt)?;
    let out_w_u16 = u16::try_from(fmt.out_w).map_err(|_| {
        (
            h264_fallback::CODEC_ERROR,
            cf_detail,
            "output width exceeds u16",
        )
    })?;
    let out_h_u16 = u16::try_from(fmt.out_h).map_err(|_| {
        (
            h264_fallback::CODEC_ERROR,
            cf_detail,
            "output height exceeds u16",
        )
    })?;

    let luma_len = fmt.out_w.checked_mul(fmt.out_h).ok_or((
        h264_fallback::CODEC_ERROR,
        cf_detail,
        "Yuv420Frame luma allocation overflow",
    ))?;
    let chroma_w = fmt.out_w.div_ceil(2);
    let chroma_h = fmt.out_h.div_ceil(2);
    let chroma_len = chroma_w.checked_mul(chroma_h).ok_or((
        h264_fallback::CODEC_ERROR,
        cf_detail,
        "Yuv420Frame chroma allocation overflow",
    ))?;

    let mut y = Vec::with_capacity(luma_len);
    if fmt.crop_left == 0 && fmt.stride == fmt.out_w {
        let start = fmt.crop_top * fmt.stride;
        y.extend_from_slice(&data[start..start + luma_len]);
    } else {
        for row in 0..fmt.out_h {
            let y_start = (fmt.crop_top + row) * fmt.stride + fmt.crop_left;
            y.extend_from_slice(&data[y_start..y_start + fmt.out_w]);
        }
    }

    let src_cx = fmt.crop_left >> 1;
    let src_cy0 = fmt.crop_top >> 1;

    let (u, v) = match fmt.layout {
        YuvLayout::Nv12 => {
            let uv_offset = y_plane_size;
            let uv_needed = uv_offset
                .checked_add(max_uv_row.checked_mul(fmt.stride).ok_or((
                    h264_fallback::CODEC_ERROR,
                    cf_detail,
                    "NV12 UV row offset overflow",
                ))?)
                .and_then(|v| v.checked_add(max_uv_col.checked_mul(2)?))
                .and_then(|v| v.checked_add(2))
                .ok_or((
                    h264_fallback::CODEC_ERROR,
                    cf_detail,
                    "NV12 UV bounds overflow",
                ))?;
            if uv_needed > data.len() {
                return Err((
                    h264_fallback::CODEC_ERROR,
                    cf_detail,
                    "NV12 output buffer shorter than required UV plane",
                ));
            }

            let mut u = vec![0u8; chroma_len];
            let mut v = vec![0u8; chroma_len];
            for cy in 0..chroma_h {
                let uv_row_start = uv_offset + (src_cy0 + cy) * fmt.stride + src_cx * 2;
                let src_uv = &data[uv_row_start..uv_row_start + chroma_w * 2];
                let dst_u = &mut u[cy * chroma_w..(cy + 1) * chroma_w];
                let dst_v = &mut v[cy * chroma_w..(cy + 1) * chroma_w];
                deinterleave_nv12_row(src_uv, dst_u, dst_v);
            }
            (u, v)
        }
        YuvLayout::I420 => {
            let u_stride = fmt.stride.div_ceil(2);
            let chroma_slice_height = fmt.slice_height.div_ceil(2);
            let u_plane_size = u_stride.checked_mul(chroma_slice_height).ok_or((
                h264_fallback::CODEC_ERROR,
                cf_detail,
                "I420 chroma plane size overflow",
            ))?;
            let u_offset = y_plane_size;
            let v_offset = u_offset.checked_add(u_plane_size).ok_or((
                h264_fallback::CODEC_ERROR,
                cf_detail,
                "I420 V plane offset overflow",
            ))?;
            let chroma_last = max_uv_row
                .checked_mul(u_stride)
                .and_then(|v| v.checked_add(max_uv_col))
                .and_then(|v| v.checked_add(1))
                .ok_or((
                    h264_fallback::CODEC_ERROR,
                    cf_detail,
                    "I420 chroma bounds overflow",
                ))?;
            let u_needed = u_offset.checked_add(chroma_last).ok_or((
                h264_fallback::CODEC_ERROR,
                cf_detail,
                "I420 U bounds overflow",
            ))?;
            let v_needed = v_offset.checked_add(chroma_last).ok_or((
                h264_fallback::CODEC_ERROR,
                cf_detail,
                "I420 V bounds overflow",
            ))?;
            if u_needed > v_offset || v_needed > data.len() {
                return Err((
                    h264_fallback::CODEC_ERROR,
                    cf_detail,
                    "I420 output buffer shorter than required chroma planes",
                ));
            }

            let mut u = Vec::with_capacity(chroma_len);
            let mut v = Vec::with_capacity(chroma_len);
            for cy in 0..chroma_h {
                let row_off = (src_cy0 + cy) * u_stride + src_cx;
                u.extend_from_slice(&data[u_offset + row_off..u_offset + row_off + chroma_w]);
                v.extend_from_slice(&data[v_offset + row_off..v_offset + row_off + chroma_w]);
            }
            (u, v)
        }
    };

    Yuv420Frame::new(out_w_u16, out_h_u16, y, fmt.out_w, u, v, chroma_w).map_err(|_| {
        (
            h264_fallback::CODEC_ERROR,
            cf_detail,
            "failed to construct Yuv420Frame",
        )
    })
}

// ============================================================================
// H.264 Bitstream Utilities: AVC <-> Annex B, NAL Scanner & SPS Parser
// ============================================================================

fn is_avc_format(data: &[u8]) -> bool {
    if data.starts_with(&[0x00, 0x00, 0x01]) || data.starts_with(&[0x00, 0x00, 0x00, 0x01]) {
        return false;
    }
    let mut offset = 0usize;
    loop {
        if offset == data.len() {
            return !data.is_empty();
        }
        let Some(len_bytes) = data
            .get(offset..offset + 4)
            .and_then(|b| <[u8; 4]>::try_from(b).ok())
        else {
            return false;
        };
        let next = usize::try_from(u32::from_be_bytes(len_bytes))
            .ok()
            .filter(|&len| len > 0)
            .and_then(|len| (offset + 4).checked_add(len));
        match next {
            Some(next) if next <= data.len() => offset = next,
            _ => return false,
        }
    }
}

fn avc_to_annex_b_into(data: &[u8], out: &mut Vec<u8>) {
    out.clear();
    let mut offset = 0usize;
    while offset + 4 <= data.len() {
        let nal_len = u32::from_be_bytes([
            data[offset],
            data[offset + 1],
            data[offset + 2],
            data[offset + 3],
        ]) as usize;
        offset += 4;
        let Some(end) = offset.checked_add(nal_len) else {
            break;
        };
        if end > data.len() {
            break;
        }
        out.extend_from_slice(&[0x00, 0x00, 0x00, 0x01]);
        out.extend_from_slice(&data[offset..end]);
        offset = end;
    }
}

struct PacketScan {
    sps: Option<(usize, usize)>,
    pps: Option<(usize, usize)>,
    has_vcl_slice: bool,
}

fn scan_annex_b_packet(data: &[u8]) -> PacketScan {
    let mut scan = PacketScan {
        sps: None,
        pps: None,
        has_vcl_slice: false,
    };
    let len = data.len();
    let mut i = 0usize;

    while i < len {
        let start = if i + 4 <= len && data[i..i + 4] == [0x00, 0x00, 0x00, 0x01] {
            i + 4
        } else if i + 3 <= len && data[i..i + 3] == [0x00, 0x00, 0x01] {
            i + 3
        } else {
            i += 1;
            continue;
        };

        let mut end = len;
        let mut next_i = len;
        let mut j = start;
        while j + 3 <= len {
            if data[j..j + 3] == [0x00, 0x00, 0x01] {
                if j > start && data[j - 1] == 0x00 {
                    end = j - 1;
                    next_i = j - 1;
                } else {
                    end = j;
                    next_i = j;
                }
                break;
            }
            j += 1;
        }

        if start < end {
            let nal_type = data[start] & 0x1F;
            match nal_type {
                7 => scan.sps = Some((start, end)),
                8 => scan.pps = Some((start, end)),
                1..=5 => scan.has_vcl_slice = true,
                _ => {}
            }
        }

        i = next_i;
    }

    scan
}

struct BitReader<'a> {
    data: &'a [u8],
    bit_pos: usize,
}

impl<'a> BitReader<'a> {
    fn new(data: &'a [u8]) -> Self {
        Self { data, bit_pos: 0 }
    }

    fn read_bit(&mut self) -> Option<u32> {
        let byte_idx = self.bit_pos >> 3;
        let bit_idx = 7 - (self.bit_pos & 7);
        let byte = *self.data.get(byte_idx)?;
        self.bit_pos += 1;
        Some(u32::from((byte >> bit_idx) & 1))
    }

    fn read_bits(&mut self, count: u32) -> Option<u32> {
        if count > 32 {
            return None;
        }
        let mut val = 0u32;
        for _ in 0..count {
            val = (val << 1) | self.read_bit()?;
        }
        Some(val)
    }

    fn read_ue(&mut self) -> Option<u32> {
        let mut leading_zeros = 0u32;
        while self.read_bit()? == 0 {
            leading_zeros += 1;
            if leading_zeros > 31 {
                return None;
            }
        }
        if leading_zeros == 0 {
            return Some(0);
        }
        let suffix = self.read_bits(leading_zeros)?;
        ((1u32 << leading_zeros) - 1).checked_add(suffix)
    }

    fn read_se(&mut self) -> Option<i32> {
        let code = self.read_ue()?;
        let mag = (u64::from(code) + 1) >> 1;
        let mag_i32 = i32::try_from(mag).ok()?;
        if (code & 1) == 1 {
            Some(mag_i32)
        } else {
            Some(-mag_i32)
        }
    }
}

fn nal_payload_to_rbsp(payload: &[u8]) -> Vec<u8> {
    let mut rbsp = Vec::with_capacity(payload.len());
    let mut zeros = 0u8;
    for &byte in payload {
        if zeros >= 2 && byte == 0x03 {
            zeros = 0;
            continue;
        }
        rbsp.push(byte);
        if byte == 0x00 {
            zeros = zeros.saturating_add(1);
        } else {
            zeros = 0;
        }
    }
    rbsp
}

fn skip_scaling_list(br: &mut BitReader<'_>, size: usize) -> Option<()> {
    let mut last_scale = 8i32;
    let mut next_scale = 8i32;
    for _ in 0..size {
        if next_scale != 0 {
            let delta_scale = br.read_se()?;
            next_scale = last_scale.wrapping_add(delta_scale).rem_euclid(256);
        }
        if next_scale != 0 {
            last_scale = next_scale;
        }
    }
    Some(())
}

/// Parses cropped display `(width, height)` from an H.264 SPS NAL unit (including the 1-byte NAL header).
fn parse_sps_dimensions(sps_nal: &[u8]) -> Option<(u32, u32)> {
    if sps_nal.len() < 4 || (sps_nal[0] & 0x1F) != 7 {
        return None;
    }
    let rbsp = nal_payload_to_rbsp(&sps_nal[1..]);
    let mut br = BitReader::new(&rbsp);

    let profile_idc = br.read_bits(8)?;
    let _constraint_flags = br.read_bits(8)?;
    let _level_idc = br.read_bits(8)?;
    let _sps_id = br.read_ue()?;

    let mut chroma_format_idc = 1u32;
    let mut separate_colour_plane_flag = 0u32;
    if matches!(
        profile_idc,
        44 | 83 | 86 | 100 | 110 | 118 | 122 | 128 | 134 | 135 | 138 | 139 | 244
    ) {
        chroma_format_idc = br.read_ue()?;
        if chroma_format_idc == 3 {
            separate_colour_plane_flag = br.read_bit()?;
        }
        let _bit_depth_luma_minus8 = br.read_ue()?;
        let _bit_depth_chroma_minus8 = br.read_ue()?;
        let _qpprime_y_zero_transform_bypass_flag = br.read_bit()?;
        let seq_scaling_matrix_present_flag = br.read_bit()?;
        if seq_scaling_matrix_present_flag == 1 {
            let count = if chroma_format_idc != 3 { 8 } else { 12 };
            for i in 0..count {
                if br.read_bit()? == 1 {
                    skip_scaling_list(&mut br, if i < 6 { 16 } else { 64 })?;
                }
            }
        }
    }

    let _log2_max_frame_num_minus4 = br.read_ue()?;
    let pic_order_cnt_type = br.read_ue()?;
    if pic_order_cnt_type == 0 {
        let _log2_max_pic_order_cnt_lsb_minus4 = br.read_ue()?;
    } else if pic_order_cnt_type == 1 {
        let _delta_pic_order_always_zero_flag = br.read_bit()?;
        let _offset_for_non_ref_pic = br.read_se()?;
        let _offset_for_top_to_bottom_field = br.read_se()?;
        let num_ref_frames_in_poc_cycle = br.read_ue()?;
        if num_ref_frames_in_poc_cycle > 255 {
            return None;
        }
        for _ in 0..num_ref_frames_in_poc_cycle {
            let _ = br.read_se()?;
        }
    }

    let _max_num_ref_frames = br.read_ue()?;
    let _gaps_in_frame_num_value_allowed_flag = br.read_bit()?;
    let pic_width_in_mbs_minus1 = br.read_ue()?;
    let pic_height_in_map_units_minus1 = br.read_ue()?;
    let frame_mbs_only_flag = br.read_bit()?;
    if frame_mbs_only_flag == 0 {
        let _mb_adaptive_frame_field_flag = br.read_bit()?;
    }
    let _direct_8x8_inference_flag = br.read_bit()?;

    let frame_cropping_flag = br.read_bit()?;
    let (crop_left, crop_right, crop_top, crop_bottom) = if frame_cropping_flag == 1 {
        (br.read_ue()?, br.read_ue()?, br.read_ue()?, br.read_ue()?)
    } else {
        (0, 0, 0, 0)
    };

    let chroma_array_type = if separate_colour_plane_flag == 0 {
        chroma_format_idc
    } else {
        0
    };
    let (crop_unit_x, crop_unit_y) = match chroma_array_type {
        0 => (1u32, 2 - frame_mbs_only_flag),
        1 => (2u32, 2 * (2 - frame_mbs_only_flag)),
        2 => (2u32, 2 - frame_mbs_only_flag),
        3 => (1u32, 2 - frame_mbs_only_flag),
        _ => return None,
    };

    let coded_width = pic_width_in_mbs_minus1.checked_add(1)?.checked_mul(16)?;
    let coded_height = pic_height_in_map_units_minus1
        .checked_add(1)?
        .checked_mul(16)?
        .checked_mul(2 - frame_mbs_only_flag)?;
    let crop_x = crop_left.checked_add(crop_right)?.checked_mul(crop_unit_x)?;
    let crop_y = crop_top.checked_add(crop_bottom)?.checked_mul(crop_unit_y)?;
    let width = coded_width.checked_sub(crop_x)?;
    let height = coded_height.checked_sub(crop_y)?;
    if width == 0 || height == 0 || width > 16_384 || height > 16_384 {
        return None;
    }
    Some((width, height))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn avc_detection_and_annex_b_conversion() {
        let avc = [
            0x00, 0x00, 0x00, 0x03, 0x67, 0x42, 0x00, 0x00, 0x00, 0x00, 0x02, 0x68, 0xCE,
        ];
        assert!(is_avc_format(&avc));

        let mut annex_b = Vec::new();
        avc_to_annex_b_into(&avc, &mut annex_b);
        assert_eq!(
            annex_b,
            [
                0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00, 0x00, 0x00, 0x00, 0x01, 0x68, 0xCE,
            ]
        );
        assert!(!is_avc_format(&annex_b));

        let scan = scan_annex_b_packet(&annex_b);
        assert_eq!(scan.sps, Some((4, 7)));
        assert_eq!(scan.pps, Some((11, 13)));
        assert!(!scan.has_vcl_slice);
    }

    #[test]
    fn parses_1920x1080_high_profile_sps_with_crop() {
        // High profile (100), level 4.0 (40), 4:2:0, 120x68 MBs (1920x1088), crop_bottom=4 -> 1920x1080.
        let sps: [u8; 15] = [
            0x67, 0x64, 0x00, 0x28, 0xAC, 0xD9, 0x40, 0x78, 0x02, 0x27, 0xE5, 0xC0, 0x44, 0x00,
            0x00,
        ];
        assert_eq!(parse_sps_dimensions(&sps), Some((1920, 1080)));
    }

    #[test]
    fn codec_name_and_color_format_classification() {
        assert!(is_platform_software_codec_name("c2.android.avc.decoder"));
        assert!(is_platform_software_codec_name("OMX.google.h264.decoder"));
        assert!(!is_platform_software_codec_name("c2.qti.avc.decoder"));
        assert!(!is_platform_software_codec_name("OMX.qcom.video.decoder.avc"));

        assert_eq!(classify_color_format(21), Some(YuvLayout::Nv12));
        assert_eq!(classify_color_format(39), Some(YuvLayout::Nv12));
        assert_eq!(classify_color_format(0x7FA3_0C06), Some(YuvLayout::Nv12));
        assert_eq!(classify_color_format(0x7FA3_0C09), Some(YuvLayout::Nv12));
        assert_eq!(classify_color_format(0x7F42_0888), Some(YuvLayout::Nv12));
        assert_eq!(classify_color_format(19), Some(YuvLayout::I420));
        assert_eq!(classify_color_format(20), Some(YuvLayout::I420));
        assert_eq!(classify_color_format(0x7FA3_0C04), None);
    }

    #[test]
    fn nv12_and_i420_conversion_match_bt709_full_range_and_crop() {
        // 4x4 padded stride=4, slice_height=4, cropped to 2x2 at (1, 1).
        let mut nv12 = vec![0u8; 4 * 4 + 4 * 2];
        nv12[1 * 4 + 1] = 100;
        nv12[1 * 4 + 2] = 200;
        nv12[2 * 4 + 1] = 50;
        nv12[2 * 4 + 2] = 150;
        nv12[16] = 128;
        nv12[17] = 128;
        nv12[18] = 128;
        nv12[19] = 228;
        nv12[20] = 228;
        nv12[21] = 128;
        nv12[22] = 128;
        nv12[23] = 128;

        let fmt_nv12 = OutputFormat {
            color_format: COLOR_FORMAT_YUV420_SEMI_PLANAR,
            layout: YuvLayout::Nv12,
            stride: 4,
            slice_height: 4,
            crop_left: 1,
            crop_top: 1,
            out_w: 2,
            out_h: 2,
        };
        let frame_nv12 = convert_yuv_to_rgba(&nv12, fmt_nv12).expect("NV12 conversion");
        assert_eq!((frame_nv12.width(), frame_nv12.height()), (2, 2));

        // Build equivalent I420 buffer.
        let mut i420 = vec![0u8; 4 * 4 + 2 * 2 + 2 * 2];
        i420[..16].copy_from_slice(&nv12[..16]);
        i420[16] = 128;
        i420[17] = 128;
        i420[18] = 228;
        i420[19] = 128;
        i420[20] = 128;
        i420[21] = 228;
        i420[22] = 128;
        i420[23] = 128;

        let fmt_i420 = OutputFormat {
            color_format: COLOR_FORMAT_YUV420_PLANAR,
            layout: YuvLayout::I420,
            ..fmt_nv12
        };
        let frame_i420 = convert_yuv_to_rgba(&i420, fmt_i420).expect("I420 conversion");
        assert_eq!(frame_nv12.data(), frame_i420.data());
        assert_eq!(&frame_nv12.data()[0..4], &[100, 100, 100, 255]);
    }

    #[test]
    fn wide_nv12_and_i420_rgba_and_yuv420_frame_match() {
        // 40x4 padded buffer, cropped to 36x4 at (2, 0) to exercise 16px/8px NEON + scalar tails
        // and 16-pair NV12 deinterleave + tail.
        let stride = 40usize;
        let slice_h = 4usize;
        let out_w = 36usize;
        let out_h = 4usize;
        let crop_left = 2usize;

        let mut nv12 = vec![0u8; stride * slice_h + stride * (slice_h / 2)];
        let mut i420 = vec![0u8; stride * slice_h + (stride / 2) * (slice_h / 2) * 2];
        for r in 0..slice_h {
            for c in 0..stride {
                let y = ((r * 37 + c * 7) % 256) as u8;
                nv12[r * stride + c] = y;
                i420[r * stride + c] = y;
            }
        }
        let u_stride = stride / 2;
        let uv_off = stride * slice_h;
        let v_off = uv_off + u_stride * (slice_h / 2);
        for cr in 0..(slice_h / 2) {
            for cc in 0..u_stride {
                let u = ((cr * 53 + cc * 13 + 17) % 256) as u8;
                let v = ((cr * 29 + cc * 19 + 201) % 256) as u8;
                nv12[uv_off + cr * stride + cc * 2] = u;
                nv12[uv_off + cr * stride + cc * 2 + 1] = v;
                i420[uv_off + cr * u_stride + cc] = u;
                i420[v_off + cr * u_stride + cc] = v;
            }
        }

        let fmt_nv12 = OutputFormat {
            color_format: COLOR_FORMAT_YUV420_SEMI_PLANAR,
            layout: YuvLayout::Nv12,
            stride,
            slice_height: slice_h,
            crop_left,
            crop_top: 0,
            out_w,
            out_h,
        };
        let fmt_i420 = OutputFormat {
            color_format: COLOR_FORMAT_YUV420_PLANAR,
            layout: YuvLayout::I420,
            ..fmt_nv12
        };

        let rgba_nv12 = convert_yuv_to_rgba(&nv12, fmt_nv12).expect("NV12 RGBA");
        let rgba_i420 = convert_yuv_to_rgba(&i420, fmt_i420).expect("I420 RGBA");
        assert_eq!(rgba_nv12.data(), rgba_i420.data());

        let yuv_nv12 = convert_yuv_to_yuv420_frame(&nv12, fmt_nv12).expect("NV12 Yuv420Frame");
        let yuv_i420 = convert_yuv_to_yuv420_frame(&i420, fmt_i420).expect("I420 Yuv420Frame");
        assert_eq!(yuv_nv12.to_rgba().data(), rgba_nv12.data());
        assert_eq!(yuv_i420.to_rgba().data(), rgba_nv12.data());
    }
}
