//! Tests of the ext4 reader over real images made by `mke2fs` (see the module doc of
//! `ext4.rs` for how) and over copies of them that a test damages on purpose.

use std::io::Read;
use std::sync::OnceLock;

use flate2::read::GzDecoder;
use js_testkit::dir::TestDir;

use super::*;

impl Source for [u8] {
    fn read_into(&self, offset: u64, buf: &mut [u8]) -> io::Result<()> {
        let end = usize::try_from(offset)
            .ok()
            .and_then(|at| Some((at, at.checked_add(buf.len())?)))
            .filter(|(_, end)| *end <= self.len());
        match end {
            Some((at, end)) => {
                buf.copy_from_slice(&self[at..end]);
                Ok(())
            }
            None => Err(io::ErrorKind::UnexpectedEof.into()),
        }
    }
}

fn gunzip(compressed: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    GzDecoder::new(compressed).read_to_end(&mut out).unwrap();
    out
}

/// The extent-mapped image, unmodified.
fn image() -> Vec<u8> {
    static IMAGE: OnceLock<Vec<u8>> = OnceLock::new();
    IMAGE
        .get_or_init(|| gunzip(include_bytes!("../tests/fixtures/ext4/ext4.img.gz")))
        .clone()
}

/// The block-mapped image, unmodified.
fn blockmap() -> Vec<u8> {
    static IMAGE: OnceLock<Vec<u8>> = OnceLock::new();
    IMAGE
        .get_or_init(|| gunzip(include_bytes!("../tests/fixtures/ext4/blockmap.img.gz")))
        .clone()
}

fn tail(img: &[u8], name: &str, n: usize) -> Result<(Vec<u8>, bool), Ext4Error> {
    tail_in(img, img.len() as u64, name, n)
}

fn fs(img: &[u8]) -> Fs<'_, [u8]> {
    Fs::open(img, img.len() as u64).unwrap()
}

/// The inode number of `name` in the root directory.
fn ino_of(img: &[u8], name: &str) -> u32 {
    let fs = fs(img);
    let root = fs.inode(ROOT_INO).unwrap();
    fs.lookup(&root, name.as_bytes()).unwrap().unwrap()
}

/// The byte offset of the inode of `name`.
fn inode_at(img: &[u8], name: &str) -> usize {
    fs(img).inode_pos(ino_of(img, name)).unwrap() as usize
}

/// The byte offset of the first block of the root directory.
fn root_dir_at(img: &[u8]) -> usize {
    let fs = fs(img);
    let root = fs.inode(ROOT_INO).unwrap();
    (fs.map(&root, 0).unwrap().unwrap() * fs.block_size) as usize
}

/// The byte offset of the directory entry of `name` in the first block of the root.
fn dirent_at(img: &[u8], name: &str) -> usize {
    let dir = root_dir_at(img);
    let found = img[dir..dir + 4096]
        .windows(name.len())
        .position(|w| w == name.as_bytes())
        .unwrap();
    dir + found - 8
}

fn put16(img: &mut [u8], at: usize, v: u16) {
    img[at..at + 2].copy_from_slice(&v.to_le_bytes());
}

fn put32(img: &mut [u8], at: usize, v: u32) {
    img[at..at + 4].copy_from_slice(&v.to_le_bytes());
}

fn get32(img: &[u8], at: usize) -> u32 {
    le32(img, at)
}

/// The text of `stderr` in the fixtures: 20480 bytes of numbered lines.
fn stderr_text() -> Vec<u8> {
    let mut text: Vec<u8> = (0..700)
        .flat_map(|i| format!("line {i:05}: stderr filler text\n").into_bytes())
        .collect();
    text.truncate(20480);
    text
}

const STDOUT: &[u8] = b"hello from stdout\nsecond line\n";
/// Offset of `i_block` in an inode.
const I_BLOCK: usize = 0x28;
/// A free block of the extent image (the last one).
const FREE_BLOCK: usize = 4095;

/// The whole of a short file comes back, and `truncated` is false.
///
/// Catches a reader that drops the first block or reports a short file as cut.
#[test]
fn reads_a_short_file_whole() {
    for img in [image(), blockmap()] {
        assert_eq!(
            tail(&img, "stdout", 4096).unwrap(),
            (STDOUT.to_vec(), false)
        );
    }
}

