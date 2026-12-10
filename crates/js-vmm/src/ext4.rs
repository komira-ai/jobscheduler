//! A read-only ext4 reader in safe Rust: the tail of one regular file in the root directory
//! of an ext4 image file ([`tail_of`], [`tail_of_file`]), a whole regular file at a path
//! streamed into a writer ([`read_file`], [`file_len`]), and whether the disk was left
//! clean ([`check_clean`]).
//!
//! On Linux the outputs disk of a VM lease is a block device the guest formatted and wrote
//! (design 2.5). The guest is untrusted, so the host never mounts the disk; the readers
//! read the image file itself and take from it only what the helper needs: the last
//! bytes of `stdout` or `stderr`, and the files the job declared as outputs. Every field
//! they follow is the guest's, so every field is checked: block numbers and lengths against
//! the image's block count, the extent depth, the number of block reads (a whole file adds
//! a share per block it holds), the size of a directory, the depth of a path, the size of a
//! file against the image's own size, and the size of a tail. A path is read from the root
//! one directory at a time; a symbolic link anywhere on it is an error and is never
//! followed. A whole file is written one block at a time, so no file is held in memory. A
//! damaged or hostile image gives an [`Ext4Error`] and never a panic, a loop or a large
//! allocation.
//!
//! What it reads: a superblock with a block size of 1 KiB to 64 KiB; 32-byte or 64-byte
//! (`64bit`) group descriptors; inodes of the extent tree (`extents`) or the legacy block
//! map (direct, single, double and triple indirect); linear directories and `dir_index`
//! hash-tree directories (a hash-tree block starts with an entry that covers the whole
//! block and names no file, so it is read linearly as a block with no entries); the
//! features `filetype`, `flex_bg`, `sparse_super`, `large_file`, `huge_file`,
//! `metadata_csum` and its seed. Checksums are not verified: the reader does not trust
//! the guest either way, and every check it makes is a bound, not a signature. An
//! incompatible feature it does not read (journal recovery, `meta_bg`, inline data,
//! encryption, case folding and others) is refused with [`Ext4Error::UnsupportedIncompat`]
//! naming the feature. Read-only-compatible features (which only restrict writers) are
//! ignored. Holes and preallocated (unwritten) extents read as zeros.
//!
//! Fixtures of the tests (`tests/fixtures/ext4/`, gzip of a raw image), both made with
//! `mke2fs 1.47.2 (1-Jan-2025)`. `ext4.img.gz` is `mkfs.ext4 -F -q -T default -b 4096 -d
//! <dir> ext4.img 16M` (extents, 64-bit descriptors, `metadata_csum`) of a directory
//! holding `stdout` (30 bytes of text), `stderr` (20480 bytes, lines of `line NNNNN:
//! stderr filler text`), `empty` (no bytes), `big` (a sparse 5 MiB file: the text `HEAD`
//! at its start, `TAIL-MARKER` and a newline at its end, a hole between) and `sub/inner`
//! (a directory). `blockmap.img.gz` is `mkfs.ext4 -F -q -T default -b 4096 -O
//! ^extent,^64bit,^metadata_csum -d <dir> blockmap.img 16M` (block-mapped files; `big`
//! reaches the double-indirect level) of a directory holding the same `stdout`, `stderr`
//! and `big`. `tree.img.gz` is `mkfs.ext4 -F -q -T default -b 4096 -d <dir> tree.img 16M` of
//! a directory holding `m/0/pack` (14 bytes of text), `m/0/empty` (no bytes), `m/0/sparse`
//! (a sparse 6 MiB file: `HEAD` at its start, `TAIL` and a newline at its end, a hole
//! between), `m/0/nested/deeper/leaf` (5 bytes of text), and four symbolic links:
//! `m/0/link` to `pack`, `m/0/dirlink` to `nested`, `m/0/nested/uplink` to `../pack` and
//! `m/0/dangling` to `/nonexistent/target`. `dense.img.gz` is `mkfs.ext4 -F -q -T default -b
//! 4096 -O ^extent,^64bit,^metadata_csum -d <dir> dense.img 32M` (block-mapped, as
//! `blockmap.img.gz`) of a directory holding `m/0/dense`, 20 MiB and 123 bytes in which
//! byte `i` is `((i / 4096) * 31 + i % 4096) % 251`: a file with data in every block, which
//! reaches the double-indirect level.

