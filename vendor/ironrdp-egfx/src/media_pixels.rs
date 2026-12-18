//! Pure pixel-layout handling and YUV conversion used by the Android MediaCodec decoder.
//!
//! The plane arithmetic and conversion live here without any Android dependency so the host
//! test suite can exercise stride padding, crop rectangles and every chroma layout reported by
//! `AImage_getPlane*`.

use core::fmt;

use crate::decode::{DecodedFrame, DecoderError, DecoderResult, Yuv420Frame};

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

/// Chroma plane layout reported by `AImage_getPlane*`.
#[cfg_attr(not(any(target_os = "android", test)), expect(dead_code, reason = "used by the Android MediaCodec decoder and host unit tests"))]
pub(crate) enum ChromaLayout<'a> {
    /// Interleaved U/V bytes (`u_pixel_stride == v_pixel_stride == 2`).
    Nv12(&'a [u8]),
    /// Interleaved V/U bytes (`u_pixel_stride == v_pixel_stride == 2`).
    Nv21(&'a [u8]),
    /// Separate U and V planes, possibly with a pixel stride greater than one.
    Planar {
        u: &'a [u8],
        v: &'a [u8],
        u_stride: usize,
        v_stride: usize,
        u_pixel_stride: usize,
        v_pixel_stride: usize,
    },
}

/// Y, U and V planes with their strides and an exclusive crop rectangle.
///
/// `crop_right` and `crop_bottom` are exclusive, matching Android's `AImageCropRect`.
#[cfg_attr(not(any(target_os = "android", test)), expect(dead_code, reason = "used by the Android MediaCodec decoder and host unit tests"))]
pub(crate) struct YuvPlanes<'a> {
    pub(crate) y: &'a [u8],
    pub(crate) y_stride: usize,
    /// Row stride of the interleaved UV/VU plane, used by [`ChromaLayout::Nv12`] and
    /// [`ChromaLayout::Nv21`].
    pub(crate) uv_stride: usize,
    pub(crate) chroma: ChromaLayout<'a>,
    pub(crate) crop_left: usize,
    pub(crate) crop_top: usize,
    pub(crate) crop_right: usize,
    pub(crate) crop_bottom: usize,
}

