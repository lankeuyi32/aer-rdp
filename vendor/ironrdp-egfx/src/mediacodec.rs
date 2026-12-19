//! Android NDK `AMediaCodec` H.264 hardware decoder.
//!
//! Decodes into an `AImageReader` surface and reads the decoded Y/U/V planes from each
//! `AImage`. On Qualcomm hardware decoders this lets Gralloc decompress the proprietary output
//! format into linear YUV planes; the NDK reports the exact strides and pixel strides, which
//! [`crate::media_pixels`] converts with the `yuv` SIMD converters using the full-range BT.709
//! transform required by MS-RDPEGFX AVC420.

use core::ffi::{c_char, c_void};
use core::mem::{MaybeUninit, offset_of, size_of};
use core::ptr;
use core::time::Duration;
use std::time::Instant;

use crate::decode::{DecodedFrame, DecoderError, DecoderResult, H264Decoder, Yuv420Frame};
use crate::media_pixels::{ChromaLayout, YuvPlanes, fatal_error};

const AMEDIA_OK: i32 = 0;
const AMEDIA_IMGREADER_NO_BUFFER_AVAILABLE: i32 = -10012;
const AMEDIACODEC_BUFFER_FLAG_CODEC_CONFIG: u32 = 2;
const AIMAGE_FORMAT_YUV_420_888: i32 = 0x23;
const AMEDIACODEC_INFO_TRY_AGAIN_LATER: isize = -1;
const AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED: isize = -2;
const AMEDIACODEC_INFO_OUTPUT_BUFFERS_CHANGED: isize = -3;

const INPUT_TIMEOUT_US: i64 = 10_000;
const FIRST_OUTPUT_TIMEOUT_US: i64 = 10_000;
const RETRY_OUTPUT_TIMEOUT_US: i64 = 2_000;
const FIRST_FRAME_OUTPUT_WAIT: Duration = Duration::from_millis(150);
const TOTAL_OUTPUT_WAIT: Duration = Duration::from_millis(40);
const FRAME_INTERVAL_US: u64 = 16_667;
const IMAGE_ACQUIRE_TIMEOUT: Duration = Duration::from_millis(30);
const IMAGE_ACQUIRE_POLL_INTERVAL: Duration = Duration::from_micros(500);

const DECODER_WIDTH: i32 = 1920;
const DECODER_HEIGHT: i32 = 1080;
const IMAGE_READER_MAX_IMAGES: i32 = 4;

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
struct AImageReader {
    _private: [u8; 0],
}

#[repr(C)]
struct AImage {
    _private: [u8; 0],
}

#[repr(C)]
#[derive(Debug, Default, Clone, Copy)]
struct AImageCropRect {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
}

const _: () = {
    assert!(size_of::<AImageCropRect>() == 16);
};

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
    fn AMediaCodec_releaseOutputBuffer(codec: *mut AMediaCodec, idx: usize, render: bool) -> i32;
    fn AMediaFormat_new() -> *mut AMediaFormat;
    fn AMediaFormat_delete(format: *mut AMediaFormat) -> i32;
    fn AMediaFormat_setString(format: *mut AMediaFormat, name: *const c_char, value: *const c_char);
    fn AMediaFormat_setInt32(format: *mut AMediaFormat, name: *const c_char, value: i32);

    fn AImageReader_new(
        width: i32,
        height: i32,
        format: i32,
        max_images: i32,
        reader: *mut *mut AImageReader,
    ) -> i32;
    fn AImageReader_delete(reader: *mut AImageReader);
    fn AImageReader_getWindow(
        reader: *mut AImageReader,
        window: *mut *mut ANativeWindow,
    ) -> i32;
    fn AImageReader_acquireLatestImage(
        reader: *mut AImageReader,
        image: *mut *mut AImage,
    ) -> i32;
    fn AImage_delete(image: *mut AImage);
    fn AImage_getWidth(image: *const AImage, width: *mut i32) -> i32;
    fn AImage_getHeight(image: *const AImage, height: *mut i32) -> i32;
    fn AImage_getCropRect(image: *const AImage, rect: *mut AImageCropRect) -> i32;
    fn AImage_getPlaneData(
        image: *const AImage,
        plane_idx: i32,
        data: *mut *mut u8,
        data_length: *mut i32,
    ) -> i32;
    fn AImage_getPlaneRowStride(
        image: *const AImage,
        plane_idx: i32,
        row_stride: *mut i32,
    ) -> i32;
    fn AImage_getPlanePixelStride(
        image: *const AImage,
        plane_idx: i32,
        pixel_stride: *mut i32,
    ) -> i32;
}