use std::cell::Cell;
use std::fs::File;
use std::io;
use std::os::unix::fs::FileExt;
use std::path::Path;

/// The magic number of an ext4 superblock.
const MAGIC: u16 = 0xEF53;
/// The superblock starts here, whatever the block size is.
const SUPERBLOCK_OFFSET: u64 = 1024;
/// Bytes of the superblock the reader needs.
const SUPERBLOCK_LEN: usize = 1024;
/// The inode of the root directory.
const ROOT_INO: u32 = 2;
/// The largest log2 of the block size over 1 KiB (64 KiB blocks).
const MAX_LOG_BLOCK_SIZE: u32 = 6;
/// The deepest extent tree the kernel makes (a root and five levels).
const MAX_EXTENT_DEPTH: u16 = 5;
/// The magic number of an extent node header.
const EXTENT_MAGIC: u16 = 0xF30A;
/// The largest length of an initialised extent; a longer value marks an unwritten extent.
const MAX_INIT_EXTENT_LEN: u16 = 32768;
/// Most blocks of a directory the reader scans.
const MAX_DIR_BLOCKS: u64 = 512;
/// Block reads allowed for one call before the data blocks of the tail are counted.
const BASE_READS: u64 = 8192;
/// Block reads allowed per block of the answer (the data block and three levels of map).
const READS_PER_TAIL_BLOCK: u64 = 5;
/// The largest tail the reader returns, in bytes.
const MAX_TAIL: usize = 64 << 20;

/// Incompatible features the reader understands: `filetype`, `extents`, `64bit`,
/// `flex_bg` and `csum_seed`.
const SUPPORTED_INCOMPAT: u32 = 0x2 | 0x40 | 0x80 | 0x200 | 0x2000;
/// Names of the incompatible features the reader refuses.
const INCOMPAT_NAMES: &[(u32, &str)] = &[
    (0x1, "compression"),
    (0x4, "needs_recovery"),
    (0x8, "journal_dev"),
    (0x10, "meta_bg"),
    (0x100, "mmp"),
    (0x400, "ea_inode"),
    (0x1000, "dirdata"),
    (0x4000, "large_dir"),
    (0x8000, "inline_data"),
    (0x10000, "encrypt"),
    (0x20000, "casefold"),
];
/// The `64bit` incompatible feature.
const INCOMPAT_64BIT: u32 = 0x80;
/// The incompatible feature a file system has from its mount to its clean unmount: its
/// journal holds work that was not yet written.
const INCOMPAT_RECOVER: u32 = 0x4;
/// `s_state`: the file system was unmounted cleanly.
const STATE_VALID: u16 = 0x1;
/// `s_state`: the kernel recorded errors.
const STATE_ERROR: u16 = 0x2;

/// Inode flag: the block field is an extent tree.
const INODE_EXTENTS_FL: u32 = 0x80000;
/// Inode flag: the data is inside the inode.
const INODE_INLINE_DATA_FL: u32 = 0x1000_0000;
/// Inode flag: the data is encrypted.
const INODE_ENCRYPT_FL: u32 = 0x800;

/// Mask of the file type in an inode's mode.
const S_IFMT: u16 = 0xF000;
/// A directory.
const S_IFDIR: u16 = 0x4000;
/// A regular file.
const S_IFREG: u16 = 0x8000;
/// A symbolic link.
const S_IFLNK: u16 = 0xA000;