/// A tail longer than the file returns the file; a tail of exactly its size is not
/// truncated; one byte less is.
///
/// Catches an off-by-one in the truncated flag at the file's size.
#[test]
fn tail_longer_than_file_and_at_its_size() {
    let img = image();
    assert_eq!(tail(&img, "stdout", 1 << 20).unwrap().0, STDOUT);
    assert_eq!(tail(&img, "stdout", 30).unwrap(), (STDOUT.to_vec(), false));
    assert_eq!(
        tail(&img, "stdout", 29).unwrap(),
        (STDOUT[1..].to_vec(), true)
    );
    assert_eq!(tail(&img, "stdout", 0).unwrap(), (vec![], true));
}

/// The last bytes of a file of several blocks come back for tails that start inside a
/// block, on a block boundary and a block earlier, in both block layouts.
///
/// Catches a wrong start offset inside a block and a lost block at a boundary.
#[test]
fn stderr_tails_of_several_blocks() {
    let text = stderr_text();
    for img in [image(), blockmap()] {
        for n in [1, 100, 4095, 4096, 4097, 8192, 8193, 20000, 20480] {
            let (got, truncated) = tail(&img, "stderr", n).unwrap();
            assert_eq!(got, text[text.len() - n..], "tail {n}");
            assert_eq!(truncated, n < text.len(), "tail {n}");
        }
        assert_eq!(tail(&img, "stderr", 99999).unwrap(), (text.clone(), false));
    }
}

/// An empty file reads as nothing and is not truncated.
///
/// Catches a size-0 file that underflows the start of the tail.
#[test]
fn empty_file() {
    assert_eq!(tail(&image(), "empty", 100).unwrap(), (vec![], false));
}

/// The end of a sparse file comes back, and a long tail reads its hole as zeros between
/// the data at the two ends. The block map reaches the double-indirect level for it.
///
/// Catches holes read as garbage or as an error, and a wrong indirect level.
#[test]
fn sparse_file_reads_holes_as_zeros() {
    for img in [image(), blockmap()] {
        assert_eq!(
            tail(&img, "big", 12).unwrap(),
            (b"TAIL-MARKER\n".to_vec(), true)
        );
        let (all, truncated) = tail(&img, "big", 5 << 20).unwrap();
        assert!(!truncated);
        assert_eq!(all.len(), 5 << 20);
        assert_eq!(&all[..4], b"HEAD");
        assert!(all[4..all.len() - 12].iter().all(|b| *b == 0));
        assert_eq!(&all[all.len() - 12..], b"TAIL-MARKER\n");
    }
}

/// A name that is not in the directory gives an empty answer; so do a prefix of a name,
/// a longer name and an entry whose inode number was cleared.
///
/// Catches a missing file reported as an error and a lookup that matches a prefix.
#[test]
fn missing_file_is_empty() {
    let mut img = image();
    for name in ["nothing", "std", "stdout2"] {
        assert_eq!(tail(&img, name, 10).unwrap(), (vec![], false));
    }
    let entry = dirent_at(&img, "stdout");
    put32(&mut img, entry, 0);
    assert_eq!(tail(&img, "stdout", 10).unwrap(), (vec![], false));
}

/// A directory (and so a name that is not a regular file) is an error naming it.
///
/// Catches a directory read as file data.
#[test]
fn directory_is_not_a_regular_file() {
    match tail(&image(), "sub", 10) {
        Err(Ext4Error::NotRegularFile { name, mode }) => {
            assert_eq!(name, "sub");
            assert_eq!(mode & S_IFMT, S_IFDIR);
        }
        other => panic!("{other:?}"),
    }
}

/// Names that cannot be a file of the root directory are refused before the image is
/// read.
///
/// Catches a path such as `../x` or an empty name reaching the lookup.
#[test]
fn bad_names_are_refused() {
    let long = "a".repeat(256);
    for name in ["", "a/b", "/stdout", "a\0b", long.as_str()] {
        assert!(matches!(
            tail(&image(), name, 1),
            Err(Ext4Error::BadName { .. })
        ));
    }
}