/// Releases an acquired `AImage` even when conversion fails.
struct ImageGuard {
    image: *mut AImage,
}

impl Drop for ImageGuard {
    fn drop(&mut self) {
        // SAFETY: `image` was acquired from the live reader and is deleted exactly once.
        unsafe { AImage_delete(self.image) };
    }
}

#[derive(Clone, Copy)]
struct PlaneInfo {
    data: *mut u8,
    len: usize,
    row_stride: usize,
    pixel_stride: usize,
}

/// H.264 hardware decoder backed by Android's `MediaCodec` (`libmediandk`).
///
/// The decoder owns its `AMediaCodec` and `AImageReader` handles exclusively and is only used
/// from one session thread, which makes sending it between threads sound.
pub struct AndroidMediaCodecDecoder {
    codec: *mut AMediaCodec,
    reader: *mut AImageReader,
    annex_b_buffer: Vec<u8>,
    pts_us: u64,
    has_output_frame: bool,
    logged_output_layout: bool,
}

// SAFETY: This decoder has exclusive ownership of its codec and reader handles and never shares
// them.
unsafe impl Send for AndroidMediaCodecDecoder {}

impl AndroidMediaCodecDecoder {
    /// Creates, configures and starts the platform H.264 decoder.
    pub fn new() -> DecoderResult<Self> {
        let mut reader: *mut AImageReader = ptr::null_mut();
        // SAFETY: `reader` is a valid writable out parameter for a new reader handle.
        let reader_status = unsafe {
            AImageReader_new(
                DECODER_WIDTH,
                DECODER_HEIGHT,
                AIMAGE_FORMAT_YUV_420_888,
                IMAGE_READER_MAX_IMAGES,
                &mut reader,
            )
        };
        if reader_status != AMEDIA_OK || reader.is_null() {
            if !reader.is_null() {
                // SAFETY: The reader handle was created above and is owned by this function.
                unsafe { AImageReader_delete(reader) };
            }
            return Err(fatal_error(format!(
                "AImageReader_new failed with status {reader_status}"
            )));
        }

        let mut window: *mut ANativeWindow = ptr::null_mut();
        // SAFETY: `reader` is live and `window` is a valid writable out parameter. The window is
        // owned by the reader and must not be released separately.
        let window_status = unsafe { AImageReader_getWindow(reader, &mut window) };
        if window_status != AMEDIA_OK || window.is_null() {
            // SAFETY: The reader handle was created above and is owned by this function.
            unsafe { AImageReader_delete(reader) };
            return Err(fatal_error(format!(
                "AImageReader_getWindow failed with status {window_status}"
            )));
        }

        // SAFETY: The MIME string literal is NUL-terminated and statically valid.
        let codec = unsafe { AMediaCodec_createDecoderByType(c"video/avc".as_ptr()) };
        if codec.is_null() {
            // SAFETY: The reader handle was created above and is owned by this function.
            unsafe { AImageReader_delete(reader) };
            return Err(DecoderError::msg("AMediaCodec_createDecoderByType returned null"));
        }

        // SAFETY: Creates a new format object owned by this function until deleted below.
        let format = unsafe { AMediaFormat_new() };
        if format.is_null() {
            // SAFETY: The codec handle was created above and has not been deleted.
            unsafe { AMediaCodec_delete(codec) };
            // SAFETY: The reader handle was created above and is owned by this function.
            unsafe { AImageReader_delete(reader) };
            return Err(DecoderError::msg("AMediaFormat_new returned null"));
        }

        // SAFETY: `format` is a live format object and both string pointers are NUL-terminated.
        unsafe { AMediaFormat_setString(format, c"mime".as_ptr(), c"video/avc".as_ptr()) };
        // SAFETY: `format` is a live format object and the key is NUL-terminated.
        unsafe { AMediaFormat_setInt32(format, c"width".as_ptr(), DECODER_WIDTH) };
        // SAFETY: `format` is a live format object and the key is NUL-terminated.
        unsafe { AMediaFormat_setInt32(format, c"height".as_ptr(), DECODER_HEIGHT) };
        // SAFETY: `format` is a live format object and the key is NUL-terminated.
        unsafe { AMediaFormat_setInt32(format, c"low-latency".as_ptr(), 1) };
        // SAFETY: `format` is a live format object and the key is NUL-terminated.
        unsafe { AMediaFormat_setInt32(format, c"priority".as_ptr(), 0) };
        // SAFETY: `format` is a live format object and the key is NUL-terminated.
        unsafe { AMediaFormat_setInt32(format, c"operating-rate".as_ptr(), 32_767) };
        // SAFETY: `format` is a live format object and the key is NUL-terminated.
        unsafe {
            AMediaFormat_setInt32(format, c"vendor.qti-ext-dec-low-latency.enable".as_ptr(), 1)
        };
        // SAFETY: `format` is a live format object and the key is NUL-terminated.
        unsafe {
            AMediaFormat_setInt32(format, c"vendor.qti-ext-dec-picture-order.enable".as_ptr(), 1)
        };

        // SAFETY: `codec`, `format` and `window` are live; rendering to the reader window lets
        // Gralloc produce linear YUV planes.
        let configured = unsafe {
            AMediaCodec_configure(
                codec,
                format,
                window,
                ptr::null_mut::<c_void>(),
                0,
            )
        };
        // SAFETY: The format object is no longer needed after configure returns.
        unsafe { AMediaFormat_delete(format) };
        if configured != AMEDIA_OK {
            // Some hardware decoders reject low-latency hints during configure. Retry once
            // with just the essential stream geometry; the reader window still provides the
            // true output geometry through each AImage.
            // SAFETY: Creates a new format object owned by this function until deleted below.
            let fallback_format = unsafe { AMediaFormat_new() };
            if fallback_format.is_null() {
                // SAFETY: The codec handle was created above and configure did not transfer
                // ownership; the reader is deleted after the codec.
                unsafe { AMediaCodec_delete(codec) };
                // SAFETY: The reader handle was created above and is owned by this function.
                unsafe { AImageReader_delete(reader) };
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

            // SAFETY: `codec`, `fallback_format` and `window` are live.
            let fallback_configured = unsafe {
                AMediaCodec_configure(
                    codec,
                    fallback_format,
                    window,
                    ptr::null_mut::<c_void>(),
                    0,
                )
            };
            // SAFETY: The fallback format object is no longer needed after configure returns.
            unsafe { AMediaFormat_delete(fallback_format) };
            if fallback_configured != AMEDIA_OK {
                // SAFETY: The codec handle was created above and configure did not transfer
                // ownership; the reader is deleted after the codec.
                unsafe { AMediaCodec_delete(codec) };
                // SAFETY: The reader handle was created above and is owned by this function.
                unsafe { AImageReader_delete(reader) };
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
            // SAFETY: The reader handle was created above and is owned by this function.
            unsafe { AImageReader_delete(reader) };
            return Err(fatal_error(format!(
                "AMediaCodec_start failed with status {started}"
            )));
        }

        Ok(Self {
            codec,
            reader,
            annex_b_buffer: Vec::new(),
            pts_us: 0,
            has_output_frame: false,
            logged_output_layout: false,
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

    /// Releases the newest image already queued in the reader so it cannot be mistaken for the
    /// frame rendered next.
    fn drain_latest_image(&mut self) {
        let mut stale: *mut AImage = ptr::null_mut();
        // SAFETY: `self.reader` is live and `stale` is a valid writable out parameter.
        let status = unsafe { AImageReader_acquireLatestImage(self.reader, &mut stale) };
        if status == AMEDIA_OK && !stale.is_null() {
            // SAFETY: `stale` was acquired from the reader and is deleted exactly once.
            unsafe { AImage_delete(stale) };
        }
    }

    /// Drains every image currently queued in the reader.
    fn drain_all_images(&mut self) {
        for _ in 0..IMAGE_READER_MAX_IMAGES {
            let mut image: *mut AImage = ptr::null_mut();
            // SAFETY: `self.reader` is live and `image` is a valid writable out parameter.
            let status = unsafe { AImageReader_acquireLatestImage(self.reader, &mut image) };
            if status != AMEDIA_OK || image.is_null() {
                break;
            }
            // SAFETY: `image` was acquired from the reader and is deleted exactly once.
            unsafe { AImage_delete(image) };
        }
    }

    /// Queues one access unit, renders the first available picture to the reader and converts
    /// the acquired image.
    fn decode_raw_output<T, F>(&mut self, data: &[u8], decode_image: F) -> DecoderResult<T>
    where
        F: for<'a> FnOnce(YuvPlanes<'a>) -> DecoderResult<T>,
    {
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
            if dequeued == AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED
                || dequeued == AMEDIACODEC_INFO_OUTPUT_BUFFERS_CHANGED
            {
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
            if (info.flags & AMEDIACODEC_BUFFER_FLAG_CODEC_CONFIG) != 0 {
                // SAFETY: `idx` was dequeued from this live codec and is released without
                // rendering.
                unsafe { AMediaCodec_releaseOutputBuffer(self.codec, idx, false) };
                continue;
            }

            self.drain_latest_image();
            // SAFETY: `idx` was dequeued from this live codec; rendering delivers the picture to
            // the reader's surface.
            let released = unsafe { AMediaCodec_releaseOutputBuffer(self.codec, idx, true) };
            if released != AMEDIA_OK {
                return Err(fatal_error(format!(
                    "AMediaCodec_releaseOutputBuffer failed with status {released}"
                )));
            }

            let acquire_start = Instant::now();
            let image = loop {
                let mut candidate: *mut AImage = ptr::null_mut();
                // SAFETY: `self.reader` is live and `candidate` is a writable out parameter.
                let status =
                    unsafe { AImageReader_acquireLatestImage(self.reader, &mut candidate) };
                if status == AMEDIA_OK {
                    if candidate.is_null() {
                        return Err(fatal_error(
                            "AImageReader_acquireLatestImage returned a null image",
                        ));
                    }
                    break candidate;
                }
                // The common transient status is AMEDIA_IMGREADER_NO_BUFFER_AVAILABLE (-10012)
                // while rendering has not finished yet; other non-OK statuses are also retried
                // until the deadline.
                if status != AMEDIA_IMGREADER_NO_BUFFER_AVAILABLE && status != AMEDIA_OK {
                    tracing::debug!(status, "AImageReader returned a transient status");
                }
                if acquire_start.elapsed() >= IMAGE_ACQUIRE_TIMEOUT {
                    return Err(DecoderError::msg(format!(
                        "AImageReader returned no image (last status {status})"
                    )));
                }
                std::thread::sleep(IMAGE_ACQUIRE_POLL_INTERVAL);
            };
            // Wrap the acquired image immediately so every error path releases it.
            let _image_guard = ImageGuard { image };

            let mut width: i32 = 0;
            // SAFETY: `image` is live and `width` is a writable out parameter.
            let width_status = unsafe { AImage_getWidth(image, &mut width) };
            let mut height: i32 = 0;
            // SAFETY: `image` is live and `height` is a writable out parameter.
            let height_status = unsafe { AImage_getHeight(image, &mut height) };
            if width_status != AMEDIA_OK || height_status != AMEDIA_OK {
                return Err(fatal_error(format!(
                    "AImage_getWidth/Height failed with status {width_status}/{height_status}"
                )));
            }
            let width = usize::try_from(width)
                .ok()
                .filter(|&value| value > 0)
                .ok_or_else(|| fatal_error("AImage reported an invalid width"))?;
            let height = usize::try_from(height)
                .ok()
                .filter(|&value| value > 0)
                .ok_or_else(|| fatal_error("AImage reported an invalid height"))?;

            let mut crop = AImageCropRect::default();
            // SAFETY: `image` is live and `crop` is a writable out parameter.
            let crop_status = unsafe { AImage_getCropRect(image, &mut crop) };
            let (crop_left, crop_top, crop_right, crop_bottom) = if crop_status == AMEDIA_OK {
                (
                    usize::try_from(crop.left).unwrap_or(0),
                    usize::try_from(crop.top).unwrap_or(0),
                    usize::try_from(crop.right).unwrap_or(width),
                    usize::try_from(crop.bottom).unwrap_or(height),
                )
            } else {
                (0, 0, width, height)
            };

            let y = read_plane(image, 0)?;
            let u = read_plane(image, 1)?;
            let v = read_plane(image, 2)?;

            let chroma_layout;
            let chroma = if u.pixel_stride == 2 && v.pixel_stride == 2 && u.row_stride == v.row_stride
            {
                if v.data.addr() == u.data.addr().wrapping_add(1) {
                    let uv_len = u.len.max(v.len.saturating_add(1));
                    // SAFETY: `v.data` is one byte past `u.data` inside the same mapping of the
                    // live AImage, so `uv_len` bytes starting at `u.data` stay in bounds.
                    let uv = unsafe { core::slice::from_raw_parts(u.data.cast_const(), uv_len) };
                    chroma_layout = "NV12";
                    ChromaLayout::Nv12(uv)
                } else if u.data.addr() == v.data.addr().wrapping_add(1) {
                    let vu_len = v.len.max(u.len.saturating_add(1));
                    // SAFETY: `u.data` is one byte past `v.data` inside the same mapping of the
                    // live AImage, so `vu_len` bytes starting at `v.data` stay in bounds.
                    let vu = unsafe { core::slice::from_raw_parts(v.data.cast_const(), vu_len) };
                    chroma_layout = "NV21";
                    ChromaLayout::Nv21(vu)
                } else {
                    // SAFETY: Both planes belong to the live AImage and stay valid until the
                    // guard is dropped.
                    let u_slice = unsafe { core::slice::from_raw_parts(u.data.cast_const(), u.len) };
                    // SAFETY: Both planes belong to the live AImage and stay valid until the
                    // guard is dropped.
                    let v_slice = unsafe { core::slice::from_raw_parts(v.data.cast_const(), v.len) };
                    chroma_layout = "Generic";
                    ChromaLayout::Planar {
                        u: u_slice,
                        v: v_slice,
                        u_stride: u.row_stride,
                        v_stride: v.row_stride,
                        u_pixel_stride: u.pixel_stride,
                        v_pixel_stride: v.pixel_stride,
                    }
                }
            } else {
                // SAFETY: Both planes belong to the live AImage and stay valid until the guard
                // is dropped.
                let u_slice = unsafe { core::slice::from_raw_parts(u.data.cast_const(), u.len) };
                // SAFETY: Both planes belong to the live AImage and stay valid until the guard
                // is dropped.
                let v_slice = unsafe { core::slice::from_raw_parts(v.data.cast_const(), v.len) };
                chroma_layout = if u.pixel_stride == 1 && v.pixel_stride == 1 {
                    "I420"
                } else {
                    "Generic"
                };
                ChromaLayout::Planar {
                    u: u_slice,
                    v: v_slice,
                    u_stride: u.row_stride,
                    v_stride: v.row_stride,
                    u_pixel_stride: u.pixel_stride,
                    v_pixel_stride: v.pixel_stride,
                }
            };
            // SAFETY: The Y plane belongs to the live AImage and stays valid until the guard is
            // dropped.
            let y_slice = unsafe { core::slice::from_raw_parts(y.data.cast_const(), y.len) };

            let planes = YuvPlanes {
                y: y_slice,
                y_stride: y.row_stride,
                uv_stride: u.row_stride,
                chroma,
                crop_left,
                crop_top,
                crop_right,
                crop_bottom,
            };
            let output = decode_image(planes)?;

            if !self.logged_output_layout {
                self.logged_output_layout = true;
                tracing::info!(
                    width,
                    height,
                    crop_left,
                    crop_top,
                    crop_right,
                    crop_bottom,
                    y_row_stride = y.row_stride,
                    u_row_stride = u.row_stride,
                    u_pixel_stride = u.pixel_stride,
                    chroma_layout,
                    "MediaCodec AImageReader output layout"
                );
            }
            self.has_output_frame = true;
            return Ok(output);
        }
    }

    fn decode_rgba(&mut self, data: &[u8]) -> DecoderResult<DecodedFrame> {
        self.decode_raw_output(data, |planes| planes.to_rgba())
    }

    fn decode_planes(&mut self, data: &[u8]) -> DecoderResult<Yuv420Frame> {
        self.decode_raw_output(data, |planes| planes.to_yuv420())
    }

    fn reset_state(&mut self) {
        // SAFETY: `self.codec` is a live started decoder handle owned by this decoder.
        unsafe { AMediaCodec_flush(self.codec) };
        self.drain_all_images();
        self.pts_us = 0;
        self.has_output_frame = false;
    }
}

/// Reads the data pointer, length and layout strides of one `AImage` plane.
fn read_plane(image: *const AImage, plane_idx: i32) -> DecoderResult<PlaneInfo> {
    let mut data: *mut u8 = ptr::null_mut();
    let mut data_length: i32 = 0;
    // SAFETY: `image` is live and both out parameters are writable.
    let data_status = unsafe { AImage_getPlaneData(image, plane_idx, &mut data, &mut data_length) };
    if data_status != AMEDIA_OK || data.is_null() {
        return Err(fatal_error(format!(
            "AImage_getPlaneData({plane_idx}) failed with status {data_status}"
        )));
    }
    let len = usize::try_from(data_length)
        .map_err(|_| fatal_error("AImage reported a negative plane length"))?;
    let mut row_stride: i32 = 0;
    // SAFETY: `image` is live and `row_stride` is a writable out parameter.
    let stride_status = unsafe { AImage_getPlaneRowStride(image, plane_idx, &mut row_stride) };
    let row_stride = usize::try_from(row_stride)
        .ok()
        .filter(|&value| value > 0 && stride_status == AMEDIA_OK)
        .ok_or_else(|| {
            fatal_error(format!(
                "AImage_getPlaneRowStride({plane_idx}) failed with status {stride_status}"
            ))
        })?;
    let mut pixel_stride: i32 = 0;
    // SAFETY: `image` is live and `pixel_stride` is a writable out parameter.
    let pixel_status = unsafe { AImage_getPlanePixelStride(image, plane_idx, &mut pixel_stride) };
    let pixel_stride = usize::try_from(pixel_stride)
        .ok()
        .filter(|&value| value > 0 && pixel_status == AMEDIA_OK)
        .ok_or_else(|| {
            fatal_error(format!(
                "AImage_getPlanePixelStride({plane_idx}) failed with status {pixel_status}"
            ))
        })?;
    Ok(PlaneInfo {
        data,
        len,
        row_stride,
        pixel_stride,
    })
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
        // Stop and delete the codec first so it releases its reference to the reader window
        // before the reader itself is deleted.
        if !self.codec.is_null() {
            // SAFETY: `self.codec` is a live decoder handle owned exclusively by this decoder.
            unsafe { AMediaCodec_stop(self.codec) };
            // SAFETY: `self.codec` was stopped above and is owned exclusively by this decoder.
            unsafe { AMediaCodec_delete(self.codec) };
        }
        if !self.reader.is_null() {
            // SAFETY: `self.reader` is owned exclusively by this decoder and the codec has been
            // deleted already.
            unsafe { AImageReader_delete(self.reader) };
        }
    }
}
