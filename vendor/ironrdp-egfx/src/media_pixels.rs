//! Pure pixel-layout handling and NV12/I420 conversion used by the Android MediaCodec decoder.
//!
//! The layout arithmetic and plane conversion live here without any Android dependency so the
//! host test suite can exercise stride padding, crop rectangles and both supported color formats.

use core::fmt;

use crate::decode::{DecodedFrame, DecoderError, DecoderResult, Yuv420Frame};

/// Android `COLOR_FormatYUV420Planar` (I420).
#[cfg_attr(not(any(target_os = "android", test)), expect(dead_code, reason = "used by the Android MediaCodec decoder and host unit tests"))]
pub(crate) const COLOR_FORMAT_YUV420_PLANAR: i32 = 19;
/// Android `COLOR_FormatYUV420SemiPlanar` (NV12).
#[cfg_attr(not(any(target_os = "android", test)), expect(dead_code, reason = "used by the Android MediaCodec decoder and host unit tests"))]
pub(crate) const COLOR_FORMAT_YUV420_SEMI_PLANAR: i32 = 21;

/// Marker source stored inside [`DecoderError`] for failures that should trigger fallback.
#[derive(Debug)]
struct FatalMediaCodecError;

impl fmt::Display for FatalMediaCodecError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("fatal MediaCodec decoder error")
    }
}

impl core::error::Error for FatalMediaCodecError {}

#[cfg_attr(not(any(target_os = "android", test)), expect(dead_code, reason = "used by the Android MediaCodec decoder and host unit tests"))]
pub(crate) fn fatal_error(context: impl Into<String>) -> DecoderError {
    DecoderError::new(context, FatalMediaCodecError)
}

/// Whether `err` (or one of its sources) is a fatal MediaCodec failure.
pub fn is_fatal_decode_error(err: &DecoderError) -> bool {
    let mut source = core::error::Error::source(err);
    while let Some(inner) = source {
        if inner.downcast_ref::<FatalMediaCodecError>().is_some() {
            return true;
        }
        source = inner.source();
    }
    false
}

/// Output format information reported by `AMediaCodec_getOutputFormat`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[cfg_attr(not(any(target_os = "android", test)), expect(dead_code, reason = "used by the Android MediaCodec decoder and host unit tests"))]
pub(crate) struct OutputLayout {
    pub(crate) width: i32,
    pub(crate) height: i32,
    pub(crate) stride: i32,
    pub(crate) slice_height: i32,
    pub(crate) color_format: i32,
    pub(crate) crop_left: i32,
    pub(crate) crop_top: i32,
    pub(crate) crop_right: i32,
    pub(crate) crop_bottom: i32,
}

impl OutputLayout {
    #[cfg_attr(not(any(target_os = "android", test)), expect(dead_code, reason = "used by the Android MediaCodec decoder and host unit tests"))]
    pub(crate) const fn new(width: i32, height: i32, color_format: i32) -> Self {
        Self {
            width,
            height,
            stride: width,
            slice_height: height,
            color_format,
            crop_left: 0,
            crop_top: 0,
            crop_right: -1,
            crop_bottom: -1,
        }
    }

    #[cfg_attr(not(any(target_os = "android", test)), expect(dead_code, reason = "used by the Android MediaCodec decoder and host unit tests"))]
    pub(crate) fn to_rgba(&self, buffer: &[u8]) -> DecoderResult<DecodedFrame> {
        let geometry = Geometry::from_layout(self)?;
        match geometry.color_format {
            COLOR_FORMAT_YUV420_SEMI_PLANAR => nv12_to_rgba(buffer, &geometry),
            COLOR_FORMAT_YUV420_PLANAR => i420_to_rgba(buffer, &geometry),
            other => Err(fatal_error(format!(
                "unsupported MediaCodec output color format {other}"
            ))),
        }
    }

    #[cfg_attr(not(any(target_os = "android", test)), expect(dead_code, reason = "used by the Android MediaCodec decoder and host unit tests"))]
    pub(crate) fn to_yuv420(&self, buffer: &[u8]) -> DecoderResult<Yuv420Frame> {
        let geometry = Geometry::from_layout(self)?;
        match geometry.color_format {
            COLOR_FORMAT_YUV420_SEMI_PLANAR => nv12_to_yuv420(buffer, &geometry),
            COLOR_FORMAT_YUV420_PLANAR => i420_to_yuv420(buffer, &geometry),
            other => Err(fatal_error(format!(
                "unsupported MediaCodec output color format {other}"
            ))),
        }
    }
}

