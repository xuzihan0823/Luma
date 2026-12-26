//! Convert Core Graphics premultiplied sRGB to straight RGBA, applying PNG's
//! Sub filter across the entire row (including render tile boundaries).
fn rows(input: &[u8], output: &mut [u8], width: usize) -> bool {
    let Some(stride) = width.checked_mul(4) else {
        return false;
    };
    if stride == 0
        || input.is_empty()
        || !input.len().is_multiple_of(stride)
        || input.len().checked_add(input.len() / stride) != Some(output.len())
    {
        return false;
    }
    for (src, row) in input
        .chunks_exact(stride)
        .zip(output.chunks_exact_mut(stride + 1))
    {
        row[0] = 1;
        let mut left = [0u8; 4];
        for (rgba, dst) in src.chunks_exact(4).zip(row[1..].chunks_exact_mut(4)) {
            let mut pixel = [rgba[0], rgba[1], rgba[2], rgba[3]];
            let alpha = u32::from(pixel[3]);
            if alpha == 0 {
                pixel = [0; 4];
            } else if alpha < 255 {
                for c in &mut pixel[..3] {
                    *c = ((u32::from(*c) * 255 + alpha / 2) / alpha).min(255) as u8;
                }
            }
            for i in 0..4 {
                dst[i] = pixel[i].wrapping_sub(left[i]);
            }
            left = pixel;
        }
    }
    true
}

/// # Safety
/// Borrow two nonoverlapping byte buffers of the stated sizes for this call.
/// Output is initialized and exclusively writable. Neither pointer escapes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn luma_png_rows(
    input: *const u8,
    length: usize,
    output: *mut u8,
    capacity: usize,
    width: usize,
) -> bool {
    if input.is_null()
        || output.is_null()
        || length > isize::MAX as usize
        || capacity > isize::MAX as usize
    {
        return false;
    }
    unsafe {
        rows(
            std::slice::from_raw_parts(input, length),
            std::slice::from_raw_parts_mut(output, capacity),
            width,
        )
    }
}

#[cfg(test)]
mod tests {
    use super::rows;

    #[test]
    fn straight_alpha_and_row_boundaries() {
        let src = [64, 128, 0, 128, 0, 0, 0, 0, 1, 2, 3, 255, 1, 1, 3, 255];
        let mut encoded = [0; 18];
        assert!(rows(&src, &mut encoded, 2));
        assert_eq!(
            encoded,
            [
                1, 128, 255, 0, 128, 128, 1, 0, 128, 1, 1, 2, 3, 255, 0, 255, 0, 0
            ]
        );
    }

    #[test]
    fn rejects_partial_rows_and_invalid_sizes() {
        for width in [0, 3, usize::MAX] {
            assert!(!rows(&[0; 16], &mut [0; 18], width));
        }
        assert!(!rows(&[0; 16], &mut [0; 17], 2));
    }
}