/// A tail above the reader's limit is refused, so a caller's size cannot ask for a huge
/// buffer.
///
/// Catches an allocation sized by the caller without a bound.
#[test]
fn tail_above_the_limit_is_refused() {
    assert!(matches!(
        tail(&image(), "stdout", usize::MAX),
        Err(Ext4Error::TailTooLarge {
            tail: usize::MAX,
            ..
        })
    ));
}

/// `tail_of` reads a file on disk, and reports a path that cannot be opened.
///
/// Catches a reader that works only on memory, and an open error that panics.
#[test]
fn tail_of_reads_the_file() {
    let dir = TestDir::under(std::env::temp_dir(), "ext4");
    let path = dir.path().join("outputs.ext4");
    std::fs::write(&path, image()).unwrap();
    assert_eq!(
        tail_of(&path, "stdout", 5).unwrap(),
        (b"line\n".to_vec(), true)
    );
    assert!(matches!(
        tail_of(&dir.path().join("absent"), "stdout", 5),
        Err(Ext4Error::Io { op: "open", .. })
    ));
    std::fs::write(&path, [0u8; 10]).unwrap();
    assert!(matches!(
        tail_of(&path, "stdout", 5),
        Err(Ext4Error::ImageTooShort { len: 10, .. })
    ));
}

/// A file that fails to read after it opened is an error, not a panic: here the path is a
/// directory.
///
/// Catches an unchecked read error.
#[test]
fn unreadable_image_is_an_io_error() {
    let dir = TestDir::under(std::env::temp_dir(), "ext4");
    assert!(matches!(
        tail_of(dir.path(), "stdout", 5),
        Err(Ext4Error::ImageTooShort { .. } | Ext4Error::Io { .. })
    ));
}

/// An image file that is not there is an error of the system that says it was being opened.
///
/// Catches an open error taken for an empty image, and one that loses what was being done.
#[test]
fn a_missing_image_is_an_open_error() {
    let dir = TestDir::under(std::env::temp_dir(), "ext4");
    match tail_of(&dir.join("missing.img"), "stdout", 5) {
        Err(Ext4Error::Io { op, source }) => {
            assert_eq!(op, "open");
            assert_eq!(source.kind(), io::ErrorKind::NotFound);
        }
        other => panic!("{other:?}"),
    }
}

/// A wrong magic number is named.
///
/// Catches a reader that treats any bytes as a file system.
#[test]
fn bad_magic() {
    let mut img = image();
    put16(&mut img, 1024 + 0x38, 0);
    assert!(matches!(
        tail(&img, "stdout", 1),
        Err(Ext4Error::BadMagic { found: 0 })
    ));
}

/// A block size outside 1 KiB to 64 KiB is named, including a shift that would overflow.
///
/// Catches a shift of the block size by a guest value.
#[test]
fn block_size_out_of_range() {
    for log in [7, 31, 32, u32::MAX] {
        let mut img = image();
        put32(&mut img, 1024 + 0x18, log);
        assert!(matches!(
            tail(&img, "stdout", 1),
            Err(Ext4Error::BadBlockSize { log: l }) if l == log
        ));
    }
}

/// An incompatible feature the reader does not implement is refused with its name, and
/// an unknown bit is refused as unknown.
///
/// Catches reading inline data, encrypted or journal-pending data as if it were plain.
#[test]
fn unsupported_incompat_features() {
    let incompat = 1024 + 0x60;
    for (bits, names) in [
        (0x8000, "inline_data"),
        (0x10000 | 0x8000, "inline_data, encrypt"),
        (0x4, "needs_recovery"),
        (0x10, "meta_bg"),
        (0x8000_0000, "unknown 0x80000000"),
    ] {
        let mut img = image();
        let old = get32(&img, incompat);
        put32(&mut img, incompat, old | bits);
        match tail(&img, "stdout", 1) {
            Err(Ext4Error::UnsupportedIncompat { flags, names: got }) => {
                assert_eq!(flags, bits);
                assert_eq!(got, names);
            }
            other => panic!("{other:?}"),
        }
    }
}

