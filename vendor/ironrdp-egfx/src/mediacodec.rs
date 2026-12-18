//! Android NDK `AMediaCodec` H.264 hardware decoder.
//!
//! Binds only API 21 stable symbols from `libmediandk.so`. The codec outputs NV12 (or I420 on
//! devices that report it); RGBA conversion uses the `yuv` SIMD converters with the full-range
//! BT.709 transform required by MS-RDPEGFX AVC420.

use core::ffi::{CStr, c_char, c_void};
use core::mem::{MaybeUninit, offset_of, size_of};
use core::ptr;
use core::time::Duration;
use std::time::Instant;

use crate::decode::{DecodedFrame, DecoderError, DecoderResult, H264Decoder, Yuv420Frame};
use crate::media_pixels::{COLOR_FORMAT_YUV420_SEMI_PLANAR, OutputLayout, fatal_error};

const AMEDIA_OK: i32 = 0;
const AMEDIACODEC_INFO_TRY_AGAIN_LATER: isize = -1;
const AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED: isize = -2;
const AMEDIACODEC_INFO_OUTPUT_BUFFERS_CHANGED: isize = -3;

const INPUT_TIMEOUT_US: i64 = 10_000;
const FIRST_OUTPUT_TIMEOUT_US: i64 = 10_000;
const RETRY_OUTPUT_TIMEOUT_US: i64 = 2_000;
const FIRST_FRAME_OUTPUT_WAIT: Duration = Duration::from_millis(150);
const TOTAL_OUTPUT_WAIT: Duration = Duration::from_millis(40);
const FRAME_INTERVAL_US: u64 = 16_667;

const DECODER_WIDTH: i32 = 1920;
const DECODER_HEIGHT: i32 = 1080;
const DECODER_COLOR_FORMAT: i32 = COLOR_FORMAT_YUV420_SEMI_PLANAR;

#[repr(C)]
struct AMediaCodec {
    _private: [u8; 0],
}

#[repr(C)]
struct AMediaFormat {
    _private: [u8; 0],
}

#[repr(C)]
struct ANativeWindow {
    _private: [u8; 0],
}

#[repr(C)]
#[derive(Debug, Default)]
struct AMediaCodecBufferInfo {
    offset: i32,
    size: i32,
    presentation_time_us: i64,
    flags: u32,
}

const _: () = {
    assert!(size_of::<AMediaCodecBufferInfo>() == 24);
    assert!(offset_of!(AMediaCodecBufferInfo, presentation_time_us) == 8);
    assert!(offset_of!(AMediaCodecBufferInfo, flags) == 16);
};

#[link(name = "mediandk")]
unsafe extern "C" {
    fn AMediaCodec_createDecoderByType(mime_type: *const c_char) -> *mut AMediaCodec;
    fn AMediaCodec_configure(
        codec: *mut AMediaCodec,
        format: *const AMediaFormat,
        surface: *mut ANativeWindow,
        crypto: *mut c_void,
        flags: u32,
    ) -> i32;
    fn AMediaCodec_start(codec: *mut AMediaCodec) -> i32;
    fn AMediaCodec_stop(codec: *mut AMediaCodec) -> i32;
    fn AMediaCodec_flush(codec: *mut AMediaCodec) -> i32;
    fn AMediaCodec_delete(codec: *mut AMediaCodec) -> i32;
    fn AMediaCodec_dequeueInputBuffer(codec: *mut AMediaCodec, timeout_us: i64) -> isize;
    fn AMediaCodec_getInputBuffer(codec: *mut AMediaCodec, idx: usize, out_size: *mut usize) -> *mut u8;
    fn AMediaCodec_queueInputBuffer(
        codec: *mut AMediaCodec,
        idx: usize,
        offset: isize,
        size: usize,
        time: u64,
        flags: u32,
    ) -> i32;
    fn AMediaCodec_dequeueOutputBuffer(
        codec: *mut AMediaCodec,
        info: *mut AMediaCodecBufferInfo,
        timeout_us: i64,
    ) -> isize;
    fn AMediaCodec_getOutputBuffer(codec: *mut AMediaCodec, idx: usize, out_size: *mut usize) -> *mut u8;
    fn AMediaCodec_getOutputFormat(codec: *mut AMediaCodec) -> *mut AMediaFormat;
    fn AMediaCodec_releaseOutputBuffer(codec: *mut AMediaCodec, idx: usize, render: bool) -> i32;
    fn AMediaFormat_new() -> *mut AMediaFormat;
    fn AMediaFormat_delete(format: *mut AMediaFormat) -> i32;
    fn AMediaFormat_setString(format: *mut AMediaFormat, name: *const c_char, value: *const c_char);
    fn AMediaFormat_setInt32(format: *mut AMediaFormat, name: *const c_char, value: i32);
    fn AMediaFormat_getInt32(format: *mut AMediaFormat, name: *const c_char, out: *mut i32) -> bool;
}

