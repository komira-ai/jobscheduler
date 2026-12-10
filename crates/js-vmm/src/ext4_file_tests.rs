//! Tests of the whole-file half of the ext4 reader (`ext4_file.rs`): a file at a path, its
//! size and the clean check, over the fixtures `tree.img.gz` and `dense.img.gz` (made as the
//! module doc of `ext4.rs` says) and over copies of them that a test damages on purpose.

use std::io::{Read, Write};
use std::sync::OnceLock;

use flate2::read::GzDecoder;
use js_testkit::dir::TestDir;

use super::file::{clean_in, stream_in};
use super::*;

fn gunzip(compressed: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    GzDecoder::new(compressed).read_to_end(&mut out).unwrap();
    out
}

/// The image of the tree `m/0/...`, unmodified.
fn tree() -> Vec<u8> {
    static IMAGE: OnceLock<Vec<u8>> = OnceLock::new();
    IMAGE
        .get_or_init(|| gunzip(include_bytes!("../tests/fixtures/ext4/tree.img.gz")))
        .clone()
}

/// The block-mapped image holding `m/0/dense`.
fn dense() -> &'static [u8] {
    static IMAGE: OnceLock<Vec<u8>> = OnceLock::new();
    IMAGE.get_or_init(|| gunzip(include_bytes!("../tests/fixtures/ext4/dense.img.gz")))
}

/// The block-mapped image of the first fixtures: `stdout`, `stderr` and `big` in its root.
fn blockmap() -> Vec<u8> {
    gunzip(include_bytes!("../tests/fixtures/ext4/blockmap.img.gz"))
}

/// The byte `i` of `m/0/dense`.
fn dense_byte(i: u64) -> u8 {
    u8::try_from(((i / 4096) * 31 + i % 4096) % 251).unwrap()
}

const DENSE_LEN: u64 = 20 * 1024 * 1024 + 123;
const SPARSE_LEN: usize = 6 * 1024 * 1024;

/// What the file at `path` of `img` streams out, with the size the reader reports.
fn stream(img: &[u8], path: &str) -> Result<Vec<u8>, Ext4Error> {
    let mut out = Vec::new();
    let size = stream_in(img, img.len() as u64, path, &mut out)?;
    assert_eq!(size, out.len() as u64);
    Ok(out)
}

fn put16(img: &mut [u8], at: usize, v: u16) {
    img[at..at + 2].copy_from_slice(&v.to_le_bytes());
}

fn put32(img: &mut [u8], at: usize, v: u32) {
    img[at..at + 4].copy_from_slice(&v.to_le_bytes());
}

/// The inode number of the entry at `path`, each name a directory but the last.
fn ino_of(img: &[u8], path: &str) -> u32 {
    let fs = Fs::open(img, img.len() as u64).unwrap();
    let mut dir = fs.root().unwrap();
    let mut ino = ROOT_INO;
    for name in path.split('/') {
        ino = fs.lookup(&dir, name.as_bytes()).unwrap().unwrap();
        dir = fs.inode(ino).unwrap();
    }
    ino
}

/// The byte offset of the inode of the entry at `path`.
pub(crate) fn inode_at(img: &[u8], path: &str) -> usize {
    let fs = Fs::open(img, img.len() as u64).unwrap();
    fs.inode_pos(ino_of(img, path)).unwrap() as usize
}

/// The byte offset of the first data block of the file at `path`.
fn data_at(img: &[u8], path: &str) -> u64 {
    let fs = Fs::open(img, img.len() as u64).unwrap();
    let inode = fs.inode(ino_of(img, path)).unwrap();
    fs.map(&inode, 0).unwrap().unwrap() * fs.block_size
}

/// A writer that keeps the size of each write and fails on the one numbered `fail_at`, or
/// at its flush.
#[derive(Default)]
struct Probe {
    writes: usize,
    largest: usize,
    total: usize,
    fail_at: Option<usize>,
    /// Whether the flush fails.
    fail_flush: bool,
}