/// Fields of the superblock that are out of bounds are each named.
///
/// Catches a divide by zero or an out-of-range table size taken from the guest.
#[test]
fn geometry_fields_are_checked() {
    for (at, wide, value, field) in [
        (0x14, true, 7, "first data block"),
        (0x20, true, 0, "blocks per group"),
        (0x20, true, 40000, "blocks per group"),
        (0x28, true, 0, "inodes per group"),
        (0x58, false, 100, "inode size"),
        (0x58, false, 64, "inode size"),
        (0x58, false, 8192, "inode size"),
        (0xFE, false, 48, "group descriptor size"),
        (0xFE, false, 32, "group descriptor size"),
        (0xFE, false, 16, "group descriptor size"),
        (0xFE, false, 2048, "group descriptor size"),
        (0x0, true, u32::MAX, "inode count"),
    ] {
        let mut img = image();
        if wide {
            put32(&mut img, 1024 + at, value);
        } else {
            put16(&mut img, 1024 + at, value as u16);
        }
        match tail(&img, "stdout", 1) {
            Err(Ext4Error::BadGeometry { field: got, .. }) => assert_eq!(got, field, "{at:#x}"),
            other => panic!("{field}: {other:?}"),
        }
    }
}

/// A revision 0 file system has 128-byte inodes whatever its inode size field says.
///
/// Catches an inode size read from a field the old format does not have.
#[test]
fn revision_zero_inodes_are_128_bytes() {
    let mut img = image();
    put32(&mut img, 1024 + 0x4C, 0);
    put16(&mut img, 1024 + 0x58, 100);
    assert_eq!(fs(&img).inode_size, 128);
}

/// An image shorter than its superblock says is refused, down to one that cannot hold a
/// superblock, and so is a block count too large to multiply.
///
/// Catches a read past the end of the file and an overflow of blocks times block size.
#[test]
fn truncated_image() {
    let img = image();
    for len in [0, 100, 2047, 2048, 1 << 20, img.len() - 1] {
        assert!(
            matches!(
                tail(&img[..len], "stdout", 1),
                Err(Ext4Error::ImageTooShort { .. })
            ),
            "{len}"
        );
    }
    let mut big = image();
    put32(&mut big, 1024 + 0x150, u32::MAX);
    assert!(matches!(
        tail(&big, "stdout", 1),
        Err(Ext4Error::ImageTooShort { .. })
    ));
}

/// A directory entry that names an inode beyond the inode count, or inode 0's table slot
/// past the end, is an error.
///
/// Catches an inode number used as an index unchecked.
#[test]
fn inode_numbers_are_checked() {
    let mut img = image();
    let entry = dirent_at(&img, "stdout");
    put32(&mut img, entry, 0x7FFF_FFFF);
    assert!(matches!(
        tail(&img, "stdout", 1),
        Err(Ext4Error::InodeOutOfRange {
            ino: 0x7FFF_FFFF,
            count: 1024
        })
    ));
    assert!(matches!(
        fs(&img).inode(0),
        Err(Ext4Error::InodeOutOfRange { ino: 0, .. })
    ));
}

/// A group descriptor that puts the inode table outside the image, or so near its end
/// that an inode runs past it, is refused.
///
/// Catches an inode table position taken from the guest without a check.
#[test]
fn inode_table_position_is_checked() {
    let mut img = image();
    put32(&mut img, 4096 + 0x8, 0xFFFF_FFF0);
    assert!(matches!(
        tail(&img, "stdout", 1),
        Err(Ext4Error::BadGeometry {
            field: "inode table block",
            ..
        })
    ));
    let mut img = image();
    put32(&mut img, 4096 + 0x8, 4095);
    assert!(matches!(
        fs(&img).inode_pos(100),
        Err(Ext4Error::BadGeometry {
            field: "inode position",
            ..
        })
    ));
}

/// The root inode must be a directory.
///
/// Catches reading file data as a directory.
#[test]
fn root_must_be_a_directory() {
    let mut img = image();
    let root = fs(&img).inode_pos(ROOT_INO).unwrap() as usize;
    put16(&mut img, root, 0o100_644);
    assert!(matches!(
        tail(&img, "stdout", 1),
        Err(Ext4Error::RootNotDirectory { mode: 0o100_644 })
    ));
}