/// Releases a dequeued output buffer even when conversion fails.
struct OutputBufferGuard {
    codec: *mut AMediaCodec,
    idx: usize,
}

impl Drop for OutputBufferGuard {
    fn drop(&mut self) {
        // SAFETY: The buffer was dequeued from this live codec and is released exactly once.
        unsafe { AMediaCodec_releaseOutputBuffer(self.codec, self.idx, false) };
    }
}

/// H.264 hardware decoder backed by Android's `MediaCodec` (`libmediandk`).
///
/// The decoder owns its `AMediaCodec` handle exclusively and is only used from one session
/// thread, which makes sending it between threads sound.
pub struct AndroidMediaCodecDecoder {
    codec: *mut AMediaCodec,
    annex_b_buffer: Vec<u8>,
    pts_us: u64,
    output_layout: OutputLayout,
    has_output_frame: bool,
}

// SAFETY: This decoder has exclusive ownership of its codec handle and never shares it.
unsafe impl Send for AndroidMediaCodecDecoder {}

impl AndroidMediaCodecDecoder {
    /// Creates, configures and starts the platform H.264 decoder.
    pub fn new() -> DecoderResult<Self> {
        // SAFETY: The MIME string literal is NUL-terminated and statically valid.
        let codec = unsafe { AMediaCodec_createDecoderByType(c"video/avc".as_ptr()) };
        if codec.is_null() {
            return Err(DecoderError::msg("AMediaCodec_createDecoderByType returned null"));
        }

        // SAFETY: Creates a new format object owned by this function until deleted below.
        let format = unsafe { AMediaFormat_new() };
        if format.is_null() {
            // SAFETY: The codec handle was created above and has not been deleted.
            unsafe { AMediaCodec_delete(codec) };
            return Err(DecoderError::msg("AMediaFormat_new returned null"));
        }

        // SAFETY: `format` is a live format object and both string pointers are NUL-terminated.
        unsafe { AMediaFormat_setString(format, c"mime".as_ptr(), c"video/avc".as_ptr()) };
        // SAFETY: `format` is a live format object and the key is NUL-terminated.
        unsafe { AMediaFormat_setInt32(format, c"width".as_ptr(), DECODER_WIDTH) };
        // SAFETY: `format` is a live format object and the key is NUL-terminated.
        unsafe { AMediaFormat_setInt32(format, c"height".as_ptr(), DECODER_HEIGHT) };
        // SAFETY: `format` is a live format object and the key is NUL-terminated.
        unsafe { AMediaFormat_setInt32(format, c"color-format".as_ptr(), DECODER_COLOR_FORMAT) };
        // SAFETY: `format` is a live format object and the key is NUL-terminated.
        unsafe { AMediaFormat_setInt32(format, c"low-latency".as_ptr(), 1) };
        // SAFETY: `format` is a live format object and the key is NUL-terminated.
        unsafe { AMediaFormat_setInt32(format, c"priority".as_ptr(), 0) };
        // SAFETY: `format` is a live format object and the key is NUL-terminated.
        unsafe { AMediaFormat_setInt32(format, c"operating-rate".as_ptr(), 32_767) };

        // SAFETY: `codec` and `format` are live; null surface/crypto selects CPU output buffers.
        let configured = unsafe {
            AMediaCodec_configure(
                codec,
                format,
                ptr::null_mut::<ANativeWindow>(),
                ptr::null_mut::<c_void>(),
                0,
            )
        };
        // SAFETY: The format object is no longer needed after configure returns.
        unsafe { AMediaFormat_delete(format) };
        if configured != AMEDIA_OK {
            // Some hardware decoders reject low-latency hints or a forced color format during
            // configure. Retry once with just the essential stream geometry; the actual pixel
            // format is reported later through INFO_OUTPUT_FORMAT_CHANGED.
            // SAFETY: Creates a new format object owned by this function until deleted below.
            let fallback_format = unsafe { AMediaFormat_new() };
            if fallback_format.is_null() {
                // SAFETY: The codec handle was created above and configure did not transfer ownership.
                unsafe { AMediaCodec_delete(codec) };
                return Err(fatal_error(format!(
                    "AMediaFormat_new (fallback) returned null after configure status {configured}"
                )));
            }
            // SAFETY: `fallback_format` is live and both string pointers are NUL-terminated.
            unsafe {
                AMediaFormat_setString(fallback_format, c"mime".as_ptr(), c"video/avc".as_ptr())
            };
            // SAFETY: `fallback_format` is live and the key is NUL-terminated.
            unsafe { AMediaFormat_setInt32(fallback_format, c"width".as_ptr(), DECODER_WIDTH) };
            // SAFETY: `fallback_format` is live and the key is NUL-terminated.
            unsafe { AMediaFormat_setInt32(fallback_format, c"height".as_ptr(), DECODER_HEIGHT) };

            // SAFETY: `codec` and `fallback_format` are live; null surface/crypto selects CPU output.
            let fallback_configured = unsafe {
                AMediaCodec_configure(
                    codec,
                    fallback_format,
                    ptr::null_mut::<ANativeWindow>(),
                    ptr::null_mut::<c_void>(),
                    0,
                )
            };
            // SAFETY: The fallback format object is no longer needed after configure returns.
            unsafe { AMediaFormat_delete(fallback_format) };
            if fallback_configured != AMEDIA_OK {
                // SAFETY: The codec handle was created above and configure did not transfer ownership.
                unsafe { AMediaCodec_delete(codec) };
                return Err(fatal_error(format!(
                    "AMediaCodec_configure failed with status {configured}; fallback failed with status {fallback_configured}"
                )));
            }
        }

        // SAFETY: `codec` is a configured decoder handle owned by this function.
        let started = unsafe { AMediaCodec_start(codec) };
        if started != AMEDIA_OK {
            // SAFETY: The codec handle is still owned by this function after a failed start.
            unsafe { AMediaCodec_delete(codec) };
            return Err(fatal_error(format!(
                "AMediaCodec_start failed with status {started}"
            )));
        }

        Ok(Self {
            codec,
            annex_b_buffer: Vec::new(),
            pts_us: 0,
            output_layout: OutputLayout::new(DECODER_WIDTH, DECODER_HEIGHT, DECODER_COLOR_FORMAT),
            has_output_frame: false,
        })
    }