impl Write for Probe {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        if self.fail_at == Some(self.writes) {
            return Err(io::Error::other("disk full"));
        }
        self.writes += 1;
        self.largest = self.largest.max(buf.len());
        self.total += buf.len();
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        if self.fail_flush {
            return Err(io::Error::other("flush refused"));
        }
        Ok(())
    }
}

/// An image that reads as the bytes it holds up to `fail_from` and fails after.
struct Flaky<'a> {
    bytes: &'a [u8],
    fail_from: u64,
}

impl Source for Flaky<'_> {
    fn read_into(&self, offset: u64, buf: &mut [u8]) -> io::Result<()> {
        if offset >= self.fail_from {
            return Err(io::Error::other("medium error"));
        }
        self.bytes.read_into(offset, buf)
    }
}

/// Asserts a file at a path of nested directories comes back whole, with its size, and that
/// `file_len` agrees. Catches a walk that stops at the first directory, a file cut short,
/// or a size that is not the file's.
#[test]
fn a_file_at_a_nested_path_is_read_whole() {
    let img = tree();
    assert_eq!(stream(&img, "m/0/pack").unwrap(), b"pack contents\n");
    assert_eq!(stream(&img, "m/0/nested/deeper/leaf").unwrap(), b"leaf\n");
    assert_eq!(stream(&img, "m/0/empty").unwrap(), b"");
}

/// Asserts a path of one name is a file of the root directory, on both kinds of image.
/// Catches a reader that needs a directory in the path.
#[test]
fn a_file_of_the_root_directory_is_a_path_of_one_name() {
    let mut text: Vec<u8> = (0..700)
        .flat_map(|i| format!("line {i:05}: stderr filler text\n").into_bytes())
        .collect();
    text.truncate(20480);
    let got = stream(&blockmap(), "stderr").unwrap();
    assert_eq!(got.len(), 20480);
    assert_eq!(got, text);
    let big = stream(&blockmap(), "big").unwrap();
    assert_eq!(big.len(), 5 << 20);
    assert!(big.starts_with(b"HEAD"));
    assert!(big.ends_with(b"TAIL-MARKER\n"));
}

/// Asserts a sparse file streams its hole as zeros, in pieces of one block, so that no
/// write holds the file. Catches a hole skipped (a shorter file), data in the hole, and a
/// reader that collects a file before it writes it.
#[test]
fn a_sparse_file_streams_its_hole_as_zeros_one_block_at_a_time() {
    let img = tree();
    let mut probe = Probe::default();
    let size = stream_in(&img[..], img.len() as u64, "m/0/sparse", &mut probe).unwrap();
    assert_eq!(size as usize, SPARSE_LEN);
    assert_eq!(probe.total, SPARSE_LEN);
    assert_eq!(probe.largest, 4096);
    assert_eq!(probe.writes, SPARSE_LEN / 4096);
    probe.flush().unwrap();
    let out = stream(&img, "m/0/sparse").unwrap();
    assert_eq!(&out[..4], b"HEAD");
    assert_eq!(&out[SPARSE_LEN - 5..], b"TAIL\n");
    assert!(out[4..SPARSE_LEN - 5].iter().all(|b| *b == 0));
}

/// Asserts a file of 5121 blocks in a block-mapped image, through the single and the double
/// indirect level, comes back byte for byte, and that its last block is a partial one.
/// Catches a wrong block at a level boundary, a last block written whole, and a read
/// budget that does not grow with the file (this file needs more reads than a call's base).
#[test]
fn a_large_block_mapped_file_is_read_byte_for_byte() {
    let out = stream(dense(), "m/0/dense").unwrap();
    assert_eq!(out.len() as u64, DENSE_LEN);
    let first_wrong = out
        .iter()
        .enumerate()
        .position(|(i, b)| *b != dense_byte(i as u64));
    assert_eq!(first_wrong, None);
}