impl<'a> YuvPlanes<'a> {
    #[cfg_attr(not(any(target_os = "android", test)), expect(dead_code, reason = "used by the Android MediaCodec decoder and host unit tests"))]
    pub(crate) fn to_rgba(&self) -> DecoderResult<DecodedFrame> {
        let geometry = Geometry::from_planes(self)?;
        let (mut rgba, width, height, rgba_stride) = rgba_buffer(&geometry)?;
        let y_stride = u32::try_from(geometry.y_stride)
            .map_err(|_| DecoderError::msg("MediaCodec luma stride exceeds u32"))?;
        let y_plane = plane_start(self.y, &geometry.y)?;
        let y_plane = y_plane
            .get(..plane_span(geometry.y_stride, geometry.out_height, geometry.out_width)?)
            .ok_or_else(|| DecoderError::msg("MediaCodec Y plane is smaller than the picture layout"))?;

        match &self.chroma {
            ChromaLayout::Nv12(uv) => {
                let uv_stride = u32::try_from(self.uv_stride)
                    .map_err(|_| DecoderError::msg("MediaCodec chroma stride exceeds u32"))?;
                let uv_plane = plane_start(uv, &geometry.uv)?;
                let image = yuv::YuvBiPlanarImage {
                    y_plane,
                    y_stride,
                    uv_plane,
                    uv_stride,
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
            }
            ChromaLayout::Nv21(vu) => {
                let uv_stride = u32::try_from(self.uv_stride)
                    .map_err(|_| DecoderError::msg("MediaCodec chroma stride exceeds u32"))?;
                let uv_plane = plane_start(vu, &geometry.uv)?;
                let image = yuv::YuvBiPlanarImage {
                    y_plane,
                    y_stride,
                    uv_plane,
                    uv_stride,
                    width,
                    height,
                };
                yuv::yuv_nv21_to_rgba(
                    &image,
                    &mut rgba,
                    rgba_stride,
                    yuv::YuvRange::Full,
                    yuv::YuvStandardMatrix::Bt709,
                    yuv::YuvConversionMode::Balanced,
                )
                .map_err(|error| DecoderError::new("failed to convert NV21 to RGBA", error))?;
            }
            ChromaLayout::Planar {
                u,
                v,
                u_stride,
                v_stride,
                u_pixel_stride,
                v_pixel_stride,
            } => {
                let u_stride = *u_stride;
                let v_stride = *v_stride;
                let u_pixel_stride = *u_pixel_stride;
                let v_pixel_stride = *v_pixel_stride;
                if u_pixel_stride == 1 && v_pixel_stride == 1 {
                    let u_plane = plane_start(u, &geometry.u)?;
                    let v_plane = plane_start(v, &geometry.v)?;
                    let span = plane_span(u_stride, geometry.chroma_height, geometry.chroma_width)?;
                    let v_span = plane_span(v_stride, geometry.chroma_height, geometry.chroma_width)?;
                    let u_plane = u_plane
                        .get(..span)
                        .ok_or_else(|| DecoderError::msg("MediaCodec U plane is smaller than the crop"))?;
                    let v_plane = v_plane
                        .get(..v_span)
                        .ok_or_else(|| DecoderError::msg("MediaCodec V plane is smaller than the crop"))?;
                    let image = yuv::YuvPlanarImage {
                        y_plane,
                        y_stride,
                        u_plane,
                        u_stride: u32::try_from(u_stride)
                            .map_err(|_| DecoderError::msg("MediaCodec U stride exceeds u32"))?,
                        v_plane,
                        v_stride: u32::try_from(v_stride)
                            .map_err(|_| DecoderError::msg("MediaCodec V stride exceeds u32"))?,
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
                } else {
                    let u_packed = unpack_plane(
                        u,
                        u_stride,
                        &geometry.u,
                        geometry.chroma_width,
                        u_pixel_stride,
                    )?;
                    let v_packed = unpack_plane(
                        v,
                        v_stride,
                        &geometry.v,
                        geometry.chroma_width,
                        v_pixel_stride,
                    )?;
                    let chroma_stride = u32::try_from(geometry.chroma_width)
                        .map_err(|_| DecoderError::msg("MediaCodec chroma width exceeds u32"))?;
                    let image = yuv::YuvPlanarImage {
                        y_plane,
                        y_stride,
                        u_plane: &u_packed,
                        u_stride: chroma_stride,
                        v_plane: &v_packed,
                        v_stride: chroma_stride,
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
                    .map_err(|error| {
                        DecoderError::new("failed to convert planar YUV to RGBA", error)
                    })?;
                }
            }
        }
        Ok(DecodedFrame::new(rgba, width, height))
    }

    #[cfg_attr(not(any(target_os = "android", test)), expect(dead_code, reason = "used by the Android MediaCodec decoder and host unit tests"))]
    pub(crate) fn to_yuv420(&self) -> DecoderResult<Yuv420Frame> {
        let geometry = Geometry::from_planes(self)?;
        let (width, height) = frame_dimensions(&geometry)?;
        let y_plane = plane_start(self.y, &geometry.y)?;
        let luma = copy_rows(y_plane, geometry.y_stride, geometry.out_width, geometry.out_height)?;

        let (u, v) = match &self.chroma {
            ChromaLayout::Nv12(uv) => unpack_interleaved(
                uv,
                self.uv_stride,
                &geometry.uv,
                geometry.chroma_width,
                false,
            )?,
            ChromaLayout::Nv21(vu) => unpack_interleaved(
                vu,
                self.uv_stride,
                &geometry.uv,
                geometry.chroma_width,
                true,
            )?,
            ChromaLayout::Planar {
                u,
                v,
                u_stride,
                v_stride,
                u_pixel_stride,
                v_pixel_stride,
            } => {
                let u = copy_plane(u, *u_stride, &geometry.u, geometry.chroma_width, *u_pixel_stride)?;
                let v = copy_plane(v, *v_stride, &geometry.v, geometry.chroma_width, *v_pixel_stride)?;
                (u, v)
            }
        };
        Yuv420Frame::new(
            width,
            height,
            luma,
            geometry.out_width,
            u,
            v,
            geometry.chroma_width,
        )
    }
}

/// Plane location within a buffer: row start, byte column start and row stride.
#[derive(Debug, Clone, Copy)]
struct PlaneRect {
    row: usize,
    col: usize,
    stride: usize,
    rows: usize,
    cols_bytes: usize,
}

impl PlaneRect {
    fn start(&self) -> DecoderResult<usize> {
        self.row
            .checked_mul(self.stride)
            .and_then(|value| value.checked_add(self.col))
            .ok_or_else(|| DecoderError::msg("MediaCodec plane offset overflows"))
    }

    fn validate(&self, plane: &[u8]) -> DecoderResult<usize> {
        if self.rows == 0 || self.cols_bytes == 0 || self.stride == 0 {
            return Err(DecoderError::msg("MediaCodec plane geometry is empty"));
        }
        let row_end = self
            .col
            .checked_add(self.cols_bytes)
            .ok_or_else(|| DecoderError::msg("MediaCodec plane row overflows"))?;
        if row_end > self.stride {
            return Err(DecoderError::msg("MediaCodec plane stride is too small for the crop"));
        }
        let start = self.start()?;
        let last_row = self
            .row
            .checked_add(self.rows - 1)
            .and_then(|value| value.checked_mul(self.stride))
            .and_then(|value| value.checked_add(self.col))
            .ok_or_else(|| DecoderError::msg("MediaCodec plane end overflows"))?;
        let end = last_row
            .checked_add(self.cols_bytes)
            .ok_or_else(|| DecoderError::msg("MediaCodec plane end overflows"))?;
        if end > plane.len() {
            return Err(DecoderError::msg("MediaCodec plane is smaller than the picture layout"));
        }
        Ok(start)
    }
}

struct Geometry {
    out_width: usize,
    out_height: usize,
    y_stride: usize,
    chroma_width: usize,
    chroma_height: usize,
    y: PlaneRect,
    uv: PlaneRect,
    u: PlaneRect,
    v: PlaneRect,
}

impl Geometry {
    fn from_planes(planes: &YuvPlanes<'_>) -> DecoderResult<Self> {
        if planes.crop_right <= planes.crop_left || planes.crop_bottom <= planes.crop_top {
            return Err(DecoderError::msg("MediaCodec output crop rectangle is empty"));
        }
        let out_width = planes.crop_right - planes.crop_left;
        let out_height = planes.crop_bottom - planes.crop_top;
        let y_stride = planes.y_stride;
        if y_stride == 0 {
            return Err(DecoderError::msg("MediaCodec luma stride is zero"));
        }
        let chroma_x = planes.crop_left / 2;
        let chroma_y = planes.crop_top / 2;
        let chroma_width = out_width.div_ceil(2);
        let chroma_height = out_height.div_ceil(2);

        let y = PlaneRect {
            row: planes.crop_top,
            col: planes.crop_left,
            stride: y_stride,
            rows: out_height,
            cols_bytes: out_width,
        };

        let uv = PlaneRect {
            row: chroma_y,
            col: chroma_x
                .checked_mul(2)
                .ok_or_else(|| DecoderError::msg("MediaCodec chroma offset overflows"))?,
            stride: planes.uv_stride,
            rows: chroma_height,
            cols_bytes: chroma_width
                .checked_mul(2)
                .ok_or_else(|| DecoderError::msg("MediaCodec chroma row overflows"))?,
        };

        let u = match &planes.chroma {
            ChromaLayout::Planar {
                u_stride,
                u_pixel_stride,
                ..
            } => make_planar_rect(
                chroma_y,
                chroma_x,
                *u_stride,
                chroma_height,
                chroma_width,
                *u_pixel_stride,
            )?,
            _ => uv,
        };
        let v = match &planes.chroma {
            ChromaLayout::Planar {
                v_stride,
                v_pixel_stride,
                ..
            } => make_planar_rect(
                chroma_y,
                chroma_x,
                *v_stride,
                chroma_height,
                chroma_width,
                *v_pixel_stride,
            )?,
            _ => uv,
        };

        Ok(Self {
            out_width,
            out_height,
            y_stride,
            chroma_width,
            chroma_height,
            y,
            uv,
            u,
            v,
        })
    }
}

fn make_planar_rect(
    row: usize,
    chroma_x: usize,
    stride: usize,
    rows: usize,
    cols: usize,
    pixel_stride: usize,
) -> DecoderResult<PlaneRect> {
    if pixel_stride == 0 {
        return Err(DecoderError::msg("MediaCodec chroma pixel stride is zero"));
    }
    let col = chroma_x
        .checked_mul(pixel_stride)
        .ok_or_else(|| DecoderError::msg("MediaCodec chroma column overflows"))?;
    let cols_bytes = (cols - 1)
        .checked_mul(pixel_stride)
        .and_then(|value| value.checked_add(1))
        .ok_or_else(|| DecoderError::msg("MediaCodec chroma row overflows"))?;
    Ok(PlaneRect {
        row,
        col,
        stride,
        rows,
        cols_bytes,
    })
}

fn plane_start<'a>(plane: &'a [u8], rect: &PlaneRect) -> DecoderResult<&'a [u8]> {
    let start = rect.validate(plane)?;
    plane
        .get(start..)
        .ok_or_else(|| DecoderError::msg("MediaCodec plane offset is out of bounds"))
}

fn plane_span(stride: usize, rows: usize, row_bytes: usize) -> DecoderResult<usize> {
    if rows == 0 || row_bytes == 0 || stride < row_bytes {
        return Err(DecoderError::msg("MediaCodec plane stride is too small for the crop"));
    }
    stride
        .checked_mul(rows - 1)
        .and_then(|value| value.checked_add(row_bytes))
        .ok_or_else(|| DecoderError::msg("MediaCodec plane size overflows"))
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

fn unpack_plane(
    plane: &[u8],
    stride: usize,
    rect: &PlaneRect,
    cols: usize,
    pixel_stride: usize,
) -> DecoderResult<Vec<u8>> {
    let start = rect.validate(plane)?;
    let total = cols
        .checked_mul(rect.rows)
        .ok_or_else(|| DecoderError::msg("MediaCodec chroma copy size overflows"))?;
    let mut output = Vec::with_capacity(total);
    for row in 0..rect.rows {
        let row_start = start
            .checked_add(
                row.checked_mul(stride)
                    .ok_or_else(|| DecoderError::msg("MediaCodec chroma row overflows"))?,
            )
            .ok_or_else(|| DecoderError::msg("MediaCodec chroma row overflows"))?;
        for col in 0..cols {
            let index = row_start
                .checked_add(
                    col.checked_mul(pixel_stride)
                        .ok_or_else(|| DecoderError::msg("MediaCodec chroma column overflows"))?,
                )
                .ok_or_else(|| DecoderError::msg("MediaCodec chroma column overflows"))?;
            let value = plane
                .get(index)
                .ok_or_else(|| DecoderError::msg("MediaCodec chroma plane is smaller than the crop"))?;
            output.push(*value);
        }
    }
    Ok(output)
}

fn copy_plane(
    plane: &[u8],
    stride: usize,
    rect: &PlaneRect,
    cols: usize,
    pixel_stride: usize,
) -> DecoderResult<Vec<u8>> {
    if pixel_stride == 1 {
        let start = rect.validate(plane)?;
        let slice = plane
            .get(start..)
            .ok_or_else(|| DecoderError::msg("MediaCodec chroma plane offset is out of bounds"))?;
        copy_rows(slice, stride, cols, rect.rows)
    } else {
        unpack_plane(plane, stride, rect, cols, pixel_stride)
    }
}

fn unpack_interleaved(
    plane: &[u8],
    stride: usize,
    rect: &PlaneRect,
    cols: usize,
    swap: bool,
) -> DecoderResult<(Vec<u8>, Vec<u8>)> {
    let start = rect.validate(plane)?;
    let total = cols
        .checked_mul(rect.rows)
        .ok_or_else(|| DecoderError::msg("MediaCodec chroma copy size overflows"))?;
    let mut u = Vec::with_capacity(total);
    let mut v = Vec::with_capacity(total);
    for row in 0..rect.rows {
        let row_start = start
            .checked_add(
                row.checked_mul(stride)
                    .ok_or_else(|| DecoderError::msg("MediaCodec chroma row overflows"))?,
            )
            .ok_or_else(|| DecoderError::msg("MediaCodec chroma row overflows"))?;
        let row_end = row_start
            .checked_add(cols * 2)
            .ok_or_else(|| DecoderError::msg("MediaCodec chroma row overflows"))?;
        let row_bytes = plane
            .get(row_start..row_end)
            .ok_or_else(|| DecoderError::msg("MediaCodec interleaved chroma row is out of bounds"))?;
        for pair in row_bytes.chunks_exact(2) {
            if swap {
                v.push(pair[0]);
                u.push(pair[1]);
            } else {
                u.push(pair[0]);
                v.push(pair[1]);
            }
        }
    }
    Ok((u, v))
}

#[cfg(test)]
mod tests {
    use super::{ChromaLayout, YuvPlanes, fatal_error, is_fatal_decode_error};

    fn nv12_reference(
        y_plane: &[u8],
        uv_plane: &[u8],
        width: u32,
        height: u32,
    ) -> Vec<u8> {
        let mut rgba = vec![0u8; (width * height * 4) as usize];
        let image = yuv::YuvBiPlanarImage {
            y_plane,
            y_stride: width,
            uv_plane,
            uv_stride: width,
            width,
            height,
        };
        yuv::yuv_nv12_to_rgba(
            &image,
            &mut rgba,
            width * 4,
            yuv::YuvRange::Full,
            yuv::YuvStandardMatrix::Bt709,
            yuv::YuvConversionMode::Balanced,
        )
        .expect("reference NV12 conversion must succeed");
        rgba
    }

    fn nv21_reference(
        y_plane: &[u8],
        vu_plane: &[u8],
        width: u32,
        height: u32,
    ) -> Vec<u8> {
        let mut rgba = vec![0u8; (width * height * 4) as usize];
        let image = yuv::YuvBiPlanarImage {
            y_plane,
            y_stride: width,
            uv_plane: vu_plane,
            uv_stride: width,
            width,
            height,
        };
        yuv::yuv_nv21_to_rgba(
            &image,
            &mut rgba,
            width * 4,
            yuv::YuvRange::Full,
            yuv::YuvStandardMatrix::Bt709,
            yuv::YuvConversionMode::Balanced,
        )
        .expect("reference NV21 conversion must succeed");
        rgba
    }

    fn i420_reference(
        y_plane: &[u8],
        u_plane: &[u8],
        v_plane: &[u8],
        width: u32,
        height: u32,
    ) -> Vec<u8> {
        let mut rgba = vec![0u8; (width * height * 4) as usize];
        let chroma_stride = width.div_ceil(2);
        let image = yuv::YuvPlanarImage {
            y_plane,
            y_stride: width,
            u_plane,
            u_stride: chroma_stride,
            v_plane,
            v_stride: chroma_stride,
            width,
            height,
        };
        yuv::yuv420_to_rgba(
            &image,
            &mut rgba,
            width * 4,
            yuv::YuvRange::Full,
            yuv::YuvStandardMatrix::Bt709,
        )
        .expect("reference I420 conversion must succeed");
        rgba
    }

    #[test]
    fn nv12_with_stride_padding_and_exclusive_crop_converts_to_rgba() {
        let stride = 10usize;
        let slice_height = 8usize;
        let mut y = vec![0u8; stride * slice_height];
        for row in 0..slice_height {
            for col in 0..stride {
                y[row * stride + col] = u8::try_from(10 + row * 16 + col).unwrap();
            }
        }
        let mut uv = vec![0u8; stride * (slice_height / 2)];
        for row in 0..slice_height / 2 {
            for col in 0..stride {
                uv[row * stride + col] = u8::try_from(100 + row * 20 + col).unwrap();
            }
        }
        let planes = YuvPlanes {
            y: &y,
            y_stride: stride,
            uv_stride: stride,
            chroma: ChromaLayout::Nv12(&uv),
            crop_left: 2,
            crop_top: 2,
            crop_right: 6,
            crop_bottom: 5,
        };
        let frame = planes.to_rgba().expect("NV12 conversion must succeed");
        assert_eq!((frame.width(), frame.height()), (4, 3));

        let mut packed_y = Vec::new();
        for row in 2..5 {
            for col in 2..6 {
                packed_y.push(y[row * stride + col]);
            }
        }
        let mut packed_uv = Vec::new();
        for row in 1..3 {
            let start = row * stride + 2;
            packed_uv.extend_from_slice(&uv[start..start + 4]);
        }
        assert_eq!(frame.data(), nv12_reference(&packed_y, &packed_uv, 4, 3).as_slice());
    }

    #[test]
    fn nv12_with_stride_padding_and_exclusive_crop_yields_yuv420_planes() {
        let stride = 10usize;
        let slice_height = 8usize;
        let mut y = vec![0u8; stride * slice_height];
        for row in 0..slice_height {
            for col in 0..stride {
                y[row * stride + col] = u8::try_from(10 + row * 16 + col).unwrap();
            }
        }
        let mut uv = vec![0u8; stride * (slice_height / 2)];
        for row in 0..slice_height / 2 {
            for col in 0..stride {
                uv[row * stride + col] = u8::try_from(100 + row * 20 + col).unwrap();
            }
        }
        let planes = YuvPlanes {
            y: &y,
            y_stride: stride,
            uv_stride: stride,
            chroma: ChromaLayout::Nv12(&uv),
            crop_left: 2,
            crop_top: 2,
            crop_right: 6,
            crop_bottom: 5,
        };
        let frame = planes.to_yuv420().expect("NV12 YUV420 conversion must succeed");
        assert_eq!((frame.width(), frame.height()), (4, 3));
        assert_eq!(frame.luma_row(0), Some(&[44, 45, 46, 47][..]));
        assert_eq!(frame.luma_row(2), Some(&[76, 77, 78, 79][..]));
        assert_eq!(frame.u_row(0), Some(&[122, 124][..]));
        assert_eq!(frame.v_row(0), Some(&[123, 125][..]));
        assert_eq!(frame.u_row(1), Some(&[142, 144][..]));
        assert_eq!(frame.v_row(1), Some(&[143, 145][..]));
    }

    #[test]
    fn nv21_with_stride_padding_and_exclusive_crop_converts_to_rgba() {
        let stride = 10usize;
        let slice_height = 8usize;
        let mut y = vec![0u8; stride * slice_height];
        for row in 0..slice_height {
            for col in 0..stride {
                y[row * stride + col] = u8::try_from(15 + row * 9 + col).unwrap();
            }
        }
        let mut vu = vec![0u8; stride * (slice_height / 2)];
        for row in 0..slice_height / 2 {
            for col in 0..stride {
                vu[row * stride + col] = u8::try_from(120 + row * 11 + col).unwrap();
            }
        }
        let planes = YuvPlanes {
            y: &y,
            y_stride: stride,
            uv_stride: stride,
            chroma: ChromaLayout::Nv21(&vu),
            crop_left: 2,
            crop_top: 2,
            crop_right: 6,
            crop_bottom: 5,
        };
        let frame = planes.to_rgba().expect("NV21 conversion must succeed");
        assert_eq!((frame.width(), frame.height()), (4, 3));

        let mut packed_y = Vec::new();
        for row in 2..5 {
            for col in 2..6 {
                packed_y.push(y[row * stride + col]);
            }
        }
        let mut packed_vu = Vec::new();
        for row in 1..3 {
            let start = row * stride + 2;
            packed_vu.extend_from_slice(&vu[start..start + 4]);
        }
        assert_eq!(frame.data(), nv21_reference(&packed_y, &packed_vu, 4, 3).as_slice());

        let planes_frame = planes.to_yuv420().expect("NV21 YUV420 conversion must succeed");
        assert_eq!(planes_frame.luma_row(0), Some(&packed_y[..4]));
        assert_eq!(planes_frame.u_row(0), Some(&[packed_vu[1], packed_vu[3]][..]));
        assert_eq!(planes_frame.v_row(0), Some(&[packed_vu[0], packed_vu[2]][..]));
    }

    #[test]
    fn i420_with_stride_padding_and_exclusive_crop_converts_to_rgba() {
        let stride = 12usize;
        let slice_height = 10usize;
        let uv_stride = stride / 2;
        let mut y = vec![0u8; stride * slice_height];
        for row in 0..slice_height {
            for col in 0..stride {
                y[row * stride + col] = u8::try_from(20 + row * 12 + col).unwrap();
            }
        }
        let mut u = vec![0u8; uv_stride * (slice_height / 2)];
        let mut v = vec![0u8; uv_stride * (slice_height / 2)];
        for row in 0..slice_height / 2 {
            for col in 0..uv_stride {
                u[row * uv_stride + col] = u8::try_from(110 + row * 15 + col).unwrap();
                v[row * uv_stride + col] = u8::try_from(160 + row * 15 + col).unwrap();
            }
        }
        let planes = YuvPlanes {
            y: &y,
            y_stride: stride,
            uv_stride: 0,
            chroma: ChromaLayout::Planar {
                u: &u,
                v: &v,
                u_stride: uv_stride,
                v_stride: uv_stride,
                u_pixel_stride: 1,
                v_pixel_stride: 1,
            },
            crop_left: 2,
            crop_top: 2,
            crop_right: 6,
            crop_bottom: 6,
        };
        let frame = planes.to_rgba().expect("I420 conversion must succeed");
        assert_eq!((frame.width(), frame.height()), (4, 4));

        let mut packed_y = Vec::new();
        for row in 2..6 {
            for col in 2..6 {
                packed_y.push(y[row * stride + col]);
            }
        }
        let mut packed_u = Vec::new();
        let mut packed_v = Vec::new();
        for row in 1..3 {
            for col in 1..3 {
                packed_u.push(u[row * uv_stride + col]);
                packed_v.push(v[row * uv_stride + col]);
            }
        }
        let expected = i420_reference(&packed_y, &packed_u, &packed_v, 4, 4);
        assert_eq!(frame.data(), expected.as_slice());

        let planes_frame = planes.to_yuv420().expect("I420 YUV420 conversion must succeed");
        assert_eq!((planes_frame.width(), planes_frame.height()), (4, 4));
        assert_eq!(planes_frame.luma_row(0), Some(&[46, 47, 48, 49][..]));
        assert_eq!(planes_frame.u_row(0), Some(&[126, 127][..]));
        assert_eq!(planes_frame.v_row(0), Some(&[176, 177][..]));
        assert_eq!(planes_frame.v_row(1), Some(&[191, 192][..]));
    }

    #[test]
    fn planar_with_pixel_stride_two_and_separate_planes_converts_and_yields_yuv420() {
        let y_stride = 12usize;
        let y_height = 10usize;
        let mut y = vec![0u8; y_stride * y_height];
        for row in 0..y_height {
            for col in 0..y_stride {
                y[row * y_stride + col] = u8::try_from(25 + row * 13 + col).unwrap();
            }
        }
        let chroma_stride = 10usize;
        let u_pixel_stride = 2usize;
        let v_pixel_stride = 2usize;
        let mut u = vec![0u8; chroma_stride * 5];
        let mut v = vec![0u8; chroma_stride * 5];
        for row in 0..5 {
            for col in 0..chroma_stride {
                u[row * chroma_stride + col] = u8::try_from(40 + row * 7 + col).unwrap();
                v[row * chroma_stride + col] = u8::try_from(90 + row * 9 + col).unwrap();
            }
        }
        let planes = YuvPlanes {
            y: &y,
            y_stride,
            uv_stride: 0,
            chroma: ChromaLayout::Planar {
                u: &u,
                v: &v,
                u_stride: chroma_stride,
                v_stride: chroma_stride,
                u_pixel_stride,
                v_pixel_stride,
            },
            crop_left: 2,
            crop_top: 2,
            crop_right: 6,
            crop_bottom: 6,
        };
        let frame = planes.to_rgba().expect("strided planar conversion must succeed");
        assert_eq!((frame.width(), frame.height()), (4, 4));

        let mut packed_y = Vec::new();
        for row in 2..6 {
            for col in 2..6 {
                packed_y.push(y[row * y_stride + col]);
            }
        }
        let mut packed_u = Vec::new();
        let mut packed_v = Vec::new();
        for row in 1..3 {
            for col in 1..3 {
                packed_u.push(u[row * chroma_stride + col * u_pixel_stride]);
                packed_v.push(v[row * chroma_stride + col * v_pixel_stride]);
            }
        }
        let expected = i420_reference(&packed_y, &packed_u, &packed_v, 4, 4);
        assert_eq!(frame.data(), expected.as_slice());

        let planes_frame = planes
            .to_yuv420()
            .expect("strided planar YUV420 conversion must succeed");
        assert_eq!((planes_frame.width(), planes_frame.height()), (4, 4));
        assert_eq!(planes_frame.luma_row(0), Some(&packed_y[..4]));
        assert_eq!(planes_frame.u_row(0), Some(&packed_u[..2]));
        assert_eq!(planes_frame.v_row(1), Some(&packed_v[2..4]));
    }

    #[test]
    fn fatal_error_is_recognized() {
        let error = fatal_error("boom");
        assert!(is_fatal_decode_error(&error));
    }
}
