//! C boundary for a serially owned macOS long capture. Input is borrowed for
//! one push. Final image storage remain valid for the handle's lifetime.
#[cfg(target_os = "macos")]
mod pages;
mod png;
mod preview;
mod thumbnail;
use shot_image::{Image, buffer};
use shot_stitch::{Axis, Checkpoint, Config, Edge, Status, Stitcher};
use std::panic::{AssertUnwindSafe, catch_unwind};

pub struct Session {
    stitcher: Stitcher,
    preview: preview::Preview,
    width: usize,
    height: usize,
    generation: u64,
    undo: Option<(u64, Checkpoint)>,
    finished: Option<Vec<u32>>,
    horizontal: bool,
}

#[repr(C)]
#[derive(Default)]
pub struct Step {
    width: i32,
    height: i32,
    position: i32,
    added: i32,
    prepended: bool,
    changed: bool,
    rejected: bool,
    limit: bool,
}

impl Session {
    fn new(w: i32, h: i32, limit: i32, horizontal: bool) -> Option<Self> {
        buffer::pixel_count(w, h).ok()?;
        let length = if horizontal { w } else { h };
        if length > limit || length < 16 || w.min(h) < 2 {
            return None;
        }
        let config = Config {
            min_overlap: (length / 2).min(100),
            ..Config::default()
        };
        let mut stitcher = Stitcher::new(config).ok()?;
        if horizontal {
            stitcher.set_axis(Axis::Horizontal).ok()?;
        }
        stitcher.set_length_limit(limit as usize);
        Some(Self {
            stitcher,
            preview: preview::Preview::default(),
            width: w as usize,
            height: h as usize,
            generation: 0,
            undo: None,
            finished: None,
            horizontal,
        })
    }

    fn select(&mut self, generation: u64) -> bool {
        if generation == self.generation {
            return true;
        }
        if self.undo.as_ref().is_some_and(|(id, _)| *id == generation) {
            let (_, checkpoint) = self.undo.take().unwrap();
            self.stitcher.rollback(checkpoint);
            self.preview = preview::Preview::default();
            self.generation = generation;
            return true;
        }
        false
    }