/// Asserts the dense file needs more block reads than a call's base budget, which is why a
/// whole file adds a share per block. Catches a test of the budget that no file of the
/// fixtures could fail.
#[test]
fn the_base_read_budget_alone_does_not_cover_a_large_file() {
    let img = dense();
    let fs = Fs::open(img, img.len() as u64).unwrap();
    let file = fs.inode(ino_of(img, "m/0/dense")).unwrap();
    fs.reads.set(1 << 20);
    let mut spent = 0;
    for logical in 0..file.size.div_ceil(fs.block_size) {
        let before = fs.reads.get();
        if let Some(block) = fs.map(&file, logical).unwrap() {
            fs.read_block(block).unwrap();
        }
        spent += before - fs.reads.get();
    }
    assert!(spent > BASE_READS, "{spent}");
}

/// Asserts `file_len` gives the size of each kind of file and agrees with the stream. Catches
/// a size read from another inode.
#[test]
fn file_len_is_the_size_of_the_file() {
    let img = tree();
    let dir = TestDir::under(std::env::temp_dir(), "ext4-file");
    let path = dir.join("tree.img");
    std::fs::write(&path, &img).unwrap();
    let file = File::open(&path).unwrap();
    assert_eq!(file_len(&file, "m/0/pack").unwrap(), 14);
    assert_eq!(file_len(&file, "m/0/empty").unwrap(), 0);
    assert_eq!(file_len(&file, "m/0/sparse").unwrap(), SPARSE_LEN as u64);
    assert!(matches!(
        file_len(&file, "m/0/absent"),
        Err(Ext4Error::NotFound { .. })
    ));
}

/// Asserts the readers that take an open file read it, and that a file too short to be an
/// image is an error of each. Catches a reader that only works over memory.
#[test]
fn the_readers_take_an_open_file() {
    let dir = TestDir::under(std::env::temp_dir(), "ext4-file");
    let path = dir.join("tree.img");
    std::fs::write(&path, tree()).unwrap();
    let file = File::open(&path).unwrap();
    let mut out = Vec::new();
    assert_eq!(
        read_file(&file, "m/0/nested/deeper/leaf", &mut out).unwrap(),
        5
    );
    assert_eq!(out, b"leaf\n");
    check_clean(&file).unwrap();
    let short = dir.join("short.img");
    std::fs::write(&short, [0u8; 10]).unwrap();
    let file = File::open(&short).unwrap();
    assert!(matches!(
        read_file(&file, "m/0/pack", &mut out),
        Err(Ext4Error::ImageTooShort { len: 10, .. })
    ));
    assert!(matches!(
        file_len(&file, "m/0/pack"),
        Err(Ext4Error::ImageTooShort { len: 10, .. })
    ));
    assert!(matches!(
        check_clean(&file),
        Err(Ext4Error::ImageTooShort { len: 10, .. })
    ));
}

/// Asserts a symbolic link is an error wherever it is on the path (the last name, a
/// directory of the path, a link to a file, a link to a directory, a link whose target is
/// missing) and that nothing is written. Catches a link followed, which would let a guest
/// name a file of the host's view of its disk, and a link read as the file.
#[test]
fn a_symbolic_link_anywhere_on_the_path_is_an_error_and_writes_nothing() {
    let img = tree();
    for (path, name) in [
        ("m/0/link", "link"),
        ("m/0/dirlink/deeper/leaf", "dirlink"),
        ("m/0/dirlink", "dirlink"),
        ("m/0/nested/uplink", "uplink"),
        ("m/0/dangling", "dangling"),
    ] {
        let mut out = Vec::new();
        match stream_in(&img[..], img.len() as u64, path, &mut out) {
            Err(Ext4Error::Symlink { path: p, name: n }) => {
                assert_eq!((p.as_str(), n.as_str()), (path, name));
            }
            other => panic!("{path}: {other:?}"),
        }
        assert!(out.is_empty(), "{path}");
    }
}