/// A root directory that claims more than the reader scans is refused; one whose first
/// block is a hole has no entries.
///
/// Catches a scan of a directory sized by the guest, and a hole read as a block.
#[test]
fn directory_size_and_holes() {
    let mut img = image();
    let root = fs(&img).inode_pos(ROOT_INO).unwrap() as usize;
    put32(&mut img, root + 4, 0x7FFF_FFFF);
    assert!(matches!(
        tail(&img, "stdout", 1),
        Err(Ext4Error::DirectoryTooLarge {
            size: 0x7FFF_FFFF,
            ..
        })
    ));
    let mut img = image();
    put32(&mut img, root + I_BLOCK + 12, 1);
    assert_eq!(tail(&img, "stdout", 1).unwrap(), (vec![], false));
}

/// A directory entry with a bad record length is a named error: zero, not a multiple of
/// four, past the block, or too short for its name; and one that leaves fewer than eight
/// bytes for the next header.
///
/// Catches an endless loop on a zero record length and a read past the block.
#[test]
fn bad_directory_entries() {
    for (rec_len, name_len) in [(0, 6), (5, 6), (0xFFF0, 6), (8, 6)] {
        let mut img = image();
        let entry = dirent_at(&img, "stdout");
        put16(&mut img, entry + 4, rec_len);
        img[entry + 6] = name_len;
        assert!(
            matches!(tail(&img, "stdout", 1), Err(Ext4Error::BadDirent { .. })),
            "{rec_len}"
        );
    }
    let mut img = image();
    let dir = root_dir_at(&img);
    put16(&mut img, dir + 4, 4092);
    assert!(matches!(
        tail(&img, "stdout", 1),
        Err(Ext4Error::BadDirent { offset: 4092, .. })
    ));
}

/// A record length of 0 or with its low bits set means a whole or a larger-than-16-bit
/// entry only on a 64 KiB block.
///
/// Catches a 64 KiB directory read with the small-block rule.
#[test]
fn record_length_encoding() {
    assert_eq!(rec_len_from_disk(0, 4096), 0);
    assert_eq!(rec_len_from_disk(24, 4096), 24);
    assert_eq!(rec_len_from_disk(0, 65536), 65536);
    assert_eq!(rec_len_from_disk(12, 65536), 12);
    assert_eq!(rec_len_from_disk(0xFFFC | 1, 65536), 0xFFFC | 0x10000);
}

/// A wrong extent magic number is named.
///
/// Catches an extent node read without a header check.
#[test]
fn extent_header_magic() {
    let mut img = image();
    let at = inode_at(&img, "stdout") + I_BLOCK;
    put16(&mut img, at, 0);
    assert!(matches!(
        tail(&img, "stdout", 1),
        Err(Ext4Error::BadExtentMagic { found: 0 })
    ));
}

/// A tree deeper than the limit is refused.
///
/// Catches an unbounded walk of the tree.
#[test]
fn extent_depth_too_deep() {
    let mut img = image();
    let at = inode_at(&img, "stdout") + I_BLOCK;
    put16(&mut img, at + 6, 6);
    assert!(matches!(
        tail(&img, "stdout", 1),
        Err(Ext4Error::ExtentTooDeep { depth: 6 })
    ));
}

/// An extent that ends beyond the image is refused, and so is one that starts beyond it.
///
/// Catches a read of a block the file system does not have.
#[test]
fn extent_past_the_end_of_the_image() {
    for start in [0xFFFF_FF00, 4095] {
        let mut img = image();
        let at = inode_at(&img, "stdout") + I_BLOCK + 12;
        put32(&mut img, at + 8, start);
        put16(&mut img, at + 4, 2);
        assert!(
            matches!(
                tail(&img, "stdout", 1),
                Err(Ext4Error::BlockOutOfRange { count: 4096, .. })
            ),
            "{start}"
        );
    }
}

/// An extent node with more entries than its maximum, or than fit in the inode, and an
/// extent of length 0 are refused.
///
/// Catches entries read from beyond the node.
#[test]
fn extent_node_is_checked() {
    let at = inode_at(&image(), "stdout") + I_BLOCK;
    for (entries, max) in [(5, 4), (1, 5), (1000, 1000)] {
        let mut img = image();
        put16(&mut img, at + 2, entries);
        put16(&mut img, at + 4, max);
        assert!(
            matches!(tail(&img, "stdout", 1), Err(Ext4Error::BadExtent { .. })),
            "{entries} {max}"
        );
    }
    let mut img = image();
    put16(&mut img, at + 12 + 4, 0);
    assert!(matches!(
        tail(&img, "stdout", 1),
        Err(Ext4Error::BadExtent {
            reason: "extent of length 0"
        })
    ));
}