struct Geometry {
    color_format: i32,
    y_stride: usize,
    slice_height: usize,
    /// Byte offset of the first chroma row, `slice_height * y_stride`.
    slice_bytes: usize,
    crop_left: usize,
    crop_top: usize,
    out_width: usize,
    out_height: usize,
    y_offset: usize,
    chroma_height: usize,
}

impl Geometry {
    fn from_layout(layout: &OutputLayout) -> DecoderResult<Self> {
        let width = positive(layout.width).ok_or_else(|| DecoderError::msg("MediaCodec reported an invalid output width"))?;
        let height = positive(layout.height).ok_or_else(|| DecoderError::msg("MediaCodec reported an invalid output height"))?;
        let y_stride = positive(layout.stride).unwrap_or(width).max(width);
        let slice_height = positive(layout.slice_height).unwrap_or(height).max(height);
        let slice_bytes = slice_height
            .checked_mul(y_stride)
            .ok_or_else(|| DecoderError::msg("MediaCodec output layout overflows the buffer size"))?;

        let crop_left = non_negative(layout.crop_left).min(width - 1);
        let crop_top = non_negative(layout.crop_top).min(height - 1);
        let crop_right = match usize::try_from(layout.crop_right) {
            Ok(value) if value < width => value,
            _ => width - 1,
        };
        let crop_bottom = match usize::try_from(layout.crop_bottom) {
            Ok(value) if value < height => value,
            _ => height - 1,
        };
        if crop_right < crop_left || crop_bottom < crop_top {
            return Err(DecoderError::msg("MediaCodec output crop rectangle is empty"));
        }
        let out_width = crop_right - crop_left + 1;
        let out_height = crop_bottom - crop_top + 1;
        let y_offset = crop_top
            .checked_mul(y_stride)
            .and_then(|value| value.checked_add(crop_left))
            .ok_or_else(|| DecoderError::msg("MediaCodec output crop offset overflows"))?;
        let chroma_height = out_height.div_ceil(2);

        Ok(Self {
            color_format: layout.color_format,
            y_stride,
            slice_height,
            slice_bytes,
            crop_left,
            crop_top,
            out_width,
            out_height,
            y_offset,
            chroma_height,
        })
    }
}

fn positive(value: i32) -> Option<usize> {
    usize::try_from(value).ok().filter(|&value| value > 0)
}

fn non_negative(value: i32) -> usize {
    usize::try_from(value).unwrap_or(0)
}

fn plane_slice<'a>(
    buffer: &'a [u8],
    offset: usize,
    stride: usize,
    rows: usize,
    row_bytes: usize,
) -> DecoderResult<&'a [u8]> {
    if rows == 0 || row_bytes == 0 || stride < row_bytes {
        return Err(DecoderError::msg("MediaCodec plane stride is too small for the crop"));
    }
    let needed = stride
        .checked_mul(rows - 1)
        .and_then(|value| value.checked_add(row_bytes))
        .ok_or_else(|| DecoderError::msg("MediaCodec output plane size overflows"))?;
    let end = offset
        .checked_add(needed)
        .ok_or_else(|| DecoderError::msg("MediaCodec output plane offset overflows"))?;
    buffer
        .get(offset..end)
        .ok_or_else(|| DecoderError::msg("MediaCodec output buffer is smaller than the picture layout"))
}

fn rgba_buffer(geometry: &Geometry) -> DecoderResult<(Vec<u8>, u32, u32, u32)> {
    let width = u32::try_from(geometry.out_width)
        .map_err(|_| DecoderError::msg("MediaCodec output width exceeds u32"))?;
    let height = u32::try_from(geometry.out_height)
        .map_err(|_| DecoderError::msg("MediaCodec output height exceeds u32"))?;
    let rgba_stride = geometry
        .out_width
        .checked_mul(4)
        .and_then(|value| u32::try_from(value).ok())
        .ok_or_else(|| DecoderError::msg("MediaCodec RGBA stride overflows"))?;
    let rgba_size = geometry
        .out_width
        .checked_mul(geometry.out_height)
        .and_then(|value| value.checked_mul(4))
        .ok_or_else(|| DecoderError::msg("MediaCodec RGBA buffer size overflows"))?;
    Ok((vec![0u8; rgba_size], width, height, rgba_stride))
}

