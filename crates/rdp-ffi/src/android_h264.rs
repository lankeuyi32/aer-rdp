use std::ffi::{CStr, c_char, c_int, c_void};
use std::mem::offset_of;
use std::ptr;
use std::sync::{Once, OnceLock};
use std::time::{Duration, Instant};

use rdp_core::BandwidthMode;
use rdp_core::h264::{
    DecodedFrame, DecoderError, DecoderResult, H264Decoder, create_software_h264_decoder,
    set_h264_decoder_factory,
};
use tracing::{info, warn};

// Android Bionic `<dlfcn.h>` defines different `RTLD_NOW` values for LP64 vs ILP32.
#[cfg(target_pointer_width = "64")]
const RTLD_NOW: c_int = 0x00002;
#[cfg(target_pointer_width = "32")]
const RTLD_NOW: c_int = 0x00000;

const AMEDIA_OK: i32 = 0;
const AMEDIACODEC_INFO_TRY_AGAIN_LATER: isize = -1;
const AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED: isize = -2;
const AMEDIACODEC_INFO_OUTPUT_BUFFERS_CHANGED: isize = -3;
const AMEDIACODEC_BUFFER_FLAG_CODEC_CONFIG: u32 = 2;

const COLOR_FORMAT_YUV420_PLANAR: i32 = 19;
const COLOR_FORMAT_YUV420_SEMI_PLANAR: i32 = 21;
const COLOR_FORMAT_YUV420_FLEXIBLE: i32 = 0x7F420888;

const INPUT_DEQUEUE_TIMEOUT_US: i64 = 10_000;
const FIRST_FRAME_OUTPUT_BUDGET: Duration = Duration::from_millis(100);
const STEADY_FRAME_OUTPUT_BUDGET: Duration = Duration::from_millis(8);
const MAX_CONSECUTIVE_TIMEOUTS: u32 = 2;

#[link(name = "dl")]
unsafe extern "C" {
    fn dlopen(filename: *const c_char, flags: c_int) -> *mut c_void;
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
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
    format_new: unsafe extern "C" fn() -> *mut AMediaFormat,
    format_delete: unsafe extern "C" fn(*mut AMediaFormat) -> i32,
    format_set_string: unsafe extern "C" fn(*mut AMediaFormat, *const c_char, *const c_char),
    format_set_int32: unsafe extern "C" fn(*mut AMediaFormat, *const c_char, i32),
    format_get_int32: unsafe extern "C" fn(*mut AMediaFormat, *const c_char, *mut i32) -> u8,
}

fn load_mediandk_api() -> Option<&'static MediaNdkApi> {
    static API: OnceLock<Option<MediaNdkApi>> = OnceLock::new();
    API.get_or_init(|| {
        // SAFETY: `c"libmediandk.so"` is a static NUL-terminated string. The handle is
        // intentionally retained for process lifetime because the function pointers live in `'static`.
        let handle = unsafe { dlopen(c"libmediandk.so".as_ptr(), RTLD_NOW) };
        if handle.is_null() {
            warn!("dlopen(libmediandk.so) failed; falling back to OpenH264");
            return None;
        }

        macro_rules! load_fn {
            ($sym:expr, $ty:ty) => {{
                let sym: &CStr = $sym;
                // SAFETY: `handle` is a valid dlopen handle and `sym` is NUL-terminated.
                let ptr = unsafe { dlsym(handle, sym.as_ptr()) };
                if ptr.is_null() {
                    warn!(symbol = ?sym, "missing NDK symbol in libmediandk.so");
                    return None;
                }
                // SAFETY: `ptr` is non-null and matches the Android NDK C ABI signature `$ty`.
                unsafe { std::mem::transmute::<*mut c_void, $ty>(ptr) }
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
            format_get_int32: load_fn!(
                c"AMediaFormat_getInt32",
                unsafe extern "C" fn(*mut AMediaFormat, *const c_char, *mut i32) -> u8
            ),
        })
    })
    .as_ref()
}

static REGISTERED: Once = Once::new();

/// Registers the Android MediaCodec H.264 decoder factory once per process.
pub fn ensure_registered() {
    REGISTERED.call_once(|| {
        set_h264_decoder_factory(create_android_h264_decoder);
    });
}

