//! The whole-file half of the ext4 reader ([`crate::ext4`]): a regular file at a path of the
//! image streamed into a writer, its size, and whether the disk was left clean.

use std::fs::File;
use std::io::Write;

use super::{
    Ext4Error, Fs, INCOMPAT_RECOVER, Inode, S_IFDIR, S_IFLNK, S_IFMT, S_IFREG, STATE_ERROR,
    STATE_VALID, Source, le16, le32, len_of, superblock, valid_name,
};

/// The most names a path has: the directories of an output and its file name.
pub const MAX_PATH_DEPTH: usize = 16;

/// Block reads allowed for each block of a whole file, on top of the call's base: the data
/// block and the levels of the map above it.
const READS_PER_FILE_BLOCK: u64 = 5;

/// The directories of a path below the root, then the name of its last entry.
///
/// # Errors
/// [`Ext4Error::BadPath`]: the path is empty, has more than [`MAX_PATH_DEPTH`] names, or has
/// a name that is empty, `.`, `..`, over 255 bytes or holds a NUL.
pub fn split_path(path: &str) -> Result<(Vec<&str>, &str), Ext4Error> {
    let (dirs, name) = match path.rsplit_once('/') {
        Some((dirs, name)) => (dirs.split('/').collect(), name),
        None => (Vec::new(), path),
    };
    let plain = |n: &str| valid_name(n) && n != "." && n != "..";
    if dirs.len() >= MAX_PATH_DEPTH || !dirs.iter().all(|n| plain(n)) || !plain(name) {
        return Err(Ext4Error::BadPath {
            path: path.to_owned(),
            limit: MAX_PATH_DEPTH,
        });
    }
    Ok((dirs, name))
}

/// The entry `name` of the directory `dir`, which is not a symbolic link.
fn child<S: Source + ?Sized>(
    fs: &Fs<'_, S>,
    dir: &Inode,
    name: &str,
    path: &str,
) -> Result<Inode, Ext4Error> {
    let found = fs.lookup(dir, name.as_bytes())?;
    let ino = found.ok_or_else(|| Ext4Error::NotFound {
        path: path.to_owned(),
    })?;
    let inode = fs.inode(ino)?;
    if inode.mode & S_IFMT == S_IFLNK {
        return Err(Ext4Error::Symlink {
            path: path.to_owned(),
            name: name.to_owned(),
        });
    }
    Ok(inode)
}

/// The inode of the regular file at `path`, found from the root without following a link.
fn locate<S: Source + ?Sized>(fs: &Fs<'_, S>, path: &str) -> Result<Inode, Ext4Error> {
    let (dirs, name) = split_path(path)?;
    let mut dir = fs.root()?;
    for dir_name in dirs {
        dir = child(fs, &dir, dir_name, path)?;
        if dir.mode & S_IFMT != S_IFDIR {
            return Err(Ext4Error::NotDirectory {
                path: path.to_owned(),
                name: dir_name.to_owned(),
            });
        }
    }
    let file = child(fs, &dir, name, path)?;
    if file.mode & S_IFMT != S_IFREG {
        return Err(Ext4Error::NotRegularFile {
            name: path.to_owned(),
            mode: file.mode,
        });
    }
    Ok(file)
}

/// The file at `path` and the file system it is in. A file larger than its file system is
/// refused: the size is the guest's, and the file is read through its holes.
fn open_file<'a, S: Source + ?Sized>(
    src: &'a S,
    len: u64,
    path: &str,
) -> Result<(Fs<'a, S>, Inode), Ext4Error> {
    let fs = Fs::open(src, len)?;
    let file = locate(&fs, path)?;
    let limit = fs.blocks_count * fs.block_size;
    if file.size > limit {
        return Err(Ext4Error::FileTooLarge {
            size: file.size,
            limit,
        });
    }
    Ok((fs, file))
}

/// The size of the regular file at `path` (names separated by `/`, each a directory but the
/// last) of the ext4 image `image`.
///
/// # Errors
/// An [`Ext4Error`] when the image cannot be read or is damaged, the path is not a plain
/// path, a name on it is missing or is a link, a name before the last is not a directory,
/// the last is not a regular file, or the file is larger than the image.
pub fn file_len(image: &File, path: &str) -> Result<u64, Ext4Error> {
    let (_, file) = open_file(image, len_of(image)?, path)?;
    Ok(file.size)
}

/// Writes the regular file at `path` of the ext4 image `image` to `out`, one block at a
/// time, flushes `out`, and returns its size. Holes read as zeros. The reader holds one
/// block, not the file. `out` may hold part of the file when this fails.
///
/// # Errors
/// As [`file_len`], or [`Ext4Error::Write`] when a write or the flush of `out` fails.
pub fn read_file(image: &File, path: &str, out: &mut dyn Write) -> Result<u64, Ext4Error> {
    stream_in(image, len_of(image)?, path, out)
}

/// [`read_file`] over any [`Source`] of `len` bytes.
pub(super) fn stream_in<S: Source + ?Sized>(
    src: &S,
    len: u64,
    path: &str,
    out: &mut dyn Write,
) -> Result<u64, Ext4Error> {
    let (fs, file) = open_file(src, len, path)?;
    let blocks = file.size.div_ceil(fs.block_size);
    fs.reads.set(fs.reads.get() + blocks * READS_PER_FILE_BLOCK);
    let zeros = vec![0u8; fs.block_size as usize];
    for logical in 0..blocks {
        let want = (file.size - logical * fs.block_size).min(fs.block_size) as usize;
        let written = match fs.map(&file, logical)? {
            Some(block) => out.write_all(&fs.read_block(block)?[..want]),
            None => out.write_all(&zeros[..want]),
        };
        written.map_err(write_failed)?;
    }
    out.flush().map_err(write_failed)?;
    Ok(file.size)
}

/// The error of a write to the writer a file is streamed into.
fn write_failed(source: std::io::Error) -> Ext4Error {
    Ext4Error::Write { source }
}

/// Whether the ext4 image `image` was left as a file system is left by an unmount: its
/// journal needs no recovery, it is marked valid, and it records no errors.
///
/// # Errors
/// [`Ext4Error::NotClean`] naming what the superblock says, or another [`Ext4Error`] when
/// the superblock cannot be read.
pub fn check_clean(image: &File) -> Result<(), Ext4Error> {
    clean_in(image, len_of(image)?)
}

/// [`check_clean`] over any [`Source`] of `len` bytes.
pub(super) fn clean_in<S: Source + ?Sized>(src: &S, len: u64) -> Result<(), Ext4Error> {
    let sb = superblock(src, len)?;
    let state = le16(&sb, 0x3A);
    let not_clean = |reason| Err(Ext4Error::NotClean { reason });
    if le32(&sb, 0x60) & INCOMPAT_RECOVER != 0 {
        return not_clean("its journal needs recovery");
    }
    if state & STATE_VALID == 0 {
        return not_clean("it was not unmounted");
    }
    if state & STATE_ERROR != 0 {
        return not_clean("it records errors");
    }
    Ok(())
}