    fn push(
        &mut self,
        base: u64,
        next: u64,
        bytes: &[u8],
        stride: usize,
        bgra: bool,
    ) -> Option<Step> {
        let row_bytes = self.width * 4;
        if self.finished.is_some()
            || stride < row_bytes
            || stride.checked_mul(self.height)? > bytes.len()
            || next <= self.generation
            || !self.select(base)
        {
            return None;
        }
        let mut pixels = buffer::allocate(self.width * self.height).ok()?;
        for (row, src) in pixels
            .chunks_exact_mut(self.width)
            .zip(bytes.chunks_exact(stride))
        {
            // ScreenCaptureKit supplies BGRA in little-endian ARGB order.
            // Copy it directly into the engine's owned frame, skipping a Swift redraw.
            for (pixel, bytes) in row.iter_mut().zip(src.chunks_exact(4)) {
                *pixel = if bgra {
                    u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]])
                } else {
                    u32::from_be_bytes([bytes[3], bytes[0], bytes[1], bytes[2]])
                };
            }
        }
        let frame = Image::from_pixels(self.width as i32, self.height as i32, pixels).ok()?;
        let old_revision = self.stitcher.revision();
        let safe = self.stitcher.reusable_lengths(if self.horizontal {
            self.width
        } else {
            self.height
        });
        self.undo = None;
        self.undo = Some((base, self.stitcher.checkpoint()));
        self.generation = next;
        let result = self.stitcher.push(frame);
        if self.stitcher.limit_hit() {
            self.select(base);
            return Some(Step {
                limit: true,
                ..Step::default()
            });
        }
        let result = result.ok()?;
        let (width, height) = self.stitcher.dimensions();
        if self.stitcher.revision() != old_revision {
            self.preview.changed(result.edge, safe);
        }
        Some(Step {
            width,
            height,
            position: result.position,
            added: result.added,
            prepended: result.edge == Edge::Start,
            changed: self.stitcher.revision() != old_revision,
            rejected: result.status == Status::NoMatch,
            limit: false,
        })
    }

    fn finish_storage(
        &mut self,
        generation: u64,
        w: i32,
        h: i32,
        horizontal: bool,
    ) -> Option<*const u8> {
        let count = buffer::pixel_count(w, h).ok()?;
        if horizontal != self.horizontal
            || (if horizontal { h } else { w }) as usize
                != (if horizontal { self.height } else { self.width })
            || !self.select(generation)
        {
            return None;
        }
        if self.finished.is_none() {
            if self.stitcher.dimensions() != (w, h) {
                return None;
            }
            self.undo = None;
            self.finished = Some(self.stitcher.take_storage_rgba()?);
        }
        let pixels = self.finished.as_ref()?;
        (pixels.len() == count).then(|| pixels.as_ptr().cast())
    }

    fn finish_vertical(&mut self, generation: u64, w: i32, h: i32) -> Option<*const u8> {
        self.finish_storage(generation, w, h, false)
    }

    fn render(&mut self, generation: u64, rgba: &mut [u8], w: i32, h: i32) -> Option<()> {
        if !self.select(generation) || buffer::pixel_count(w, h).ok()?.checked_mul(4)? != rgba.len()
        {
            return None;
        }
        let view = self.stitcher.image_view()?;
        if w > view.width() || h > view.height() {
            return None;
        }
        // Read the resolved view directly, including restored edge pixels. No full
        // canvas allocation for thumbnails, no second full-size copy for export.
        let scale = |i: i32, from: i32, to: i32| {
            (i64::from(i) * i64::from(to - 1) / i64::from((from - 1).max(1))) as i32
        };
        let xs: Vec<_> = (0..w).map(|x| scale(x, w, view.width())).collect();
        for (y, row) in rgba.chunks_exact_mut(w as usize * 4).enumerate() {
            let sy = scale(y as i32, h, view.height());
            for (&sx, pixel) in xs.iter().zip(row.chunks_exact_mut(4)) {
                let [a, r, g, b] = view.pixel(sx, sy).to_be_bytes();
                pixel.copy_from_slice(&[r, g, b, a]);
            }
        }
        Some(())
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn luma_stitch_create(w: i32, h: i32, limit: i32, horizontal: bool) -> *mut Session {
    catch_unwind(|| Session::new(w, h, limit, horizontal))
        .ok()
        .flatten()
        .map_or(std::ptr::null_mut(), |s| Box::into_raw(Box::new(s)))
}

/// # Safety
/// The handle is null or uniquely owned, live, and no longer in use.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn luma_stitch_destroy(session: *mut Session) {
    if !session.is_null() {
        unsafe { drop(Box::from_raw(session)) };
    }
}

/// # Safety
/// Exclusive live session and output, nonoverlapping readable input of len bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn luma_stitch_push(
    session: *mut Session,
    base: u64,
    next: u64,
    input: *const u8,
    len: usize,
    stride: usize,
    bgra: bool,
    result: *mut Step,
) -> bool {
    if session.is_null() || input.is_null() || result.is_null() || len > isize::MAX as usize {
        return false;
    }
    catch_unwind(AssertUnwindSafe(|| {
        let bytes = unsafe { std::slice::from_raw_parts(input, len) };
        let step = unsafe { &mut *session }.push(base, next, bytes, stride, bgra)?;
        unsafe { result.write(step) };
        Some(())
    }))
    .ok()
    .flatten()
    .is_some()
}

/// # Safety
/// Exclusive live session. The returned RGBA buffer is immutable until destroy.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn luma_stitch_finish_vertical(
    session: *mut Session,
    generation: u64,
    w: i32,
    h: i32,
) -> *const u8 {
    catch_unwind(AssertUnwindSafe(|| {
        unsafe { session.as_mut() }?.finish_vertical(generation, w, h)
    }))
    .ok()
    .flatten()
    .unwrap_or(std::ptr::null())
}