/// Why a file of an ext4 image could not be read.
#[derive(Debug, thiserror::Error)]
pub enum Ext4Error {
    /// The image file could not be opened or read.
    #[error("ext4 image: {op}: {source}")]
    Io {
        /// What the reader was doing.
        op: &'static str,
        /// The error of the system.
        source: io::Error,
    },
    /// The file is shorter than the file system it describes.
    #[error("ext4 image holds {len} bytes, the superblock needs {needed}")]
    ImageTooShort {
        /// Bytes the superblock accounts for.
        needed: u64,
        /// Bytes of the file.
        len: u64,
    },
    /// The superblock does not carry the ext4 magic number.
    #[error("ext4 superblock magic is {found:#06x}, not 0xef53")]
    BadMagic {
        /// The value found.
        found: u16,
    },
    /// The block size is outside 1 KiB to 64 KiB.
    #[error("ext4 block size 1024 << {log} is out of range")]
    BadBlockSize {
        /// The `s_log_block_size` field.
        log: u32,
    },
    /// A geometry field of the superblock or a group descriptor is not usable.
    #[error("ext4 geometry: {field} is {value}")]
    BadGeometry {
        /// The field.
        field: &'static str,
        /// Its value.
        value: u64,
    },
    /// The image needs an incompatible feature the reader does not implement.
    #[error("ext4 image needs unsupported incompatible features {flags:#x} ({names})")]
    UnsupportedIncompat {
        /// The refused feature bits.
        flags: u32,
        /// Their names, comma separated.
        names: String,
    },
    /// An inode number is zero or beyond the inode count.
    #[error("ext4 inode {ino} is out of range (inode count {count})")]
    InodeOutOfRange {
        /// The inode number.
        ino: u32,
        /// The number of inodes of the file system.
        count: u32,
    },
    /// A block number is beyond the end of the image.
    #[error("ext4 block {block} is beyond the image's {count} blocks")]
    BlockOutOfRange {
        /// The block number.
        block: u64,
        /// The number of blocks of the file system.
        count: u64,
    },
    /// An extent node does not start with the extent magic number.
    #[error("ext4 extent header magic is {found:#06x}, not 0xf30a")]
    BadExtentMagic {
        /// The value found.
        found: u16,
    },
    /// The extent tree is deeper than the kernel makes.
    #[error("ext4 extent tree depth {depth} is deeper than 5")]
    ExtentTooDeep {
        /// The depth the root claims.
        depth: u16,
    },
    /// An extent node or extent is inconsistent.
    #[error("ext4 extent tree: {reason}")]
    BadExtent {
        /// What is wrong.
        reason: &'static str,
    },
    /// A directory entry is inconsistent.
    #[error("ext4 directory entry at offset {offset}: {reason}")]
    BadDirent {
        /// Offset of the entry in its block.
        offset: usize,
        /// What is wrong.
        reason: &'static str,
    },
    /// A directory is larger than the reader scans.
    #[error("ext4 directory of {size} bytes is larger than {limit}")]
    DirectoryTooLarge {
        /// Size the inode claims.
        size: u64,
        /// The most the reader scans.
        limit: u64,
    },
    /// The inode uses a storage the reader does not implement.
    #[error("ext4 inode flags {flags:#x} are not supported")]
    UnsupportedInode {
        /// The inode flags.
        flags: u32,
    },
    /// The root inode is not a directory.
    #[error("ext4 root inode has mode {mode:#o}, not a directory")]
    RootNotDirectory {
        /// The mode of the root inode.
        mode: u16,
    },
    /// The name is not a file name of the root directory.
    #[error("{name:?} is not a file name")]
    BadName {
        /// The name asked for.
        name: String,
    },
    /// The name exists and is not a regular file.
    #[error("ext4 entry {name:?} has mode {mode:#o}, not a regular file")]
    NotRegularFile {
        /// The name asked for.
        name: String,
        /// The mode of its inode.
        mode: u16,
    },
    /// The image needed more block reads than one call allows.
    #[error("ext4 image needs more than the allowed block reads")]
    TooManyReads,
    /// The tail asked for is larger than the reader returns.
    #[error("ext4 tail of {tail} bytes is larger than {limit}")]
    TailTooLarge {
        /// The tail asked for.
        tail: usize,
        /// The most the reader returns.
        limit: usize,
    },
    /// A path is not made of at most `limit` plain names separated by `/`.
    #[error("{path:?} is not a plain relative path of at most {limit} names")]
    BadPath {
        /// The path asked for.
        path: String,
        /// The most names a path has.
        limit: usize,
    },
    /// A name on the path does not exist.
    #[error("ext4 path {path:?} does not exist")]
    NotFound {
        /// The path asked for.
        path: String,
    },
    /// A name on the path is a symbolic link, which is not followed.
    #[error("ext4 path {path:?}: {name:?} is a symbolic link")]
    Symlink {
        /// The path asked for.
        path: String,
        /// The name that is a link.
        name: String,
    },
    /// A name on the path, before its last, is not a directory.
    #[error("ext4 path {path:?}: {name:?} is not a directory")]
    NotDirectory {
        /// The path asked for.
        path: String,
        /// The name that is not a directory.
        name: String,
    },
    /// The file is larger than the image it is in.
    #[error("ext4 file of {size} bytes is larger than the image's {limit}")]
    FileTooLarge {
        /// The size the inode claims.
        size: u64,
        /// The size of the file system.
        limit: u64,
    },
    /// The writer a file is streamed into failed.
    #[error("writing the file: {source}")]
    Write {
        /// The error of the writer.
        source: io::Error,
    },
    /// The disk was not unmounted cleanly, so what is on it is not what the guest wrote.
    #[error("ext4 disk is not clean: {reason}")]
    NotClean {
        /// What the superblock says.
        reason: &'static str,
    },
}