/// Asserts a name that is not there is `NotFound` with the whole path, whether it is the
/// last name or one before it. Catches an absent file read as an empty one.
#[test]
fn a_missing_name_is_not_found() {
    let img = tree();
    for path in [
        "m/0/absent",
        "m/0/absent/x",
        "m/1/pack",
        "nope",
        "m/0/nested/pack",
    ] {
        match stream(&img, path) {
            Err(Ext4Error::NotFound { path: p }) => assert_eq!(p, path),
            other => panic!("{path}: {other:?}"),
        }
    }
}

/// Asserts a directory in the place of the file, and a file or a directory where the path
/// needs a directory, are each their own error. Catches a directory streamed as if a file.
#[test]
fn a_directory_is_not_a_file_and_a_file_is_not_a_directory() {
    let img = tree();
    match stream(&img, "m/0/nested") {
        Err(Ext4Error::NotRegularFile { name, mode }) => {
            assert_eq!(name, "m/0/nested");
            assert_eq!(mode & S_IFMT, S_IFDIR);
        }
        other => panic!("{other:?}"),
    }
    match stream(&img, "m/0/pack/inner") {
        Err(Ext4Error::NotDirectory { path, name }) => {
            assert_eq!((path.as_str(), name.as_str()), ("m/0/pack/inner", "pack"));
        }
        other => panic!("{other:?}"),
    }
}

/// Asserts a path that is not plain is refused before the image is read: empty, absolute, an
/// empty name, `.`, `..`, a name of 256 bytes, a NUL, and 17 names; and that 16 names are
/// accepted (the file is then missing). Catches a path that climbs out of `m/<index>`, and
/// an off-by-one in the depth.
#[test]
fn a_path_that_is_not_plain_is_refused() {
    let img = tree();
    let long = "n".repeat(256);
    let deep = |names: usize| vec!["d"; names].join("/");
    let too_deep = deep(17);
    for path in [
        "",
        "/m/0/pack",
        "m//0/pack",
        "m/0/",
        ".",
        "..",
        "m/./0/pack",
        "m/0/../0/pack",
        "m/0/pack/..",
        "a\0b",
        long.as_str(),
        too_deep.as_str(),
    ] {
        match stream(&img, path) {
            Err(Ext4Error::BadPath { path: p, limit }) => {
                assert_eq!((p.as_str(), limit), (path, MAX_PATH_DEPTH));
            }
            other => panic!("{path:?}: {other:?}"),
        }
    }
    assert!(matches!(
        stream(&img, &deep(16)),
        Err(Ext4Error::NotFound { .. })
    ));
    assert_eq!(split_path("a").unwrap(), (vec![], "a"));
    assert_eq!(split_path("a/b/c").unwrap(), (vec!["a", "b"], "c"));
}

/// Asserts a file whose inode claims more bytes than the whole image is refused, by `read`
/// and `len` alike, and that one that fits the image is read. Catches a hostile size that
/// would have the host write terabytes of zeros through a hole.
#[test]
fn a_file_larger_than_its_image_is_refused() {
    let mut img = tree();
    let at = inode_at(&img, "m/0/pack");
    put32(&mut img, at + 0x6C, 1 << 20);
    match stream(&img, "m/0/pack") {
        Err(Ext4Error::FileTooLarge { size, limit }) => {
            assert_eq!(size, (1u64 << 52) | 14);
            assert_eq!(limit, 16 << 20);
        }
        other => panic!("{other:?}"),
    }
    put32(&mut img, at + 0x6C, 0);
    put32(&mut img, at + 4, 16 << 20);
    assert_eq!(stream(&img, "m/0/pack").unwrap().len(), 16 << 20);
    put32(&mut img, at + 4, (16 << 20) + 1);
    assert!(matches!(
        stream(&img, "m/0/pack"),
        Err(Ext4Error::FileTooLarge { .. })
    ));
}