/// # Safety
/// As for vertical finish, but immutable pixels are stored by column.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn luma_stitch_finish_horizontal(
    session: *mut Session,
    generation: u64,
    w: i32,
    h: i32,
) -> *const u8 {
    catch_unwind(AssertUnwindSafe(|| {
        unsafe { session.as_mut() }?.finish_storage(generation, w, h, true)
    }))
    .ok()
    .flatten()
    .unwrap_or(std::ptr::null())
}

/// # Safety
/// The input and output must be disjoint, valid for their given byte lengths.
/// Only read the rows needed by the encoder. Small tiles keep both axes local.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn luma_transpose_rows(
    input: *const u8,
    len: usize,
    height: usize,
    top: usize,
    output: *mut u8,
    capacity: usize,
) -> bool {
    if input.is_null()
        || output.is_null()
        || len == 0
        || capacity == 0
        || len > isize::MAX as usize
        || capacity > len
        || height == 0
        || !len.is_multiple_of(4)
        || !(len / 4).is_multiple_of(height)
    {
        return false;
    }
    let width = len / 4 / height;
    let rows = capacity / (width * 4);
    if rows * width * 4 != capacity || top > height - rows {
        return false;
    }
    let src = unsafe { std::slice::from_raw_parts(input.cast::<[u8; 4]>(), len / 4) };
    let dst = unsafe { std::slice::from_raw_parts_mut(output.cast::<[u8; 4]>(), capacity / 4) };
    for y in (0..rows).step_by(32) {
        let n = (rows - y).min(32);
        for x in (0..width).step_by(64) {
            for col in x..(x + 64).min(width) {
                let start = col * height + top + y;
                for (dy, pixel) in src[start..start + n].iter().enumerate() {
                    dst[(y + dy) * width + col] = *pixel;
                }
            }
        }
    }
    true
}