/// An inode whose group descriptor would lie past the end of the image is refused, and the
/// last inode whose descriptor still fits is not: with 1 KiB blocks, one block and one inode
/// per group and 1 KiB descriptors, the descriptor of inode 4096 starts where the image ends.
///
/// Catches a descriptor read from an offset the image does not have, and an off-by-one in
/// that bound.
#[test]
fn group_descriptor_position_is_checked() {
    let mut img = image();
    put32(&mut img, 1024 + 0x18, 0);
    put32(&mut img, 1024 + 0x20, 1);
    put32(&mut img, 1024 + 0x28, 1);
    put16(&mut img, 1024 + 0xFE, 1024);
    put32(&mut img, 1024, 4096);
    assert!(matches!(
        fs(&img).inode_pos(4096),
        Err(Ext4Error::BadGeometry {
            field: "group descriptor position",
            value: 4_194_304
        })
    ));
    assert!(!matches!(
        fs(&img).inode_pos(4095),
        Err(Ext4Error::BadGeometry {
            field: "group descriptor position",
            ..
        })
    ));
}

/// An image that is cut off while its length is still the whole file system's, here before
/// the end of its superblock, after its first block and so on, fails each read past the cut
/// as an error of the system that names what was being read.
///
/// Catches a read error taken for data, and one that loses what the reader was doing.
#[test]
fn reads_that_fail_past_a_cut_are_io_errors() {
    let img = image();
    match Fs::open(&img[..1500], img.len() as u64) {
        Err(Ext4Error::Io { op, source }) => {
            assert_eq!(op, "read superblock");
            assert_eq!(source.kind(), io::ErrorKind::UnexpectedEof);
        }
        Err(other) => panic!("{other:?}"),
        Ok(_) => panic!("a superblock past the cut was read"),
    }
    let cut = &img[..4096];
    let fs = Fs::open(cut, img.len() as u64).unwrap();
    for (result, want) in [
        (fs.inode_pos(ROOT_INO).map(|_| ()), "read group descriptor"),
        (fs.read_block(5).map(|_| ()), "read block"),
    ] {
        match result {
            Err(Ext4Error::Io { op, source }) => {
                assert_eq!(op, want);
                assert_eq!(source.kind(), io::ErrorKind::UnexpectedEof);
            }
            other => panic!("{want}: {other:?}"),
        }
    }
}

/// Move the single extent of `stdout` into a leaf block `FREE_BLOCK` and point a depth-1
/// root at it through an index entry for logical block `first`.
fn with_index_node(img: &mut [u8], first: u32) {
    let at = inode_at(img, "stdout") + I_BLOCK;
    let leaf = FREE_BLOCK * 4096;
    img.copy_within(at..at + 12, leaf);
    img.copy_within(at + 12..at + 24, leaf + 12);
    put16(img, leaf + 4, 340);
    put16(img, at + 6, 1);
    put32(img, at + 12, first);
    put32(img, at + 16, FREE_BLOCK as u32);
    put16(img, at + 20, 0);
}

/// A two-level extent tree is followed, an index that starts after the block asked for
/// leaves a hole, and an unwritten extent reads as zeros.
///
/// Catches a reader that handles only the root of the tree or reads preallocated blocks.
#[test]
fn extent_index_nodes() {
    let mut img = image();
    with_index_node(&mut img, 0);
    assert_eq!(tail(&img, "stdout", 100).unwrap(), (STDOUT.to_vec(), false));
    let mut img = image();
    with_index_node(&mut img, 5);
    assert_eq!(tail(&img, "stdout", 100).unwrap(), (vec![0; 30], false));
    let mut img = image();
    let at = inode_at(&img, "stdout") + I_BLOCK;
    put16(&mut img, at + 12 + 4, 32768 + 1);
    assert_eq!(tail(&img, "stdout", 100).unwrap(), (vec![0; 30], false));
}

