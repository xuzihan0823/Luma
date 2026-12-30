//! Reuse a stable sampling grid from the opposite end of the growing canvas.
//! Only the UI owns the previous RGBA buffer. A session keeps its geometry.
use super::Session;
use shot_stitch::Edge;
use std::panic::{AssertUnwindSafe, catch_unwind};

#[derive(Default)]
pub(super) struct Preview {
    cross: usize,
    length: usize,
    valid: usize, // source pixels, measured from the stationary end
    reverse: bool,
}

impl Preview {
    pub fn changed(&mut self, edge: Edge, safe: [usize; 2]) {
        let reverse = edge == Edge::Start;
        if edge == Edge::None || self.reverse != reverse {
            self.valid = 0;
        }
        self.reverse = reverse;
        self.valid = self.valid.min(safe[usize::from(reverse)]);
    }
}

impl Session {
    fn preview(
        &mut self,
        generation: u64,
        dst: &mut [u8],
        w: usize,
        h: usize,
        old: &[u8],
    ) -> Option<usize> {
        if w.checked_mul(h)?.checked_mul(4)? != dst.len()
            || w == 0
            || h == 0
            || !self.select(generation)
        {
            return None;
        }
        let view = self.stitcher.image_view()?;
        let (cross, length, source, total) = if self.horizontal {
            (h, w, view.height() as usize, view.width() as usize)
        } else {
            (w, h, view.width() as usize, view.height() as usize)
        };
        if cross > source || length > total || cross > 380 || length > 8192 {
            return None;
        }

        let prev = &self.preview;
        let reverse = prev.reverse;
        // At the long-edge cap both axes can rescale. Recompute that preview.
        let stable =
            length < 8192 && cross == source.min(380) && (length - 1) * source < total * cross;
        let keep = if stable && cross == prev.cross && old.len() == prev.length * cross * 4 {
            // The last sample is pinned to the true endpoint, off the fixed grid.
            (prev.valid * cross / source)
                .min(prev.length.saturating_sub(1))
                .min(length - 1)
        } else {
            0
        };
        let start = if reverse { length - keep } else { 0 };
        let old_start = if reverse { prev.length - keep } else { 0 };
        if keep > 0 {
            let rows = if self.horizontal { cross } else { 1 };
            let stride = cross * 4 / rows;
            for i in 0..rows {
                let a = (i * length + start) * stride;
                let b = (i * prev.length + old_start) * stride;
                dst[a..a + keep * stride].copy_from_slice(&old[b..b + keep * stride]);
            }
        }
        let columns: Vec<_> = (0..cross)
            .map(|i| (i * (source - 1) / (cross - 1).max(1)) as i32)
            .collect();
        for i in keep..length {
            let sampled = if i == length - 1 && length > 1 {
                total - 1
            } else if stable {
                i * source / cross
            } else {
                i * (total - 1) / (length - 1).max(1)
            };
            let (row, sy) = if reverse {
                (length - 1 - i, total - 1 - sampled)
            } else {
                (i, sampled)
            };
            for (j, &sx) in columns.iter().enumerate() {
                let (pos, pixel) = if self.horizontal {
                    (j * length + row, view.pixel(sy as i32, sx))
                } else {
                    (row * cross + j, view.pixel(sx, sy as i32))
                };
                dst[pos * 4..pos * 4 + 4].copy_from_slice(&pixel.rotate_left(8).to_be_bytes());
            }
        }
        self.preview = Preview {
            cross,
            length,
            valid: if stable { total } else { 0 },
            reverse,
        };
        Some(keep)
    }
}

/// # Safety
/// The previous preview (if any) is the most recent successful output of this
/// session. Its bytes, the destination and the live session must not overlap.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn luma_stitch_preview(
    session: *mut Session,
    generation: u64,
    rgba: *mut u8,
    len: usize,
    width: usize,
    height: usize,
    previous: *const u8,
    previous_len: usize,
) -> bool {
    if session.is_null()
        || rgba.is_null()
        || len > isize::MAX as usize
        || previous_len > isize::MAX as usize
        || (previous.is_null() && previous_len != 0)
    {
        return false;
    }
    catch_unwind(AssertUnwindSafe(|| {
        let old = if previous_len == 0 {
            &[]
        } else {
            unsafe { std::slice::from_raw_parts(previous, previous_len) }
        };
        let dst = unsafe { std::slice::from_raw_parts_mut(rgba, len) };
        unsafe { &mut *session }.preview(generation, dst, width, height, old)
    }))
    .ok()
    .flatten()
    .is_some()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reuse_matches_fresh_render_in_both_directions_and_after_rollback() {
        for horizontal in [false, true] {
            let (w, h) = if horizontal { (320, 461) } else { (461, 320) };
            let mut s = Session::new(w, h, 5000, horizontal).unwrap();
            let mut old = Vec::new();
            let mut reused = [0, 0];
            let mut base = 0;
            for i in 0..46 {
                let offset = if i <= 14 {
                    1600 + i * 60
                } else {
                    1600 + (28 - i) * 60
                };
                let mut frame = Vec::new();
                for y in 0..h {
                    for x in 0..w {
                        let (row, col) = if horizontal { (x, y) } else { (y, x) };
                        let hash = ((row + offset) as u32)
                            .wrapping_mul(2654435761)
                            .rotate_left(7)
                            ^ (col as u32).wrapping_mul(2246822519);
                        frame.extend_from_slice(&[
                            hash as u8,
                            (hash >> 8) as u8,
                            (hash >> 16) as u8,
                            255,
                        ]);
                    }
                }
                let generation = i as u64 + 1;
                let step = s
                    .push(base, generation, &frame, w as usize * 4, false)
                    .unwrap();
                if i != 10 {
                    base = generation;
                }
                if i % 4 == 1 {
                    continue;
                }
                let pw = (step.width as usize * 380 + 230) / 461;
                let ph = (step.height as usize * 380 + 230) / 461;
                let mut actual = vec![0; pw * ph * 4];
                let mut reference = actual.clone();
                let kept = s.preview(generation, &mut actual, pw, ph, &old).unwrap();
                reused[usize::from(step.prepended)] += kept;
                s.preview(generation, &mut reference, pw, ph, &[]).unwrap();
                assert!(actual == reference, "frame {i}");
                old = actual;
            }
            assert!(reused[0] > 0 && reused[1] > 0);
        }
    }
}
