//! Stream the synthetic scroll cases into the Swift app processor, without
//! saving captures. Each header is little-endian u32s followed by RGBA frames
//! and the expected interior pixels (transparent pixels are excluded).
#[allow(clippy::manual_is_multiple_of)] // Preserve the vendored fixture verbatim.
#[path = "../vendor/shot-stitch/tests/common/mod.rs"]
mod common;
use common::{Screen, page_row, shot, smooth};
use std::io::{self, Write};

fn rgba(argb: &u32) -> [u8; 4] {
    argb.rotate_left(8).to_be_bytes()
}

fn main() -> io::Result<()> {
    let mut output = io::BufWriter::new(io::stdout().lock());
    let plain = Screen {
        dock: None,
        tooltip: None,
        ..Screen::region()
    };
    let cases = [
        (Screen { top: 0, ..plain }, 3000, 250),
        (Screen::region(), 3000, 250),
        (Screen::busy(), 3000, 250),
        (Screen::busy(), 3000, 600),
        (Screen::messenger(), 3000, 250),
        (Screen::chat_app(), 4000, 300),
        (Screen::monitor(), 4000, 300),
        (
            Screen {
                video: Some((150, 1100, 700, 320)),
                ..plain
            },
            3000,
            250,
        ),
        (
            Screen {
                button: None,
                ..Screen::busy()
            },
            3000,
            250,
        ),
        (
            Screen {
                glass: None,
                ..Screen::busy()
            },
            3000,
            250,
        ),
        (plain, 3000, 250),
    ];
    for (id, (screen, end, burst)) in cases.into_iter().enumerate() {
        let positions = smooth(end, burst);
        let page = screen.page_columns();
        for value in [
            id,
            screen.width,
            screen.height,
            positions.len(),
            page.start,
            page.len(),
            end as usize,
        ] {
            output.write_all(&(value as u32).to_le_bytes())?;
        }
        for (index, pos) in positions.into_iter().enumerate() {
            let frame = shot(screen, pos, index as u32);
            let data: Vec<_> = frame.pixels().iter().flat_map(rgba).collect();
            output.write_all(&data)?;
        }
        for y in screen.height as i32..end {
            let py = y - screen.top as i32;
            let mut row = page_row(py, page.len());
            for (x, pixel) in row.iter_mut().enumerate() {
                if screen.plays(py, x) {
                    *pixel = 0;
                }
            }
            let data: Vec<_> = row.iter().flat_map(rgba).collect();
            output.write_all(&data)?;
        }
    }
    output.flush()
}