/// Of two index entries that both start at or before the block asked for, the one that
/// starts later is followed, in whichever order they are stored; the other one points
/// outside the image and would fail the walk if it were followed.
///
/// Catches an index walk that follows the first entry it finds, or the last.
#[test]
fn the_index_entry_that_starts_nearest_the_block_is_followed() {
    let orig = image();
    let start = {
        let fs = fs(&orig);
        let inode = fs.inode(ino_of(&orig, "stdout")).unwrap();
        fs.map(&inode, 0).unwrap().unwrap()
    };
    for real_first in [true, false] {
        let mut img = image();
        with_index_node(&mut img, 5);
        let at = inode_at(&img, "stdout") + I_BLOCK;
        // The leaf maps logical blocks 5 to 14 to the file's own blocks.
        let leaf = FREE_BLOCK * 4096;
        put32(&mut img, leaf + 12, 5);
        put16(&mut img, leaf + 12 + 4, 10);
        put16(&mut img, at + 2, 2);
        let (first_slot, second_slot) = (at + 12, at + 24);
        let (real, bogus) = if real_first {
            (first_slot, second_slot)
        } else {
            (second_slot, first_slot)
        };
        img.copy_within(first_slot..first_slot + 12, real);
        put32(&mut img, bogus, 2);
        put32(&mut img, bogus + 4, 0xFFFF_FFF0);
        put16(&mut img, bogus + 8, 0);
        let fs = fs(&img);
        let inode = fs.inode(ino_of(&img, "stdout")).unwrap();
        assert_eq!(fs.map(&inode, 7).unwrap(), Some(start + 2), "{real_first}");
    }
}

/// An index node that points outside the image is refused; one that points at itself
/// ends instead of looping, because a child must be one level shallower than its parent.
///
/// Catches a cycle in the tree and a node read from beyond the image.
#[test]
fn extent_index_nodes_that_lie() {
    let mut img = image();
    with_index_node(&mut img, 0);
    let at = inode_at(&img, "stdout") + I_BLOCK;
    put32(&mut img, at + 16, 0xFFFF_FFF0);
    assert!(matches!(
        tail(&img, "stdout", 1),
        Err(Ext4Error::BlockOutOfRange {
            block: 0xFFFF_FFF0,
            ..
        })
    ));
    let mut img = image();
    with_index_node(&mut img, 0);
    let leaf = FREE_BLOCK * 4096;
    put16(&mut img, leaf + 6, 1);
    put32(&mut img, leaf + 12 + 4, FREE_BLOCK as u32);
    assert!(matches!(
        tail(&img, "stdout", 1),
        Err(Ext4Error::BadExtent {
            reason: "node depth does not follow its parent"
        })
    ));
}

/// A file that claims 2^60 bytes answers a small tail with a bounded buffer: the blocks
/// no extent or pointer maps read as zeros.
///
/// Catches an allocation or a loop sized by the file's size.
#[test]
fn huge_file_size_is_bounded() {
    for (mut img, name) in [(image(), "stdout"), (blockmap(), "stdout")] {
        let at = inode_at(&img, name);
        put32(&mut img, at + 4, 0);
        put32(&mut img, at + 0x6C, 1 << 28);
        assert_eq!(tail(&img, name, 16).unwrap(), (vec![0; 16], true));
        assert_eq!(tail(&img, name, 1 << 20).unwrap().0.len(), 1 << 20);
    }
}

/// An inode that keeps its data inside itself, or is encrypted, is refused.
///
/// Catches inline data read as a block pointer.
#[test]
fn unsupported_inode_flags() {
    for flag in [INODE_INLINE_DATA_FL, INODE_ENCRYPT_FL] {
        let mut img = image();
        let at = inode_at(&img, "stdout");
        let flags = get32(&img, at + 0x20);
        put32(&mut img, at + 0x20, flags | flag);
        assert!(matches!(
            tail(&img, "stdout", 1),
            Err(Ext4Error::UnsupportedInode { .. })
        ));
    }
}

