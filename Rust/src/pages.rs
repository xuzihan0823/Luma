//! Return large Rust image allocations to macOS when the last owner drops.
//! Darwin's malloc can keep even a freed, full-length canvas in the footprint.
//! Only the Rust static library uses this allocator. Swift keeps its own heap.
use std::alloc::{GlobalAlloc, Layout, System};
use std::ffi::c_void;
use std::ptr;

// Darwin sys/mman.h. Both supported architectures have pages of at least 4 KiB.
const PROT_READ_WRITE: i32 = 0x01 | 0x02;
const MAP_PRIVATE_ANON: i32 = 0x02 | 0x1000;
const MIN_MAPPING: usize = 1024 * 1024;
unsafe extern "C" {
    fn mmap(addr: *mut c_void, len: usize, prot: i32, flags: i32, fd: i32, off: i64)
    -> *mut c_void;
    fn munmap(addr: *mut c_void, len: usize) -> i32;
}

struct Pages;
#[global_allocator]
static ALLOCATOR: Pages = Pages;

fn mapped(layout: Layout) -> bool {
    layout.size() >= MIN_MAPPING && layout.align() <= 4096
}

// SAFETY: alloc and dealloc always choose the same backend from the layout.
// GlobalAlloc's default realloc allocates, copies and frees using each layout
// independently, including when a growing Vec crosses the threshold.
unsafe impl GlobalAlloc for Pages {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        if !mapped(layout) {
            return unsafe { System.alloc(layout) };
        }
        let p = unsafe {
            mmap(
                ptr::null_mut(),
                layout.size(),
                PROT_READ_WRITE,
                MAP_PRIVATE_ANON,
                -1,
                0,
            )
        };
        if p as isize == -1 {
            ptr::null_mut()
        } else {
            p.cast()
        }
    }

    unsafe fn dealloc(&self, p: *mut u8, layout: Layout) {
        if mapped(layout) {
            unsafe { munmap(p.cast(), layout.size()) };
        } else {
            unsafe { System.dealloc(p, layout) };
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crossing_mapping_threshold_preserves_bytes_in_both_directions() {
        let mut bytes = vec![0x5au8; 4095];
        bytes.resize(MIN_MAPPING + 7, 0xff);
        assert!(bytes[..4095].iter().all(|&b| b == 0x5a));
        assert_eq!(bytes[MIN_MAPPING + 6], 0xff);
        bytes.truncate(4095);
        bytes.shrink_to_fit();
        assert_eq!(bytes, vec![0x5a; 4095]);
        assert!(!mapped(Layout::from_size_align(MIN_MAPPING, 8192).unwrap()));
    }
}