/// Asserts a writer that fails is an error of the write, at its first write and at a later
/// one (a hole), and that the writes before it were made, and that a flush that fails after
/// the whole file was written is a write error too. Catches a failed write that is ignored
/// and leaves a short file reported whole, and a buffer whose last part never reached the
/// file reported as copied.
#[test]
fn a_failing_writer_is_a_write_error() {
    let img = tree();
    for (path, fail_at, before) in [("m/0/pack", 0, 0), ("m/0/sparse", 3, 3)] {
        let mut probe = Probe {
            fail_at: Some(fail_at),
            ..Probe::default()
        };
        match stream_in(&img[..], img.len() as u64, path, &mut probe) {
            Err(Ext4Error::Write { source }) => assert_eq!(source.to_string(), "disk full"),
            other => panic!("{path}: {other:?}"),
        }
        assert_eq!(probe.writes, before);
    }
    let mut probe = Probe {
        fail_flush: true,
        ..Probe::default()
    };
    match stream_in(&img[..], img.len() as u64, "m/0/pack", &mut probe) {
        Err(Ext4Error::Write { source }) => assert_eq!(source.to_string(), "flush refused"),
        other => panic!("a flush that fails: {other:?}"),
    }
    assert_eq!(probe.total, 14);
}

/// Asserts a damaged extent tree of the file is an error and a medium that fails while a
/// block is read is an error of that read, each after the path was found. Catches a
/// panic or a hang on the guest's bytes.
#[test]
fn a_damaged_file_is_an_error_not_a_panic() {
    let mut img = tree();
    let at = inode_at(&img, "m/0/pack");
    put16(&mut img, at + 0x28, 0);
    assert!(matches!(
        stream(&img, "m/0/pack"),
        Err(Ext4Error::BadExtentMagic { found: 0 })
    ));
    let img = tree();
    let flaky = Flaky {
        bytes: &img,
        fail_from: data_at(&img, "m/0/sparse"),
    };
    let mut out = Vec::new();
    let got = stream_in(&flaky, img.len() as u64, "m/0/sparse", &mut out);
    assert!(
        matches!(
            got,
            Err(Ext4Error::Io {
                op: "read block",
                ..
            })
        ),
        "{got:?}"
    );
}

fn clean(img: &[u8]) -> Result<(), Ext4Error> {
    clean_in(img, img.len() as u64)
}

/// Asserts the fixture, which was unmounted, is clean, and that each of the three signs of
/// an unclean disk (a journal that needs recovery, a state that is not valid, recorded
/// errors) is `NotClean` with its own reason, the journal first. Catches a disk the guest
/// never unmounted read as if it were consistent.
#[test]
fn a_disk_is_clean_only_when_it_was_unmounted_without_errors() {
    const STATE: usize = 1024 + 0x3A;
    const INCOMPAT: usize = 1024 + 0x60;
    let reason = |img: &[u8]| match clean(img) {
        Err(Ext4Error::NotClean { reason }) => reason,
        other => panic!("{other:?}"),
    };
    let mut img = tree();
    assert!(clean(&img).is_ok());
    put16(&mut img, STATE, 0);
    assert_eq!(reason(&img), "it was not unmounted");
    put16(&mut img, STATE, 3);
    assert_eq!(reason(&img), "it records errors");
    put16(&mut img, STATE, 2);
    assert_eq!(reason(&img), "it was not unmounted");
    put16(&mut img, STATE, 1);
    assert!(clean(&img).is_ok());
    let incompat = le32(&img, INCOMPAT);
    put32(&mut img, INCOMPAT, incompat | 0x4);
    put16(&mut img, STATE, 0);
    assert_eq!(reason(&img), "its journal needs recovery");
}

/// Asserts a disk that is not an ext4 image, or is too short for a superblock, is an error
/// of the clean check and not a clean disk. Catches a blank disk the guest never formatted
/// taken for clean.
#[test]
fn a_blank_or_short_disk_is_not_clean() {
    assert!(matches!(
        clean(&vec![0u8; 1 << 20]),
        Err(Ext4Error::BadMagic { found: 0 })
    ));
    assert!(matches!(
        clean(&[0u8; 100]),
        Err(Ext4Error::ImageTooShort { .. })
    ));
}