    fn submit_input(&mut self, data: &[u8]) -> DecoderResult<()> {
        let annex_b = if crate::pdu::is_avc_format(data) {
            crate::pdu::avc_to_annex_b_into(data, &mut self.annex_b_buffer);
            self.annex_b_buffer.as_slice()
        } else {
            data
        };
        if annex_b.is_empty() {
            return Err(DecoderError::msg("MediaCodec input access unit is empty"));
        }

        // SAFETY: `self.codec` is a live decoder handle owned by this decoder.
        let dequeued = unsafe { AMediaCodec_dequeueInputBuffer(self.codec, INPUT_TIMEOUT_US) };
        if dequeued < 0 {
            return Err(DecoderError::msg("MediaCodec input buffer unavailable"));
        }
        let idx = usize::try_from(dequeued)
            .map_err(|_| DecoderError::msg("MediaCodec returned an invalid input buffer index"))?;

        let mut buffer_size: usize = 0;
        // SAFETY: `self.codec` is live and `buffer_size` is a valid writable out parameter.
        let buffer = unsafe { AMediaCodec_getInputBuffer(self.codec, idx, &mut buffer_size) };
        if buffer.is_null() {
            return Err(fatal_error("AMediaCodec_getInputBuffer returned null"));
        }
        if buffer_size < annex_b.len() {
            return Err(fatal_error(format!(
                "MediaCodec input buffer too small: {} < {}",
                buffer_size,
                annex_b.len()
            )));
        }
        // SAFETY: The codec grants writable access to `buffer_size` bytes at `buffer`, and
        // `annex_b.len() <= buffer_size` was checked above.
        unsafe { ptr::copy_nonoverlapping(annex_b.as_ptr(), buffer, annex_b.len()) };
        // SAFETY: `self.codec` is live, `idx` was dequeued above and the payload fits.
        let queued = unsafe {
            AMediaCodec_queueInputBuffer(self.codec, idx, 0, annex_b.len(), self.pts_us, 0)
        };
        if queued != AMEDIA_OK {
            return Err(fatal_error(format!(
                "AMediaCodec_queueInputBuffer failed with status {queued}"
            )));
        }
        self.pts_us = self.pts_us.wrapping_add(FRAME_INTERVAL_US);
        Ok(())
    }