fn nv12_planes<'a>(buffer: &'a [u8], geometry: &Geometry) -> DecoderResult<(&'a [u8], &'a [u8])> {
    let y_plane = plane_slice(
        buffer,
        geometry.y_offset,
        geometry.y_stride,
        geometry.out_height,
        geometry.out_width,
    )?;
    let chroma_offset_row = (geometry.crop_top / 2)
        .checked_mul(geometry.y_stride)
        .ok_or_else(|| DecoderError::msg("MediaCodec NV12 chroma offset overflows"))?;
    let uv_offset = geometry
        .slice_bytes
        .checked_add(chroma_offset_row)
        .and_then(|value| value.checked_add(geometry.crop_left & !1))
        .ok_or_else(|| DecoderError::msg("MediaCodec NV12 chroma offset overflows"))?;
    let chroma_row_bytes = geometry.out_width.div_ceil(2) * 2;
    let uv_plane = plane_slice(
        buffer,
        uv_offset,
        geometry.y_stride,
        geometry.chroma_height,
        chroma_row_bytes,
    )?;
    Ok((y_plane, uv_plane))
}

fn nv12_to_rgba(buffer: &[u8], geometry: &Geometry) -> DecoderResult<DecodedFrame> {
    let (y_plane, uv_plane) = nv12_planes(buffer, geometry)?;
    let (mut rgba, width, height, rgba_stride) = rgba_buffer(geometry)?;
    let y_stride = u32::try_from(geometry.y_stride)
        .map_err(|_| DecoderError::msg("MediaCodec luma stride exceeds u32"))?;
    let image = yuv::YuvBiPlanarImage {
        y_plane,
        y_stride,
        uv_plane,
        uv_stride: y_stride,
        width,
        height,
    };
    yuv::yuv_nv12_to_rgba(
        &image,
        &mut rgba,
        rgba_stride,
        yuv::YuvRange::Full,
        yuv::YuvStandardMatrix::Bt709,
        yuv::YuvConversionMode::Balanced,
    )
    .map_err(|error| DecoderError::new("failed to convert NV12 to RGBA", error))?;
    Ok(DecodedFrame::new(rgba, width, height))
}

fn i420_planes<'a>(buffer: &'a [u8], geometry: &Geometry) -> DecoderResult<(&'a [u8], &'a [u8], &'a [u8])> {
    if geometry.y_stride % 2 != 0 {
        return Err(DecoderError::msg("MediaCodec I420 luma stride is odd"));
    }
    let uv_stride = geometry.y_stride / 2;
    let chroma_row_bytes = geometry.out_width.div_ceil(2);
    let chroma_offset_row = (geometry.crop_top / 2)
        .checked_mul(uv_stride)
        .ok_or_else(|| DecoderError::msg("MediaCodec I420 chroma offset overflows"))?;
    let chroma_offset_col = geometry.crop_left / 2;

    let y_plane = plane_slice(
        buffer,
        geometry.y_offset,
        geometry.y_stride,
        geometry.out_height,
        geometry.out_width,
    )?;

    let u_offset = geometry
        .slice_bytes
        .checked_add(chroma_offset_row)
        .and_then(|value| value.checked_add(chroma_offset_col))
        .ok_or_else(|| DecoderError::msg("MediaCodec I420 U plane offset overflows"))?;
    let u_plane = plane_slice(
        buffer,
        u_offset,
        uv_stride,
        geometry.chroma_height,
        chroma_row_bytes,
    )?;

    let v_base = geometry
        .slice_bytes
        .checked_add(
            (geometry.slice_height / 2)
                .checked_mul(uv_stride)
                .ok_or_else(|| DecoderError::msg("MediaCodec I420 V plane offset overflows"))?,
        )
        .ok_or_else(|| DecoderError::msg("MediaCodec I420 V plane offset overflows"))?;
    let v_offset = v_base
        .checked_add(chroma_offset_row)
        .and_then(|value| value.checked_add(chroma_offset_col))
        .ok_or_else(|| DecoderError::msg("MediaCodec I420 V plane offset overflows"))?;
    let v_plane = plane_slice(
        buffer,
        v_offset,
        uv_stride,
        geometry.chroma_height,
        chroma_row_bytes,
    )?;

    Ok((y_plane, u_plane, v_plane))
}