/// The last `tail` bytes of the regular file `/<name>` in the root directory of the ext4
/// image file `image`, and whether the file is longer than `tail`. A file that does not
/// exist gives `Ok((vec![], false))`. Memory use is the tail plus one block.
///
/// # Errors
/// An [`Ext4Error`] when the image cannot be read, is damaged, needs a feature the reader
/// does not implement, or the name is not a regular file.
pub fn tail_of(image: &Path, name: &str, tail: usize) -> Result<(Vec<u8>, bool), Ext4Error> {
    let file = File::open(image).map_err(io_error("open"))?;
    tail_of_file(&file, name, tail)
}

/// [`tail_of`] over an image file the caller opened (as another user, say).
///
/// # Errors
/// As [`tail_of`], but for the open.
pub fn tail_of_file(file: &File, name: &str, tail: usize) -> Result<(Vec<u8>, bool), Ext4Error> {
    tail_in(file, len_of(file)?, name, tail)
}

/// The error of the call `op` on the image file.
fn io_error(op: &'static str) -> impl Fn(std::io::Error) -> Ext4Error {
    move |source| Ext4Error::Io { op, source }
}

/// The size of the image file.
fn len_of(file: &File) -> Result<u64, Ext4Error> {
    Ok(file.metadata().map_err(io_error("stat"))?.len())
}

/// A place the image is read from at an offset.
trait Source {
    /// Fill `buf` from byte `offset`.
    fn read_into(&self, offset: u64, buf: &mut [u8]) -> io::Result<()>;
}

impl Source for File {
    fn read_into(&self, offset: u64, buf: &mut [u8]) -> io::Result<()> {
        self.read_exact_at(buf, offset)
    }
}

/// [`tail_of`] over any [`Source`] of `len` bytes.
fn tail_in<S: Source + ?Sized>(
    src: &S,
    len: u64,
    name: &str,
    tail: usize,
) -> Result<(Vec<u8>, bool), Ext4Error> {
    if !valid_name(name) {
        return Err(Ext4Error::BadName {
            name: name.to_owned(),
        });
    }
    if tail > MAX_TAIL {
        return Err(Ext4Error::TailTooLarge {
            tail,
            limit: MAX_TAIL,
        });
    }
    let fs = Fs::open(src, len)?;
    let root = fs.root()?;
    let Some(ino) = fs.lookup(&root, name.as_bytes())? else {
        return Ok((Vec::new(), false));
    };
    let file = fs.inode(ino)?;
    if file.mode & S_IFMT != S_IFREG {
        return Err(Ext4Error::NotRegularFile {
            name: name.to_owned(),
            mode: file.mode,
        });
    }
    fs.read_tail(&file, tail)
}

/// Whether `name` is a file name: 1 to 255 bytes, no `/` and no NUL.
fn valid_name(name: &str) -> bool {
    !name.is_empty() && name.len() <= 255 && !name.bytes().any(|b| b == b'/' || b == 0)
}

fn le16(b: &[u8], at: usize) -> u16 {
    u16::from_le_bytes([b[at], b[at + 1]])
}

fn le32(b: &[u8], at: usize) -> u32 {
    u32::from_le_bytes([b[at], b[at + 1], b[at + 2], b[at + 3]])
}