/// A block-map pointer outside the image is refused at the direct, single-indirect and
/// double-indirect levels; the triple-indirect pointer is never followed by a file of
/// 5 MiB.
///
/// Catches a block-map pointer used unchecked.
#[test]
fn block_map_pointers_are_checked() {
    for slot in [0, 12, 13] {
        let mut img = blockmap();
        let at = inode_at(&img, "big") + I_BLOCK + slot * 4;
        put32(&mut img, at, 0xFFFF_FFF0);
        assert!(
            matches!(
                tail(&img, "big", 5 << 20),
                Err(Ext4Error::BlockOutOfRange {
                    block: 0xFFFF_FFF0,
                    ..
                })
            ),
            "{slot}"
        );
    }
    let mut img = blockmap();
    let at = inode_at(&img, "big") + I_BLOCK + 14 * 4;
    put32(&mut img, at, 0xFFFF_FFF0);
    assert!(tail(&img, "big", 5 << 20).is_ok());
}

/// A zero pointer in the block map is a hole at its level; logical blocks past the
/// triple-indirect range are holes.
///
/// Catches a zero pointer followed as block 0.
#[test]
fn block_map_holes() {
    let mut img = blockmap();
    let at = inode_at(&img, "big") + I_BLOCK;
    put32(&mut img, at + 13 * 4, 0);
    let (all, _) = tail(&img, "big", 5 << 20).unwrap();
    assert!(all[all.len() - 12..].iter().all(|b| *b == 0));
    let fs = fs(&img);
    let inode = fs.inode(ino_of(&img, "big")).unwrap();
    let per = 1024;
    assert_eq!(fs.map(&inode, 12 + per + per * per + 5).unwrap(), None);
    assert_eq!(
        fs.map(&inode, 12 + per + per * per + per * per * per)
            .unwrap(),
        None
    );
    assert_eq!(
        fs.map(&inode, 0).unwrap(),
        Some(u64::from(get32(&inode.block, 0)))
    );
    assert_eq!(fs.map(&inode, 5).unwrap(), None);
}

/// The count of block reads is bounded: a call that has spent its reads fails.
///
/// Catches a walk of the image that never ends.
#[test]
fn block_reads_are_bounded() {
    let img = image();
    let fs = fs(&img);
    fs.reads.set(1);
    assert!(fs.read_block(1).is_ok());
    assert!(matches!(fs.read_block(1), Err(Ext4Error::TooManyReads)));
    assert!(matches!(
        fs.read_block(4096),
        Err(Ext4Error::BlockOutOfRange {
            block: 4096,
            count: 4096
        })
    ));
}

/// Flip each byte of the regions of `img` that the reader parses to a few values and run
/// every read: any result is fine, a panic or a hang is not, and a tail never exceeds
/// what was asked.
fn flip_regions(img: &mut [u8], regions: &[std::ops::Range<usize>]) {
    for region in regions {
        for at in region.clone() {
            let orig = img[at];
            for value in [0, 0xFF, orig.wrapping_add(1)] {
                img[at] = value;
                for (name, n) in [("stdout", 16), ("stderr", 8192), ("big", 4096), ("sub", 4)] {
                    if let Ok((got, _)) = tail(img, name, n) {
                        assert!(got.len() <= n);
                    }
                }
            }
            img[at] = orig;
        }
    }
}

/// No byte flip of the superblock, group descriptors, inode table and root directory of
/// the extent image makes the reader panic.
///
/// Catches an unchecked index, shift or sum on any field of the guest's metadata.
#[test]
fn flipped_bytes_of_the_extent_image() {
    let mut img = image();
    let table = fs(&img).inode_pos(1).unwrap() as usize;
    let dir = root_dir_at(&img);
    flip_regions(
        &mut img,
        &[
            1024..1024 + 0x160,
            4096..4096 + 64,
            table..table + 18 * 256,
            dir..dir + 128,
        ],
    );
}

/// The same for the block-mapped image, with the indirect blocks of `big` as well.
///
/// Catches an unchecked pointer in an indirect block.
#[test]
fn flipped_bytes_of_the_block_map_image() {
    let mut img = blockmap();
    let table = fs(&img).inode_pos(1).unwrap() as usize;
    let dir = root_dir_at(&img);
    let big = inode_at(&img, "big") + I_BLOCK;
    let mut regions = vec![
        1024..1024 + 0x160,
        4096..4096 + 32,
        table..table + 16 * 256,
        dir..dir + 96,
    ];
    for slot in [12, 13] {
        let block = get32(&img, big + slot * 4) as usize * 4096;
        regions.push(block..block + 16);
    }
    flip_regions(&mut img, &regions);
}