fn i420_to_rgba(buffer: &[u8], geometry: &Geometry) -> DecoderResult<DecodedFrame> {
    let (y_plane, u_plane, v_plane) = i420_planes(buffer, geometry)?;
    let (mut rgba, width, height, rgba_stride) = rgba_buffer(geometry)?;
    let y_stride = u32::try_from(geometry.y_stride)
        .map_err(|_| DecoderError::msg("MediaCodec luma stride exceeds u32"))?;
    let uv_stride = u32::try_from(geometry.y_stride / 2)
        .map_err(|_| DecoderError::msg("MediaCodec chroma stride exceeds u32"))?;
    let image = yuv::YuvPlanarImage {
        y_plane,
        y_stride,
        u_plane,
        u_stride: uv_stride,
        v_plane,
        v_stride: uv_stride,
        width,
        height,
    };
    yuv::yuv420_to_rgba(
        &image,
        &mut rgba,
        rgba_stride,
        yuv::YuvRange::Full,
        yuv::YuvStandardMatrix::Bt709,
    )
    .map_err(|error| DecoderError::new("failed to convert I420 to RGBA", error))?;
    Ok(DecodedFrame::new(rgba, width, height))
}

fn nv12_to_yuv420(buffer: &[u8], geometry: &Geometry) -> DecoderResult<Yuv420Frame> {
    let (y_plane, uv_plane) = nv12_planes(buffer, geometry)?;
    let (width, height) = frame_dimensions(geometry)?;
    let chroma_width = geometry.out_width.div_ceil(2);
    let chroma_stride = chroma_width;
    let luma = copy_rows(y_plane, geometry.y_stride, geometry.out_width, geometry.out_height)?;
    let mut u = Vec::with_capacity(chroma_width * geometry.chroma_height);
    let mut v = Vec::with_capacity(chroma_width * geometry.chroma_height);
    for row in 0..geometry.chroma_height {
        let start = row * geometry.y_stride;
        let row_bytes = uv_plane
            .get(start..start + chroma_width * 2)
            .ok_or_else(|| DecoderError::msg("MediaCodec NV12 chroma row is out of bounds"))?;
        for pair in row_bytes.chunks_exact(2) {
            u.push(pair[0]);
            v.push(pair[1]);
        }
    }
    Yuv420Frame::new(
        width,
        height,
        luma,
        geometry.out_width,
        u,
        v,
        chroma_stride,
    )
}

fn i420_to_yuv420(buffer: &[u8], geometry: &Geometry) -> DecoderResult<Yuv420Frame> {
    let (y_plane, u_plane, v_plane) = i420_planes(buffer, geometry)?;
    let (width, height) = frame_dimensions(geometry)?;
    let chroma_width = geometry.out_width.div_ceil(2);
    let uv_stride = geometry.y_stride / 2;
    let luma = copy_rows(y_plane, geometry.y_stride, geometry.out_width, geometry.out_height)?;
    let u = copy_rows(u_plane, uv_stride, chroma_width, geometry.chroma_height)?;
    let v = copy_rows(v_plane, uv_stride, chroma_width, geometry.chroma_height)?;
    Yuv420Frame::new(width, height, luma, geometry.out_width, u, v, chroma_width)
}

fn frame_dimensions(geometry: &Geometry) -> DecoderResult<(u16, u16)> {
    let width = u16::try_from(geometry.out_width)
        .map_err(|_| DecoderError::msg("MediaCodec picture width exceeds 65535"))?;
    let height = u16::try_from(geometry.out_height)
        .map_err(|_| DecoderError::msg("MediaCodec picture height exceeds 65535"))?;
    Ok((width, height))
}

fn copy_rows(plane: &[u8], stride: usize, row_bytes: usize, rows: usize) -> DecoderResult<Vec<u8>> {
    let total = row_bytes
        .checked_mul(rows)
        .ok_or_else(|| DecoderError::msg("MediaCodec plane copy size overflows"))?;
    let mut output = Vec::with_capacity(total);
    for row in 0..rows {
        let start = row
            .checked_mul(stride)
            .ok_or_else(|| DecoderError::msg("MediaCodec plane row offset overflows"))?;
        let end = start
            .checked_add(row_bytes)
            .ok_or_else(|| DecoderError::msg("MediaCodec plane row end overflows"))?;
        let source = plane
            .get(start..end)
            .ok_or_else(|| DecoderError::msg("MediaCodec plane row is out of bounds"))?;
        output.extend_from_slice(source);
    }
    Ok(output)
}