/// The length of a directory entry from its on-disk `rec_len`. A 64 KiB block cannot hold
/// 65536 in 16 bits: 0 means the whole block and the low two bits carry bits 16 and 17.
fn rec_len_from_disk(raw: u16, block_size: usize) -> usize {
    if block_size < 65536 {
        usize::from(raw)
    } else if raw == 0 {
        block_size
    } else {
        usize::from(raw & 0xFFFC) | (usize::from(raw & 3) << 16)
    }
}

/// The names of the feature bits in `flags`, comma separated.
fn incompat_names(flags: u32) -> String {
    let mut names: Vec<String> = INCOMPAT_NAMES
        .iter()
        .filter(|(bit, _)| flags & bit != 0)
        .map(|(_, name)| (*name).to_owned())
        .collect();
    let known = INCOMPAT_NAMES.iter().fold(0, |all, (bit, _)| all | bit);
    if flags & !known != 0 {
        names.push(format!("unknown {:#x}", flags & !known));
    }
    names.join(", ")
}

/// The fields of an inode the reader uses.
struct Inode {
    mode: u16,
    size: u64,
    flags: u32,
    /// The 60 bytes of `i_block`: the extent root or the block map.
    block: [u8; 60],
}

/// The superblock of the `len` bytes of `src`, whose magic number is checked.
fn superblock<S: Source + ?Sized>(src: &S, len: u64) -> Result<[u8; SUPERBLOCK_LEN], Ext4Error> {
    let needed = SUPERBLOCK_OFFSET + SUPERBLOCK_LEN as u64;
    if len < needed {
        return Err(Ext4Error::ImageTooShort { needed, len });
    }
    let mut sb = [0u8; SUPERBLOCK_LEN];
    src.read_into(SUPERBLOCK_OFFSET, &mut sb)
        .map_err(|source| Ext4Error::Io {
            op: "read superblock",
            source,
        })?;
    let magic = le16(&sb, 0x38);
    if magic != MAGIC {
        return Err(Ext4Error::BadMagic { found: magic });
    }
    Ok(sb)
}

/// A checked view of the file system of an image.
struct Fs<'a, S: Source + ?Sized> {
    src: &'a S,
    block_size: u64,
    blocks_count: u64,
    first_data_block: u64,
    inodes_per_group: u64,
    inodes_count: u32,
    inode_size: u64,
    desc_size: u64,
    is_64bit: bool,
    /// Block reads left for this call.
    reads: Cell<u64>,
}

impl<'a, S: Source + ?Sized> Fs<'a, S> {
    /// Read and check the superblock of the `len` bytes of `src`.
    fn open(src: &'a S, len: u64) -> Result<Self, Ext4Error> {
        let sb = superblock(src, len)?;
        let log = le32(&sb, 0x18);
        if log > MAX_LOG_BLOCK_SIZE {
            return Err(Ext4Error::BadBlockSize { log });
        }
        let block_size = 1024u64 << log;
        let incompat = le32(&sb, 0x60);
        if incompat & !SUPPORTED_INCOMPAT != 0 {
            let flags = incompat & !SUPPORTED_INCOMPAT;
            return Err(Ext4Error::UnsupportedIncompat {
                flags,
                names: incompat_names(flags),
            });
        }
        let is_64bit = incompat & INCOMPAT_64BIT != 0;
        let mut blocks_count = u64::from(le32(&sb, 0x4));
        if is_64bit {
            blocks_count |= u64::from(le32(&sb, 0x150)) << 32;
        }
        let needed = blocks_count.saturating_mul(block_size);
        if needed > len {
            return Err(Ext4Error::ImageTooShort { needed, len });
        }
        let geometry = |field, value: u64| Err(Ext4Error::BadGeometry { field, value });
        let first_data_block = u64::from(le32(&sb, 0x14));
        if first_data_block > 1 || first_data_block >= blocks_count {
            return geometry("first data block", first_data_block);
        }
        let blocks_per_group = u64::from(le32(&sb, 0x20));
        if blocks_per_group == 0 || blocks_per_group > block_size * 8 {
            return geometry("blocks per group", blocks_per_group);
        }
        let inodes_per_group = u64::from(le32(&sb, 0x28));
        if inodes_per_group == 0 || inodes_per_group > block_size * 8 {
            return geometry("inodes per group", inodes_per_group);
        }
        let inode_size = if le32(&sb, 0x4C) == 0 {
            128
        } else {
            u64::from(le16(&sb, 0x58))
        };
        if !inode_size.is_power_of_two() || inode_size < 128 || inode_size > block_size {
            return geometry("inode size", inode_size);
        }
        let desc_size = if is_64bit {
            u64::from(le16(&sb, 0xFE))
        } else {
            32
        };
        if !desc_size.is_power_of_two()
            || !(32..=1024).contains(&desc_size)
            || is_64bit != (desc_size >= 64)
        {
            return geometry("group descriptor size", desc_size);
        }
        let group_count = (blocks_count - first_data_block).div_ceil(blocks_per_group);
        let inodes_count = le32(&sb, 0x0);
        if u64::from(inodes_count) > group_count.saturating_mul(inodes_per_group) {
            return geometry("inode count", u64::from(inodes_count));
        }
        Ok(Self {
            src,
            block_size,
            blocks_count,
            first_data_block,
            inodes_per_group,
            inodes_count,
            inode_size,
            desc_size,
            is_64bit,
            reads: Cell::new(BASE_READS),
        })
    }