    fn update_output_format(&mut self) -> DecoderResult<()> {
        // SAFETY: `self.codec` is live; the returned format is owned by the caller.
        let format = unsafe { AMediaCodec_getOutputFormat(self.codec) };
        if format.is_null() {
            return Err(fatal_error("AMediaCodec_getOutputFormat returned null"));
        }
        let layout = read_output_layout(format, &self.output_layout);
        // SAFETY: `format` was returned by AMediaCodec_getOutputFormat and is deleted once.
        unsafe { AMediaFormat_delete(format) };
        self.output_layout = layout;
        Ok(())
    }

    /// Queues one access unit and converts the first available output buffer.
    fn decode_raw_output<T>(
        &mut self,
        data: &[u8],
        convert: impl FnOnce(&[u8], &OutputLayout) -> DecoderResult<T>,
    ) -> DecoderResult<T> {
        self.submit_input(data)?;

        let deadline = Instant::now()
            + if self.has_output_frame {
                TOTAL_OUTPUT_WAIT
            } else {
                FIRST_FRAME_OUTPUT_WAIT
            };
        let mut timeout_us = FIRST_OUTPUT_TIMEOUT_US;
        loop {
            let mut info = MaybeUninit::<AMediaCodecBufferInfo>::zeroed();
            // SAFETY: `self.codec` is live and `info` points to a writable buffer.
            let dequeued =
                unsafe { AMediaCodec_dequeueOutputBuffer(self.codec, info.as_mut_ptr(), timeout_us) };
            if dequeued == AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED {
                self.update_output_format()?;
                if Instant::now() >= deadline {
                    return Err(DecoderError::msg("MediaCodec returned no picture"));
                }
                timeout_us = RETRY_OUTPUT_TIMEOUT_US;
                continue;
            }
            if dequeued == AMEDIACODEC_INFO_OUTPUT_BUFFERS_CHANGED {
                if Instant::now() >= deadline {
                    return Err(DecoderError::msg("MediaCodec returned no picture"));
                }
                timeout_us = RETRY_OUTPUT_TIMEOUT_US;
                continue;
            }
            if dequeued == AMEDIACODEC_INFO_TRY_AGAIN_LATER {
                if Instant::now() >= deadline {
                    return Err(DecoderError::msg("MediaCodec returned no picture"));
                }
                timeout_us = RETRY_OUTPUT_TIMEOUT_US;
                continue;
            }
            if dequeued < 0 {
                return Err(fatal_error(format!(
                    "AMediaCodec_dequeueOutputBuffer failed with status {dequeued}"
                )));
            }

            let idx = usize::try_from(dequeued)
                .map_err(|_| DecoderError::msg("MediaCodec returned an invalid output buffer index"))?;
            // SAFETY: A non-negative dequeue result initialized `info`.
            let info = unsafe { info.assume_init() };
            let _guard = OutputBufferGuard {
                codec: self.codec,
                idx,
            };
            if info.size <= 0 {
                continue;
            }

            let offset = usize::try_from(info.offset)
                .map_err(|_| fatal_error("MediaCodec output buffer has a negative offset"))?;
            let size = usize::try_from(info.size)
                .map_err(|_| fatal_error("MediaCodec output buffer has an invalid size"))?;
            let mut buffer_size: usize = 0;
            // SAFETY: `self.codec` is live and `buffer_size` is a valid writable out parameter.
            let buffer =
                unsafe { AMediaCodec_getOutputBuffer(self.codec, idx, &mut buffer_size) };
            if buffer.is_null() {
                return Err(fatal_error("AMediaCodec_getOutputBuffer returned null"));
            }
            let end = offset
                .checked_add(size)
                .filter(|&end| end <= buffer_size)
                .ok_or_else(|| fatal_error("MediaCodec output buffer range is out of bounds"))?;
            let output = {
                // SAFETY: The decoder grants read access to `buffer_size` bytes at `buffer` until
                // the output buffer is released; `_guard` keeps it dequeued while conversion runs.
                let slice = unsafe { core::slice::from_raw_parts(buffer.cast_const(), buffer_size) };
                let picture = slice
                    .get(offset..end)
                    .ok_or_else(|| fatal_error("MediaCodec output buffer range is out of bounds"))?;
                convert(picture, &self.output_layout)?
            };
            self.has_output_frame = true;
            return Ok(output);
        }
    }