#[cfg(test)]
mod tests {
    use super::{
        COLOR_FORMAT_YUV420_PLANAR, COLOR_FORMAT_YUV420_SEMI_PLANAR, OutputLayout, is_fatal_decode_error,
    };

    fn layout(
        width: i32,
        height: i32,
        stride: i32,
        slice_height: i32,
        color_format: i32,
        crop_left: i32,
        crop_top: i32,
        crop_right: i32,
        crop_bottom: i32,
    ) -> OutputLayout {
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

    fn fill_padded_nv12() -> (Vec<u8>, OutputLayout) {
        let width = 8i32;
        let height = 6i32;
        let stride = 10usize;
        let slice_height = 8usize;
        let layout = layout(
            width,
            height,
            layout_stride(stride),
            layout_stride(slice_height),
            COLOR_FORMAT_YUV420_SEMI_PLANAR,
            2,
            2,
            5,
            4,
        );
        let mut buffer = vec![0u8; stride * slice_height + stride * (slice_height / 2)];
        for row in 0..slice_height {
            for col in 0..stride {
                buffer[row * stride + col] = u8::try_from(10 + row * 16 + col).unwrap();
            }
        }
        let uv_base = stride * slice_height;
        for row in 0..slice_height / 2 {
            for col in 0..stride {
                buffer[uv_base + row * stride + col] = u8::try_from(100 + row * 20 + col).unwrap();
            }
        }
        (buffer, layout)
    }

    fn layout_stride(value: usize) -> i32 {
        i32::try_from(value).unwrap()
    }

    #[test]
    fn nv12_with_stride_padding_and_crop_converts_to_rgba() {
        let (buffer, layout) = fill_padded_nv12();
        let frame = layout.to_rgba(&buffer).expect("NV12 conversion must succeed");
        assert_eq!((frame.width(), frame.height()), (4, 3));

        let stride = 10usize;
        let slice_height = 8usize;
        let mut packed_y = Vec::new();
        for row in 2..5 {
            for col in 2..6 {
                packed_y.push(u8::try_from(10 + row * 16 + col).unwrap());
            }
        }
        let mut packed_uv = Vec::new();
        let uv_base = stride * slice_height;
        for row in 1..3 {
            let start = uv_base + row * stride + 2;
            packed_uv.extend_from_slice(&buffer[start..start + 4]);
        }
        let mut expected = vec![0u8; 4 * 3 * 4];
        let image = yuv::YuvBiPlanarImage {
            y_plane: &packed_y,
            y_stride: 4,
            uv_plane: &packed_uv,
            uv_stride: 4,
            width: 4,
            height: 3,
        };
        yuv::yuv_nv12_to_rgba(
            &image,
            &mut expected,
            4 * 4,
            yuv::YuvRange::Full,
            yuv::YuvStandardMatrix::Bt709,
            yuv::YuvConversionMode::Balanced,
        )
        .expect("reference conversion must succeed");
        assert_eq!(frame.data(), expected.as_slice());
    }

    #[test]
    fn nv12_with_stride_padding_and_crop_yields_yuv420_planes() {
        let (buffer, layout) = fill_padded_nv12();
        let frame = layout.to_yuv420(&buffer).expect("NV12 YUV420 conversion must succeed");
        assert_eq!((frame.width(), frame.height()), (4, 3));
        assert_eq!(frame.luma_row(0), Some(&[44, 45, 46, 47][..]));
        assert_eq!(frame.luma_row(2), Some(&[76, 77, 78, 79][..]));
        assert_eq!(frame.u_row(0), Some(&[122, 124][..]));
        assert_eq!(frame.v_row(0), Some(&[123, 125][..]));
        assert_eq!(frame.u_row(1), Some(&[142, 144][..]));
        assert_eq!(frame.v_row(1), Some(&[143, 145][..]));
    }

    #[test]
    fn i420_with_stride_padding_and_crop_converts_to_rgba() {
        let width = 8i32;
        let height = 8i32;
        let stride = 12usize;
        let slice_height = 10usize;
        let uv_stride = stride / 2;
        let layout = layout(
            width,
            height,
            layout_stride(stride),
            layout_stride(slice_height),
            COLOR_FORMAT_YUV420_PLANAR,
            2,
            2,
            5,
            5,
        );
        let y_size = stride * slice_height;
        let chroma_size = uv_stride * (slice_height / 2);
        let mut buffer = vec![0u8; y_size + chroma_size * 2];
        for row in 0..slice_height {
            for col in 0..stride {
                buffer[row * stride + col] = u8::try_from(20 + row * 12 + col).unwrap();
            }
        }
        for row in 0..slice_height / 2 {
            for col in 0..uv_stride {
                buffer[y_size + row * uv_stride + col] = u8::try_from(110 + row * 15 + col).unwrap();
                buffer[y_size + chroma_size + row * uv_stride + col] =
                    u8::try_from(160 + row * 15 + col).unwrap();
            }
        }

        let frame = layout.to_rgba(&buffer).expect("I420 conversion must succeed");
        assert_eq!((frame.width(), frame.height()), (4, 4));

        let mut packed_y = Vec::new();
        for row in 2..6 {
            for col in 2..6 {
                packed_y.push(u8::try_from(20 + row * 12 + col).unwrap());
            }
        }
        let mut packed_u = Vec::new();
        let mut packed_v = Vec::new();
        for row in 1..3 {
            for col in 1..3 {
                packed_u.push(u8::try_from(110 + row * 15 + col).unwrap());
                packed_v.push(u8::try_from(160 + row * 15 + col).unwrap());
            }
        }
        let mut expected = vec![0u8; 4 * 4 * 4];
        let image = yuv::YuvPlanarImage {
            y_plane: &packed_y,
            y_stride: 4,
            u_plane: &packed_u,
            u_stride: 2,
            v_plane: &packed_v,
            v_stride: 2,
            width: 4,
            height: 4,
        };
        yuv::yuv420_to_rgba(
            &image,
            &mut expected,
            4 * 4,
            yuv::YuvRange::Full,
            yuv::YuvStandardMatrix::Bt709,
        )
        .expect("reference conversion must succeed");
        assert_eq!(frame.data(), expected.as_slice());
    }

    #[test]
    fn i420_with_stride_padding_and_crop_yields_yuv420_planes() {
        let stride = 12usize;
        let slice_height = 10usize;
        let uv_stride = stride / 2;
        let layout = layout(
            8,
            8,
            layout_stride(stride),
            layout_stride(slice_height),
            COLOR_FORMAT_YUV420_PLANAR,
            2,
            2,
            5,
            5,
        );
        let y_size = stride * slice_height;
        let chroma_size = uv_stride * (slice_height / 2);
        let mut buffer = vec![0u8; y_size + chroma_size * 2];
        for row in 0..slice_height {
            for col in 0..stride {
                buffer[row * stride + col] = u8::try_from(20 + row * 12 + col).unwrap();
            }
        }
        for row in 0..slice_height / 2 {
            for col in 0..uv_stride {
                buffer[y_size + row * uv_stride + col] = u8::try_from(110 + row * 15 + col).unwrap();
                buffer[y_size + chroma_size + row * uv_stride + col] =
                    u8::try_from(160 + row * 15 + col).unwrap();
            }
        }

        let frame = layout.to_yuv420(&buffer).expect("I420 YUV420 conversion must succeed");
        assert_eq!((frame.width(), frame.height()), (4, 4));
        assert_eq!(frame.luma_row(0), Some(&[46, 47, 48, 49][..]));
        assert_eq!(frame.u_row(0), Some(&[126, 127][..]));
        assert_eq!(frame.v_row(0), Some(&[176, 177][..]));
        assert_eq!(frame.v_row(1), Some(&[191, 192][..]));
    }

    #[test]
    fn unsupported_color_format_is_a_fatal_error() {
        let buffer = vec![0u8; 64];
        let layout = layout(4, 4, 4, 4, 2135039824, 0, 0, 3, 3);
        let error = layout.to_rgba(&buffer).expect_err("unsupported format must be rejected");
        assert!(is_fatal_decode_error(&error));
    }
}