    /// The root directory's inode.
    fn root(&self) -> Result<Inode, Ext4Error> {
        let root = self.inode(ROOT_INO)?;
        if root.mode & S_IFMT != S_IFDIR {
            return Err(Ext4Error::RootNotDirectory { mode: root.mode });
        }
        Ok(root)
    }

    /// Spend one block read.
    fn spend(&self) -> Result<(), Ext4Error> {
        match self.reads.get().checked_sub(1) {
            Some(left) => {
                self.reads.set(left);
                Ok(())
            }
            None => Err(Ext4Error::TooManyReads),
        }
    }

    /// Read `buf.len()` bytes at `offset` of a region the geometry already bounded.
    fn read(&self, offset: u64, buf: &mut [u8], op: &'static str) -> Result<(), Ext4Error> {
        self.src
            .read_into(offset, buf)
            .map_err(|source| Ext4Error::Io { op, source })
    }

    /// Block `block` of the image.
    fn read_block(&self, block: u64) -> Result<Vec<u8>, Ext4Error> {
        if block >= self.blocks_count {
            return Err(Ext4Error::BlockOutOfRange {
                block,
                count: self.blocks_count,
            });
        }
        self.spend()?;
        let mut buf = vec![0u8; self.block_size as usize];
        self.read(block * self.block_size, &mut buf, "read block")?;
        Ok(buf)
    }

    /// The byte offset of inode `ino`, found through its group descriptor.
    fn inode_pos(&self, ino: u32) -> Result<u64, Ext4Error> {
        if ino == 0 || ino > self.inodes_count {
            return Err(Ext4Error::InodeOutOfRange {
                ino,
                count: self.inodes_count,
            });
        }
        // `open` checked that the inode count fits the groups, so this group exists.
        let index = u64::from(ino - 1);
        let group = index / self.inodes_per_group;
        let image_bytes = self.blocks_count * self.block_size;
        let desc_at = (self.first_data_block + 1) * self.block_size + group * self.desc_size;
        if desc_at + self.desc_size > image_bytes {
            return Err(Ext4Error::BadGeometry {
                field: "group descriptor position",
                value: desc_at,
            });
        }
        let mut desc = [0u8; 64];
        let used = self.desc_size.min(64) as usize;
        self.read(desc_at, &mut desc[..used], "read group descriptor")?;
        let mut table = u64::from(le32(&desc, 0x8));
        if self.is_64bit {
            table |= u64::from(le32(&desc, 0x28)) << 32;
        }
        if table >= self.blocks_count {
            return Err(Ext4Error::BadGeometry {
                field: "inode table block",
                value: table,
            });
        }
        let at = table * self.block_size + (index % self.inodes_per_group) * self.inode_size;
        if at + self.inode_size > image_bytes {
            return Err(Ext4Error::BadGeometry {
                field: "inode position",
                value: at,
            });
        }
        Ok(at)
    }