    fn decode_rgba(&mut self, data: &[u8]) -> DecoderResult<DecodedFrame> {
        self.decode_raw_output(data, |buffer, layout| layout.to_rgba(buffer))
    }

    fn decode_planes(&mut self, data: &[u8]) -> DecoderResult<Yuv420Frame> {
        self.decode_raw_output(data, |buffer, layout| layout.to_yuv420(buffer))
    }

    fn reset_state(&mut self) {
        // SAFETY: `self.codec` is a live started decoder handle owned by this decoder.
        unsafe { AMediaCodec_flush(self.codec) };
        self.pts_us = 0;
        self.output_layout = OutputLayout::new(DECODER_WIDTH, DECODER_HEIGHT, DECODER_COLOR_FORMAT);
        self.has_output_frame = false;
    }
}

impl H264Decoder for AndroidMediaCodecDecoder {
    fn decode(&mut self, data: &[u8]) -> DecoderResult<DecodedFrame> {
        self.decode_rgba(data)
    }

    fn decode_yuv420(&mut self, data: &[u8]) -> DecoderResult<Yuv420Frame> {
        self.decode_planes(data)
    }

    fn supports_yuv420(&self) -> bool {
        true
    }

    fn reset(&mut self) {
        self.reset_state();
    }
}

impl Drop for AndroidMediaCodecDecoder {
    fn drop(&mut self) {
        if self.codec.is_null() {
            return;
        }
        // SAFETY: `self.codec` is a live decoder handle owned exclusively by this decoder.
        unsafe { AMediaCodec_stop(self.codec) };
        // SAFETY: `self.codec` was stopped above and is owned exclusively by this decoder.
        unsafe { AMediaCodec_delete(self.codec) };
    }
}

fn read_int32(format: *mut AMediaFormat, key: &CStr) -> Option<i32> {
    let mut value: i32 = 0;
    // SAFETY: `format` is a live format object and `key` is NUL-terminated with writable `value`.
    let present = unsafe { AMediaFormat_getInt32(format, key.as_ptr(), &mut value) };
    present.then_some(value)
}

fn read_output_layout(format: *mut AMediaFormat, previous: &OutputLayout) -> OutputLayout {
    let width = read_int32(format, c"width")
        .filter(|&value| value > 0)
        .unwrap_or(previous.width)
        .max(1);
    let height = read_int32(format, c"height")
        .filter(|&value| value > 0)
        .unwrap_or(previous.height)
        .max(1);
    let stride = read_int32(format, c"stride").unwrap_or(width).max(width);
    let slice_height = read_int32(format, c"slice-height")
        .unwrap_or(height)
        .max(height);
    let color_format = read_int32(format, c"color-format").unwrap_or(previous.color_format);
    let crop_left = read_int32(format, c"crop-left").unwrap_or(0);
    let crop_top = read_int32(format, c"crop-top").unwrap_or(0);
    let crop_right = read_int32(format, c"crop-right").unwrap_or(width - 1);
    let crop_bottom = read_int32(format, c"crop-bottom").unwrap_or(height - 1);
    OutputLayout {
        width,
        height,
        stride,
        slice_height,
        color_format,
        crop_left,
        crop_top,
        crop_right,
        crop_bottom,
    }
}