fn create_android_h264_decoder(bandwidth_mode: BandwidthMode) -> Option<Box<dyn H264Decoder>> {
    if matches!(bandwidth_mode, BandwidthMode::HighQuality) {
        // HighQuality uses AVC444 (`decode_yuv420`), which remains on bundled OpenH264.
        return None;
    }

    let api = load_mediandk_api()?;
    // Probe whether `video/avc` decoder instantiation succeeds on this device.
    // SAFETY: `c"video/avc"` is a static NUL-terminated string.
    let probe = unsafe { (api.codec_create_decoder_by_type)(c"video/avc".as_ptr()) };
    if probe.is_null() {
        warn!("AMediaCodec_createDecoderByType(video/avc) returned null; falling back to OpenH264");
        return None;
    }
    // SAFETY: `probe` was just created and never started, so only delete is required.
    unsafe {
        let _ = (api.codec_delete)(probe);
    }

    info!("using Android MediaCodec H.264 hardware decoder for AVC420");
    Some(Box::new(AndroidH264Decoder::new(api)))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct OutputFormat {
    color_format: i32,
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

fn parse_output_format(api: &MediaNdkApi, format: *mut AMediaFormat) -> Result<OutputFormat, &'static str> {
    let color_format =
        format_get_i32(api, format, c"color-format").ok_or("missing MediaCodec color-format")?;
    if color_format != COLOR_FORMAT_YUV420_PLANAR && color_format != COLOR_FORMAT_YUV420_SEMI_PLANAR
    {
        return Err("unsupported MediaCodec YUV color format");
    }

    let width = format_get_i32(api, format, c"width")
        .and_then(|v| usize::try_from(v).ok())
        .filter(|&v| v > 0)
        .ok_or("invalid MediaCodec output width")?;
    let height = format_get_i32(api, format, c"height")
        .and_then(|v| usize::try_from(v).ok())
        .filter(|&v| v > 0)
        .ok_or("invalid MediaCodec output height")?;

    let (crop_left, crop_top, out_w, out_h) = match (
        format_get_i32(api, format, c"crop-left"),
        format_get_i32(api, format, c"crop-top"),
        format_get_i32(api, format, c"crop-right"),
        format_get_i32(api, format, c"crop-bottom"),
    ) {
        (Some(cl), Some(ct), Some(cr), Some(cb)) if cl >= 0 && ct >= 0 && cr >= cl && cb >= ct => {
            let w = usize::try_from(i64::from(cr) - i64::from(cl) + 1)
                .map_err(|_| "invalid crop width")?;
            let h = usize::try_from(i64::from(cb) - i64::from(ct) + 1)
                .map_err(|_| "invalid crop height")?;
            (cl as usize, ct as usize, w, h)
        }
        _ => (0, 0, width, height),
    };

    let min_w = crop_left
        .checked_add(out_w)
        .ok_or("MediaCodec crop width overflow")?;
    let min_h = crop_top
        .checked_add(out_h)
        .ok_or("MediaCodec crop height overflow")?;

    let reported_stride = format_get_i32(api, format, c"stride")
        .and_then(|v| usize::try_from(v).ok())
        .unwrap_or(0);
    let reported_slice_height = format_get_i32(api, format, c"slice-height")
        .and_then(|v| usize::try_from(v).ok())
        .unwrap_or(0);

    let stride = reported_stride.max(width).max(min_w);
    let slice_height = reported_slice_height.max(height).max(min_h);

    Ok(OutputFormat {
        color_format,
        stride,
        slice_height,
        crop_left,
        crop_top,
        out_w,
        out_h,
    })
}

fn try_create_and_start_codec(
    api: &MediaNdkApi,
    width: i32,
    height: i32,
    color_format: i32,
) -> Option<*mut AMediaCodec> {
    // SAFETY: Static C string literal.
    let codec = unsafe { (api.codec_create_decoder_by_type)(c"video/avc".as_ptr()) };
    if codec.is_null() {
        return None;
    }

    // SAFETY: Constructor takes no arguments.
    let format = unsafe { (api.format_new)() };
    if format.is_null() {
        // SAFETY: `codec` was created and never started.
        unsafe {
            let _ = (api.codec_delete)(codec);
        }
        return None;
    }

    // SAFETY: `format` is valid and all keys/values are static NUL-terminated strings or i32.
    unsafe {
        (api.format_set_string)(format, c"mime".as_ptr(), c"video/avc".as_ptr());
        (api.format_set_int32)(format, c"width".as_ptr(), width);
        (api.format_set_int32)(format, c"height".as_ptr(), height);
        (api.format_set_int32)(format, c"color-format".as_ptr(), color_format);
        (api.format_set_int32)(format, c"low-latency".as_ptr(), 1);
        (api.format_set_int32)(format, c"priority".as_ptr(), 0);
        (api.format_set_int32)(format, c"operating-rate".as_ptr(), 120);
    }

    // SAFETY: `codec` and `format` are valid; null surface/crypto selects CPU ByteBuffer output.
    let cfg_status =
        unsafe { (api.codec_configure)(codec, format, ptr::null_mut(), ptr::null_mut(), 0) };
    // SAFETY: `AMediaCodec_configure` copies needed entries; `format` can be deleted immediately.
    unsafe {
        let _ = (api.format_delete)(format);
    }
    if cfg_status != AMEDIA_OK {
        // SAFETY: `codec` was never started.
        unsafe {
            let _ = (api.codec_delete)(codec);
        }
        return None;
    }

    // SAFETY: `codec` was configured successfully.
    let start_status = unsafe { (api.codec_start)(codec) };
    if start_status != AMEDIA_OK {
        // SAFETY: `start` failed so codec is not running; delete only.
        unsafe {
            let _ = (api.codec_delete)(codec);
        }
        return None;
    }

    Some(codec)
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

    fn configure_codec(&mut self, width: u32, height: u32) -> Result<(), &'static str> {
        self.destroy_codec();
        let w = i32::try_from(width).map_err(|_| "SPS width exceeds i32")?;
        let h = i32::try_from(height).map_err(|_| "SPS height exceeds i32")?;
        if w <= 0 || h <= 0 {
            return Err("SPS dimensions must be positive");
        }

        let codec = try_create_and_start_codec(self.api, w, h, COLOR_FORMAT_YUV420_FLEXIBLE)
            .or_else(|| {
                try_create_and_start_codec(self.api, w, h, COLOR_FORMAT_YUV420_SEMI_PLANAR)
            })
            .ok_or("failed to configure/start MediaCodec video/avc decoder")?;

        self.codec = Some(codec);
        self.configured_size = Some((width, height));
        self.output_format = None;
        self.first_frame_pending = true;
        self.consecutive_timeouts = 0;
        Ok(())
    }

    fn query_output_format(&mut self, codec: *mut AMediaCodec) -> Result<OutputFormat, &'static str> {
        // SAFETY: `codec` is started and valid.
        let fmt_ptr = unsafe { (self.api.codec_get_output_format)(codec) };
        if fmt_ptr.is_null() {
            return Err("AMediaCodec_getOutputFormat returned null");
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
                "AMediaCodec_queueInputBuffer failed",
            ));
        }
        Ok(pts.min(i64::MAX as u64) as i64)
    }

    fn handle_output_timeout(
        &mut self,
        timeout_msg: &'static str,
        downgrade_reason: &'static str,
        from_avc: bool,
        raw_data: &[u8],
        has_sps: bool,
        has_pps: bool,
    ) -> DecoderResult<DecodedFrame> {
        self.consecutive_timeouts += 1;
        if self.consecutive_timeouts >= MAX_CONSECUTIVE_TIMEOUTS {
            return self.downgrade_and_decode(
                downgrade_reason,
                from_avc,
                raw_data,
                has_sps,
                has_pps,
            );
        }
        Err(DecoderError::msg(timeout_msg))
    }

    fn downgrade_and_decode(
        &mut self,
        reason: &str,
        from_avc: bool,
        raw_data: &[u8],
        has_sps: bool,
        has_pps: bool,
    ) -> DecoderResult<DecodedFrame> {
        warn!(
            reason,
            "Android MediaCodec H.264 decoder downgrading permanently to OpenH264"
        );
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

        let result = sw.decode(&self.fallback_seed_buf);
        self.fallback = Some(sw);
        result
    }
}