    /// Inode `ino`.
    fn inode(&self, ino: u32) -> Result<Inode, Ext4Error> {
        let at = self.inode_pos(ino)?;
        let mut raw = [0u8; 128];
        self.read(at, &mut raw, "read inode")?;
        let flags = le32(&raw, 0x20);
        let mode = le16(&raw, 0);
        // The high half of the size of a directory is another field in old file systems;
        // only a regular file uses it.
        let high = if mode & S_IFMT == S_IFREG {
            u64::from(le32(&raw, 0x6C)) << 32
        } else {
            0
        };
        let mut block = [0u8; 60];
        block.copy_from_slice(&raw[0x28..0x28 + 60]);
        Ok(Inode {
            mode,
            size: u64::from(le32(&raw, 4)) | high,
            flags,
            block,
        })
    }

    /// The physical block of logical block `logical` of `inode`; `None` for a hole.
    fn map(&self, inode: &Inode, logical: u64) -> Result<Option<u64>, Ext4Error> {
        if inode.flags & (INODE_INLINE_DATA_FL | INODE_ENCRYPT_FL) != 0 {
            return Err(Ext4Error::UnsupportedInode { flags: inode.flags });
        }
        if inode.flags & INODE_EXTENTS_FL != 0 {
            self.map_extent(&inode.block, logical)
        } else {
            self.map_block(&inode.block, logical)
        }
    }

    /// Walk the extent tree whose root is `root` to logical block `logical`.
    fn map_extent(&self, root: &[u8; 60], logical: u64) -> Result<Option<u64>, Ext4Error> {
        let Ok(logical) = u32::try_from(logical) else {
            return Ok(None);
        };
        let mut node = root.to_vec();
        let mut expected: Option<u16> = None;
        loop {
            let magic = le16(&node, 0);
            if magic != EXTENT_MAGIC {
                return Err(Ext4Error::BadExtentMagic { found: magic });
            }
            let entries = usize::from(le16(&node, 2));
            let max = usize::from(le16(&node, 4));
            let depth = le16(&node, 6);
            match expected {
                None if depth > MAX_EXTENT_DEPTH => return Err(Ext4Error::ExtentTooDeep { depth }),
                Some(want) if depth != want => {
                    return Err(Ext4Error::BadExtent {
                        reason: "node depth does not follow its parent",
                    });
                }
                _ => {}
            }
            if entries > max || max > (node.len() - 12) / 12 {
                return Err(Ext4Error::BadExtent {
                    reason: "node entry count is beyond its size",
                });
            }
            let entry = |i: usize| &node[12 + i * 12..24 + i * 12];
            if depth == 0 {
                for i in 0..entries {
                    let e = entry(i);
                    let first = le32(e, 0);
                    let raw = le16(e, 4);
                    if raw == 0 {
                        return Err(Ext4Error::BadExtent {
                            reason: "extent of length 0",
                        });
                    }
                    let written = raw <= MAX_INIT_EXTENT_LEN;
                    let length = u64::from(if written {
                        raw
                    } else {
                        raw - MAX_INIT_EXTENT_LEN
                    });
                    let start = (u64::from(le16(e, 6)) << 32) | u64::from(le32(e, 8));
                    if start + length > self.blocks_count {
                        return Err(Ext4Error::BlockOutOfRange {
                            block: start + length - 1,
                            count: self.blocks_count,
                        });
                    }
                    let at = u64::from(logical).wrapping_sub(u64::from(first));
                    if logical >= first && at < length {
                        return Ok(written.then_some(start + at));
                    }
                }
                return Ok(None);
            }
            let mut child: Option<(u32, u64)> = None;
            for i in 0..entries {
                let e = entry(i);
                let first = le32(e, 0);
                if first <= logical && child.is_none_or(|(best, _)| first >= best) {
                    child = Some((first, u64::from(le32(e, 4)) | (u64::from(le16(e, 8)) << 32)));
                }
            }
            let Some((_, leaf)) = child else {
                return Ok(None);
            };
            node = self.read_block(leaf)?;
            expected = Some(depth - 1);
        }
    }

