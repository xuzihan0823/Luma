//! Final 2:1 area filter for history icons. ImageIO decodes into a bounded
//! intermediate; averaging premultiplied pixels keeps transparent edges clean.
fn halve(bytes: &mut [u8], width: usize, height: usize) -> bool {
    if !(2..=2048).contains(&width)
        || !(2..=2048).contains(&height)
        || bytes.len() != width * height * 4
    {
        return false;
    }
    let stride = width * 4;
    let mut output = 0;
    for y in (0..height).step_by(2) {
        let row = y * stride;
        let next = (y + 1).min(height - 1) * stride;
        for x in (0..width).step_by(2) {
            let left = x * 4;
            let right = (x + 1).min(width - 1) * 4;
            for c in 0..4 {
                let sum = u16::from(bytes[row + left + c])
                    + u16::from(bytes[row + right + c])
                    + u16::from(bytes[next + left + c])
                    + u16::from(bytes[next + right + c]);
                bytes[output] = ((sum + 2) / 4) as u8;
                output += 1;
            }
        }
    }
    true
}

/// # Safety
/// `pixels` must uniquely borrow `length` writable bytes for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn luma_thumbnail_halve(
    pixels: *mut u8,
    length: usize,
    width: usize,
    height: usize,
) -> bool {
    if pixels.is_null() || length > 2048 * 2048 * 4 {
        return false;
    }
    let bytes = unsafe { std::slice::from_raw_parts_mut(pixels, length) };
    halve(bytes, width, height)
}

#[cfg(test)]
mod tests {
    use super::halve;

    #[test]
    fn averages_rgba_and_keeps_last_row_and_column() {
        let mut pixels = [0, 40, 80, 120, 160, 200, 220, 230, 240]
            .map(|n| [n, 0, n / 2, 255])
            .concat();
        assert!(halve(&mut pixels, 3, 3));
        assert_eq!(
            &pixels[..16],
            &[
                80, 0, 40, 255, 140, 0, 70, 255, 225, 0, 113, 255, 240, 0, 120, 255
            ]
        );
    }

    #[test]
    fn rejects_malformed_buffers_before_writing() {
        let mut pixels = [7; 16];
        assert!(!halve(&mut pixels, usize::MAX, 2));
        assert!(!halve(&mut pixels, 2, 3));
        assert!(!halve(&mut pixels, 0, 4));
        assert_eq!(pixels, [7; 16]);
    }
}