/// # Safety
/// Exclusive live session and nonoverlapping writable output of len bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn luma_stitch_render(
    session: *mut Session,
    generation: u64,
    rgba: *mut u8,
    len: usize,
    w: i32,
    h: i32,
) -> bool {
    if session.is_null() || rgba.is_null() || len > isize::MAX as usize {
        return false;
    }
    catch_unwind(AssertUnwindSafe(|| {
        let output = unsafe { std::slice::from_raw_parts_mut(rgba, len) };
        unsafe { &mut *session }.render(generation, output, w, h)
    }))
    .ok()
    .flatten()
    .is_some()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn frame(start: u32) -> Vec<u8> {
        (start..start + 320)
            .flat_map(|y| {
                (0u32..128).flat_map(move |x| {
                    let hash =
                        y.wrapping_mul(2654435761).rotate_left(7) ^ x.wrapping_mul(2246822519);
                    [hash as u8, (hash >> 8) as u8, (hash >> 16) as u8, 255]
                })
            })
            .collect()
    }

    #[test]
    fn both_edges_can_be_rolled_back_and_retried() {
        let mut s = Session::new(128, 320, 440, false).unwrap();
        s.push(0, 1, &frame(100), 512, false).unwrap();
        for (i, start) in [160, 40, 140, 60].into_iter().enumerate() {
            let next = i as u64 + 2;
            let result = s.push(1, next, &frame(start), 512, false).unwrap();
            assert_eq!(result.height, 320 + (100 - start as i32).abs());
            let mut out = vec![0; 320 * 512];
            s.render(1, &mut out, 128, 320).unwrap();
            assert!(out == frame(100));
            assert!(!s.select(next));
        }
        let step = s.push(1, 6, &frame(60), 512, false).unwrap();
        assert_eq!(step.height, 360);
        let rejected = s.push(6, 7, &frame(200), 512, false).unwrap();
        assert!(rejected.limit);
        let mut out = vec![0; 360 * 512];
        s.render(6, &mut out, 128, 360).unwrap();
        assert!(
            out == frame(60)[..]
                .iter()
                .chain(&frame(100)[280 * 512..])
                .copied()
                .collect::<Vec<_>>()
        );
    }

    #[test]
    fn malformed_buffers_and_stale_generations_are_rejected() {
        let mut s = Session::new(128, 320, 600, false).unwrap();
        let src = frame(0);
        assert!(s.push(0, 1, &src, usize::MAX, false).is_none());
        assert!(s.push(0, 1, &src[..src.len() - 1], 512, false).is_none());
        assert!(s.push(0, 1, &src, 511, false).is_none());
        s.push(0, 1, &src, 512, false).unwrap();
        s.push(1, 2, &frame(40), 512, false).unwrap();
        assert!(s.push(0, 3, &src, 512, false).is_none());
        assert!(s.render(2, &mut [0; 4], 2, 1).is_none());
        assert!(s.render(2, &mut [0; 4], i32::MAX, 1).is_none());
    }

    #[test]
    fn finished_vertical_buffer_matches_render_and_survives_retries() {
        let mut s = Session::new(128, 320, 640, false).unwrap();
        s.push(0, 1, &frame(100), 512, false).unwrap();
        s.push(1, 2, &frame(40), 512, false).unwrap();
        let mut expected = vec![0; 380 * 512];
        s.render(2, &mut expected, 128, 380).unwrap();
        s.push(2, 3, &frame(150), 512, false).unwrap();
        assert!(s.finish_vertical(3, 128, 999).is_none());
        let ptr = s.finish_vertical(2, 128, 380).unwrap();
        assert!(s.finish_vertical(3, 128, 380).is_none());
        assert!(s.finish_vertical(2, 128, 379).is_none());
        assert!(s.push(2, 4, &frame(100), 512, false).is_none());
        assert_eq!(s.finish_vertical(2, 128, 380), Some(ptr));
        assert!(unsafe { std::slice::from_raw_parts(ptr, expected.len()) } == expected);
    }

    #[test]
    fn padded_bgra_preserves_channels_and_alpha() {
        let mut s = Session::new(32, 32, 128, false).unwrap();
        let row = [[11, 22, 33, 128].repeat(32), vec![99; 16]].concat();
        s.push(0, 1, &row.repeat(32), row.len(), true).unwrap();
        let ptr = s.finish_vertical(1, 32, 32).unwrap();
        assert!(
            unsafe { std::slice::from_raw_parts(ptr, 32 * 32 * 4) }
                == [33, 22, 11, 128].repeat(32 * 32)
        );
    }

    #[test]
    fn horizontal_strips_match_resolved_view_after_rollback() {
        let mut session = Session::new(128, 320, 640, true).unwrap();
        session.push(0, 1, &frame(40), 512, false).unwrap();
        let mut expected = vec![0; 320 * 512];
        session.render(1, &mut expected, 128, 320).unwrap();
        session.push(1, 2, &frame(42), 512, false).unwrap();
        assert!(session.finish_vertical(2, 128, 320).is_none());
        let ptr = session.finish_storage(1, 128, 320, true).unwrap();
        let mut out = vec![0; expected.len()];
        for (i, strip) in out.chunks_mut(51 * 512).enumerate() {
            assert!(unsafe {
                luma_transpose_rows(
                    ptr,
                    expected.len(),
                    320,
                    51 * i,
                    strip.as_mut_ptr(),
                    strip.len(),
                )
            });
        }
        assert_eq!(expected, out);
        assert!(!unsafe {
            luma_transpose_rows(ptr, expected.len(), 320, 1, out.as_mut_ptr(), out.len())
        });
        assert!(!unsafe {
            luma_transpose_rows(ptr, expected.len(), 320, 0, out.as_mut_ptr(), out.len() - 1)
        });
        assert_eq!(session.finish_storage(1, 128, 320, true), Some(ptr));
    }

    #[test]
    fn periodic_lists_never_add_an_arbitrary_shift() {
        for offset in [29, 43, 67, 83, 115] {
            let mut s = Session::new(128, 320, 640, false).unwrap();
            let repeat = |y| {
                frame(0)
                    .chunks_exact(512)
                    .take(48)
                    .cycle()
                    .skip(y)
                    .take(320)
                    .flatten()
                    .copied()
                    .collect::<Vec<_>>()
            };
            s.push(0, 1, &repeat(0), 512, false).unwrap();
            let result = s.push(1, 2, &repeat(offset), 512, false).unwrap();
            assert_eq!(result.height, 320, "shift {offset}");
            assert!(result.rejected);
        }
    }
}