    /// Look logical block `logical` up in the legacy block map `map`.
    fn map_block(&self, map: &[u8; 60], logical: u64) -> Result<Option<u64>, Ext4Error> {
        let per = self.block_size / 4;
        let slot = |i: usize| u64::from(le32(map, i * 4));
        if logical < 12 {
            return Ok(Some(slot(logical as usize)).filter(|b| *b != 0));
        }
        let rest = logical - 12;
        if rest < per {
            return self.indirect(slot(12), &[rest]);
        }
        let rest = rest - per;
        if rest < per * per {
            return self.indirect(slot(13), &[rest / per, rest % per]);
        }
        let rest = rest - per * per;
        if rest < per * per * per {
            return self.indirect(
                slot(14),
                &[rest / (per * per), (rest / per) % per, rest % per],
            );
        }
        Ok(None)
    }

    /// Follow `path` through blocks of block numbers starting at block `first`.
    fn indirect(&self, first: u64, path: &[u64]) -> Result<Option<u64>, Ext4Error> {
        let mut block = first;
        for &index in path {
            if block == 0 {
                return Ok(None);
            }
            let numbers = self.read_block(block)?;
            block = u64::from(le32(&numbers, index as usize * 4));
        }
        Ok(Some(block).filter(|b| *b != 0))
    }

    /// The inode number of `name` in the directory `dir`, if it has one.
    fn lookup(&self, dir: &Inode, name: &[u8]) -> Result<Option<u32>, Ext4Error> {
        let limit = MAX_DIR_BLOCKS * self.block_size;
        if dir.size > limit {
            return Err(Ext4Error::DirectoryTooLarge {
                size: dir.size,
                limit,
            });
        }
        for logical in 0..dir.size.div_ceil(self.block_size) {
            let Some(block) = self.map(dir, logical)? else {
                continue;
            };
            let data = self.read_block(block)?;
            if let Some(ino) = scan_block(&data, name)? {
                return Ok(Some(ino));
            }
        }
        Ok(None)
    }

    /// The last `tail` bytes of the regular file `file`.
    fn read_tail(&self, file: &Inode, tail: usize) -> Result<(Vec<u8>, bool), Ext4Error> {
        let wanted = (tail as u64).min(file.size);
        let truncated = file.size > wanted;
        let mut out = Vec::with_capacity(wanted as usize);
        if wanted == 0 {
            return Ok((out, truncated));
        }
        let start = file.size - wanted;
        let first = start / self.block_size;
        let last = (file.size - 1) / self.block_size;
        self.reads
            .set(self.reads.get() + (last - first + 1) * READS_PER_TAIL_BLOCK);
        for logical in first..=last {
            let block_start = logical * self.block_size;
            let from = (start.max(block_start) - block_start) as usize;
            let to = (file.size.min(block_start + self.block_size) - block_start) as usize;
            match self.map(file, logical)? {
                Some(block) => out.extend_from_slice(&self.read_block(block)?[from..to]),
                None => out.resize(out.len() + (to - from), 0),
            }
        }
        Ok((out, truncated))
    }
}

/// The inode of `name` among the entries of one directory block, `None` when it has none.
fn scan_block(block: &[u8], name: &[u8]) -> Result<Option<u32>, Ext4Error> {
    let bad = |offset, reason| Err(Ext4Error::BadDirent { offset, reason });
    let mut at = 0;
    while at < block.len() {
        if block.len() - at < 8 {
            return bad(at, "entry header runs past the block");
        }
        let ino = le32(block, at);
        let rec_len = rec_len_from_disk(le16(block, at + 4), block.len());
        let name_len = usize::from(block[at + 6]);
        if rec_len < 8 || !rec_len.is_multiple_of(4) {
            return bad(at, "record length is not a multiple of 4 of at least 8");
        }
        if rec_len > block.len() - at {
            return bad(at, "record runs past the block");
        }
        if 8 + name_len > rec_len {
            return bad(at, "name runs past the record");
        }
        if ino != 0 && block[at + 8..at + 8 + name_len] == *name {
            return Ok(Some(ino));
        }
        at += rec_len;
    }
    Ok(None)
}

#[path = "ext4_file.rs"]
mod file;
pub use file::{MAX_PATH_DEPTH, check_clean, file_len, read_file, split_path};

#[cfg(test)]
#[path = "ext4_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "ext4_file_tests.rs"]
pub(crate) mod file_tests;