enum QueueInputFailure {
    Busy,
    Fatal(&'static str),
}

impl H264Decoder for AndroidH264Decoder {
    fn decode(&mut self, data: &[u8]) -> DecoderResult<DecodedFrame> {
        if let Some(ref mut sw) = self.fallback {
            return sw.decode(data);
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
                "failed to parse H.264 SPS dimensions",
                from_avc,
                data,
                has_sps,
                has_pps,
            );
        }

        if let Some(dims) = new_sps_dims
            && (self.configured_size != Some(dims) || self.codec.is_none())
            && let Err(reason) = self.configure_codec(dims.0, dims.1)
        {
            return self.downgrade_and_decode(reason, from_avc, data, has_sps, has_pps);
        }

        let Some(codec) = self.codec else {
            return Err(DecoderError::msg(
                "waiting for H.264 SPS before configuring MediaCodec",
            ));
        };

        if !scan.has_vcl_slice {
            if (has_sps || has_pps)
                && let Err(QueueInputFailure::Fatal(reason)) = self.queue_input_packet(
                    codec,
                    from_avc,
                    data,
                    AMEDIACODEC_BUFFER_FLAG_CODEC_CONFIG,
                )
            {
                return self.downgrade_and_decode(reason, from_avc, data, has_sps, has_pps);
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
                        "MediaCodec input buffer repeatedly busy",
                        from_avc,
                        data,
                        has_sps,
                        has_pps,
                    );
                }
                return Err(DecoderError::msg("MediaCodec input buffer busy"));
            }
            Err(QueueInputFailure::Fatal(reason)) => {
                return self.downgrade_and_decode(reason, from_avc, data, has_sps, has_pps);
            }
        };

        let budget = if self.first_frame_pending {
            FIRST_FRAME_OUTPUT_BUDGET
        } else {
            STEADY_FRAME_OUTPUT_BUDGET
        };
        let deadline = Instant::now() + budget;

        loop {
            let remaining_us = deadline
                .saturating_duration_since(Instant::now())
                .as_micros()
                .min(i64::MAX as u128) as i64;
            let mut info = AMediaCodecBufferInfo::default();
            // SAFETY: `codec` is started and `info` is a valid mutable pointer.
            let status =
                unsafe { (self.api.codec_dequeue_output_buffer)(codec, &mut info, remaining_us) };

            if status == AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED {
                if let Err(reason) = self.query_output_format(codec) {
                    return self.downgrade_and_decode(reason, from_avc, data, has_sps, has_pps);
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
                    from_avc,
                    data,
                    has_sps,
                    has_pps,
                );
            }
            if status < 0 {
                return self.downgrade_and_decode(
                    "AMediaCodec_dequeueOutputBuffer returned error",
                    from_avc,
                    data,
                    has_sps,
                    has_pps,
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
                    from_avc,
                    data,
                    has_sps,
                    has_pps,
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
                    from_avc,
                    data,
                    has_sps,
                    has_pps,
                );
            }

            let format_result = match self.output_format {
                Some(fmt) => Ok(fmt),
                None => self.query_output_format(codec),
            };

            let mut buf_cap: usize = 0;
            // SAFETY: `out_idx` was dequeued and remains valid until `releaseOutputBuffer`.
            let buf_ptr =
                unsafe { (self.api.codec_get_output_buffer)(codec, out_idx, &mut buf_cap) };

            let convert_result: Result<DecodedFrame, &'static str> = (|| {
                let fmt = format_result?;
                if buf_ptr.is_null() {
                    return Err("AMediaCodec_getOutputBuffer returned null");
                }
                let offset =
                    usize::try_from(info.offset).map_err(|_| "negative MediaCodec buffer offset")?;
                let size =
                    usize::try_from(info.size).map_err(|_| "negative MediaCodec buffer size")?;
                let end = offset
                    .checked_add(size)
                    .ok_or("MediaCodec buffer range overflow")?;
                if end > buf_cap {
                    return Err("MediaCodec buffer info exceeds buffer capacity");
                }
                // SAFETY: `buf_ptr` is valid for `buf_cap >= offset + size` bytes until release.
                let slice = unsafe { std::slice::from_raw_parts(buf_ptr.add(offset), size) };
                convert_yuv_to_rgba(slice, fmt)
            })();

            // SAFETY: Every dequeued output buffer MUST be released before returning or stopping.
            let release_status =
                unsafe { (self.api.codec_release_output_buffer)(codec, out_idx, false) };
            if release_status != AMEDIA_OK {
                warn!(
                    status = release_status,
                    "AMediaCodec_releaseOutputBuffer returned non-OK status"
                );
            }

            match convert_result {
                Ok(frame) => {
                    self.first_frame_pending = false;
                    self.consecutive_timeouts = 0;
                    return Ok(frame);
                }
                Err(reason) => {
                    return self.downgrade_and_decode(reason, from_avc, data, has_sps, has_pps);
                }
            }
        }
    }

    fn supports_yuv420(&self) -> bool {
        false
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
// Color Conversion: I420 (19) & NV12 (21) -> RGBA8888 (MS-RDPEGFX 3.3.8.3.1)
// ============================================================================

#[inline(always)]
fn clamp_u8(value: i32) -> u8 {
    value.clamp(0, 255) as u8
}

/// Converts a MediaCodec I420 or NV12 output buffer to tightly packed RGBA8888 using
/// MS-RDPEGFX 3.3.8.3.1 BT.709 full-range integer fixed-point coefficients (matching `avc444.rs`).
fn convert_yuv_to_rgba(data: &[u8], fmt: OutputFormat) -> Result<DecodedFrame, &'static str> {
    if fmt.out_w == 0 || fmt.out_h == 0 {
        return Err("empty MediaCodec output dimensions");
    }
    let out_w_u32 = u32::try_from(fmt.out_w).map_err(|_| "output width exceeds u32")?;
    let out_h_u32 = u32::try_from(fmt.out_h).map_err(|_| "output height exceeds u32")?;

    let end_x = fmt
        .crop_left
        .checked_add(fmt.out_w)
        .ok_or("crop_left + out_w overflow")?;
    let end_y = fmt
        .crop_top
        .checked_add(fmt.out_h)
        .ok_or("crop_top + out_h overflow")?;
    if end_x > fmt.stride || end_y > fmt.slice_height {
        return Err("MediaCodec crop rectangle exceeds stride/slice-height");
    }

    let y_plane_size = fmt
        .stride
        .checked_mul(fmt.slice_height)
        .ok_or("Y plane size overflow")?;
    let max_uv_row = (end_y - 1) >> 1;
    let max_uv_col = (end_x - 1) >> 1;

    let rgba_len = fmt
        .out_w
        .checked_mul(fmt.out_h)
        .and_then(|px| px.checked_mul(4))
        .ok_or("RGBA allocation size overflow")?;
    let row_bytes = fmt.out_w * 4;

    match fmt.color_format {
        COLOR_FORMAT_YUV420_SEMI_PLANAR => {
            let uv_offset = y_plane_size;
            let uv_needed = uv_offset
                .checked_add(
                    max_uv_row
                        .checked_mul(fmt.stride)
                        .ok_or("NV12 UV row offset overflow")?,
                )
                .and_then(|v| v.checked_add(max_uv_col.checked_mul(2)?))
                .and_then(|v| v.checked_add(2))
                .ok_or("NV12 UV bounds overflow")?;
            if uv_needed > data.len() {
                return Err("NV12 output buffer shorter than required UV plane");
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
        COLOR_FORMAT_YUV420_PLANAR => {
            let u_stride = fmt.stride.div_ceil(2);
            let chroma_slice_height = fmt.slice_height.div_ceil(2);
            let u_plane_size = u_stride
                .checked_mul(chroma_slice_height)
                .ok_or("I420 chroma plane size overflow")?;
            let u_offset = y_plane_size;
            let v_offset = u_offset
                .checked_add(u_plane_size)
                .ok_or("I420 V plane offset overflow")?;

            let chroma_last = max_uv_row
                .checked_mul(u_stride)
                .and_then(|v| v.checked_add(max_uv_col))
                .and_then(|v| v.checked_add(1))
                .ok_or("I420 chroma bounds overflow")?;
            let u_needed = u_offset
                .checked_add(chroma_last)
                .ok_or("I420 U bounds overflow")?;
            let v_needed = v_offset
                .checked_add(chroma_last)
                .ok_or("I420 V bounds overflow")?;
            if u_needed > v_offset || v_needed > data.len() {
                return Err("I420 output buffer shorter than required chroma planes");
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
        _ => Err("unsupported MediaCodec color format"),
    }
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
    fn nv12_and_i420_conversion_match_bt709_full_range_and_crop() {
        // 4x4 padded stride=4, slice_height=4, cropped to 2x2 at (1, 1).
        let mut nv12 = vec![0u8; 4 * 4 + 4 * 2];
        // Set Y values at (1,1)=100, (2,1)=200, (1,2)=50, (2,2)=150.
        nv12[1 * 4 + 1] = 100;
        nv12[1 * 4 + 2] = 200;
        nv12[2 * 4 + 1] = 50;
        nv12[2 * 4 + 2] = 150;
        // Chroma (0,0) -> U=128, V=128 (neutral); (1,0) -> U=128, V=228; (0,1) -> U=228, V=128; (1,1) -> U=128, V=128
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
        // U plane
        i420[16] = 128;
        i420[17] = 128;
        i420[18] = 228;
        i420[19] = 128;
        // V plane
        i420[20] = 128;
        i420[21] = 228;
        i420[22] = 128;
        i420[23] = 128;

        let fmt_i420 = OutputFormat {
            color_format: COLOR_FORMAT_YUV420_PLANAR,
            ..fmt_nv12
        };
        let frame_i420 = convert_yuv_to_rgba(&i420, fmt_i420).expect("I420 conversion");
        assert_eq!(frame_nv12.data(), frame_i420.data());
        // Pixel (0,0) -> Y=100, U=128, V=128 -> RGBA(100, 100, 100, 255)
        assert_eq!(&frame_nv12.data()[0..4], &[100, 100, 100, 255]);
    }
}
