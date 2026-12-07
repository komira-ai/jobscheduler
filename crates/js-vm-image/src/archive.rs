//! Archives into a [`Tree`]: a Debian package's data ([`deb_data`]), and the entries of a tar
//! archive ([`add_tar`]), compressed with gzip, xz or zstd or not at all ([`decompress`]).
//!
//! A Debian package of Ubuntu 24.04 may still put a file under `/lib`, `/bin`, `/sbin` or
//! `/lib64`, which are links into `/usr` on the system it installs to. [`How::merged_usr`] puts
//! such an entry where the link leads (`usr/lib/...`), so an entry never goes through a link.
//! [`How::relative_links`] rewrites an absolute link target as one relative to the link, so a
//! tree used as a toolchain's root (a sysroot) holds no link that leaves it.

use std::io::Read as _;

use tar::{Archive, EntryType};

use crate::tree::{Kind, Node, Policy, Tree, normal, parent};
use crate::{Error, io};

/// The top directories of the merged `/usr`: each is a link to `usr/<the same name>`.
pub const MERGED: [&str; 4] = ["bin", "lib", "lib64", "sbin"];

/// How an archive's entries go into a tree.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct How {
    /// What a second entry for a path does.
    pub policy: Policy,
    /// Whether an entry under a top directory of [`MERGED`] goes under `usr/` instead.
    pub merged_usr: bool,
    /// Whether an absolute link target becomes relative to the link.
    pub relative_links: bool,
}

/// `path` under `usr/` when its first part is one of [`MERGED`], else `path`.
#[must_use]
pub fn merged(path: &str) -> String {
    let first = path.split('/').next().unwrap_or_default();
    if MERGED.contains(&first) {
        format!("usr/{path}")
    } else {
        path.to_owned()
    }
}

/// The target, relative to the link at `link` (a path of the tree), of the tree's path
/// `target`.
#[must_use]
pub fn relative(link: &str, target: &str) -> String {
    let from: Vec<&str> = parent(link).split('/').filter(|p| !p.is_empty()).collect();
    let to: Vec<&str> = target.split('/').filter(|p| !p.is_empty()).collect();
    let common = from.iter().zip(&to).take_while(|(a, b)| a == b).count();
    let mut parts = vec![".."; from.len() - common];
    parts.extend(&to[common..]);
    if parts.is_empty() {
        ".".to_owned()
    } else {
        parts.join("/")
    }
}

/// The members of an `ar` archive (a Debian package): name and bytes, in order.
///
/// # Errors
///
/// [`Error::Malformed`] naming `what` when `bytes` is not an `ar` archive or a member header
/// is cut short or malformed.
pub fn ar_members<'a>(what: &str, bytes: &'a [u8]) -> Result<Vec<(String, &'a [u8])>, Error> {
    let bad = |why: String| Error::Malformed {
        what: what.to_owned(),
        why,
    };
    let mut rest = bytes
        .strip_prefix(b"!<arch>\n")
        .ok_or_else(|| bad("not an ar archive".to_owned()))?;
    let mut out = Vec::new();
    while !rest.is_empty() {
        let (head, body) = rest.split_at_checked(60).ok_or_else(|| {
            bad(format!(
                "a member header is cut short after {} members",
                out.len()
            ))
        })?;
        let field = |range: std::ops::Range<usize>| {
            std::str::from_utf8(&head[range])
                .map_err(|_| bad("a member header is not text".to_owned()))
        };
        let name = field(0..16)?.trim_end().trim_end_matches('/').to_owned();
        let size: usize = field(48..58)?
            .trim()
            .parse()
            .map_err(|_| bad(format!("member {name:?} has no size")))?;
        if &head[58..] != b"`\n" {
            return Err(bad(format!("member {name:?} has a malformed header")));
        }
        let data = body
            .get(..size)
            .ok_or_else(|| bad(format!("member {name:?} is cut short")))?;
        out.push((name, data));
        rest = body.get(size + size % 2..).unwrap_or_default();
    }
    Ok(out)
}

/// `bytes` decompressed by the format its `name`'s ending says: `.gz`, `.xz`, `.zst`, or none
/// (`.tar`).
///
/// # Errors
///
/// [`Error::Malformed`] naming `name` when the ending is another or the bytes do not
/// decompress.
pub fn decompress(name: &str, bytes: &[u8]) -> Result<Vec<u8>, Error> {
    let bad = |why: String| Error::Malformed {
        what: name.to_owned(),
        why,
    };
    let mut out = Vec::new();
    if name.ends_with(".tar") {
        out.extend_from_slice(bytes);
    } else if name.ends_with(".gz") {
        flate2::read::MultiGzDecoder::new(bytes)
            .read_to_end(&mut out)
            .map_err(|e| bad(format!("not gzip: {e}")))?;
    } else if name.ends_with(".xz") {
        lzma_rs::xz_decompress(&mut &bytes[..], &mut out)
            .map_err(|e| bad(format!("not xz: {e}")))?;
    } else if name.ends_with(".zst") {
        ruzstd::decoding::StreamingDecoder::new(bytes)
            .map_err(|e| bad(format!("not zstd: {e}")))?
            .read_to_end(&mut out)
            .map_err(|e| bad(format!("not zstd: {e}")))?;
    } else {
        return Err(bad("not .tar, .gz, .xz or .zst".to_owned()));
    }
    Ok(out)
}

/// The tar archive of a Debian package's files: its `data.tar*` member, decompressed.
///
/// # Errors
///
/// [`Error::Malformed`] naming `what` when `deb` is not a package or has no data member.
pub fn deb_data(what: &str, deb: &[u8]) -> Result<Vec<u8>, Error> {
    let members = ar_members(what, deb)?;
    let (name, data) = members
        .iter()
        .find(|(name, _)| name.starts_with("data.tar"))
        .ok_or_else(|| Error::Malformed {
            what: what.to_owned(),
            why: "no data.tar member".to_owned(),
        })?;
    decompress(&format!("{what}: {name}"), data)
}

/// Adds every entry of the tar archive `tar` (called `what`) to `tree` as `how` says. Returns
/// how many entries it added.
///
/// # Errors
///
/// [`Error::Malformed`] naming the entry when it cannot be read, is of a kind a tree does not
/// hold (anything but a directory, a file, a link, a device or a pipe), its path is not UTF-8
/// or holds `..`, or the tree refuses it.
pub fn add_tar(tree: &mut Tree, what: &str, tar: &[u8], how: How) -> Result<usize, Error> {
    let bad = |why: String| Error::Malformed {
        what: what.to_owned(),
        why,
    };
    // The entry an error of the archive's reader is about; the reader names the field.
    let index = std::cell::Cell::new(0_usize);
    let unreadable = |e: std::io::Error| bad(format!("entry {}: {e}", index.get()));
    let mut archive = Archive::new(tar);
    for entry in archive.entries().map_err(unreadable)? {
        let mut entry = entry.map_err(unreadable)?;
        let Ok(raw) = std::str::from_utf8(&entry.path_bytes()).map(str::to_owned) else {
            return Err(bad(format!("entry {}: its path is not UTF-8", index.get())));
        };
        let at = |why: String| bad(format!("{raw}: {why}"));
        let path = place(&normal(&raw)?, how);
        if how.merged_usr && path.starts_with("usr/") && !tree.nodes().contains_key("usr") {
            // A package that ships `./lib` and no `./usr/`: the directory it merges into.
            let mut usr = Node::root_owned(Kind::Dir, 0o755);
            usr.mtime = crate::MTIME;
            tree.add("usr", usr, &mut std::io::empty(), Policy::Keep)?;
        }
        let kind = match entry.header().entry_type() {
            EntryType::Regular | EntryType::Continuous => Kind::File,
            EntryType::Directory => Kind::Dir,
            EntryType::Symlink => {
                let target = link_target(&entry).map_err(at)?;
                if how.relative_links && target.starts_with('/') {
                    Kind::Symlink(relative(&path, &place(&normal(&target)?, how)))
                } else {
                    Kind::Symlink(target)
                }
            }
            EntryType::Link => {
                Kind::HardLink(place(&normal(&link_target(&entry).map_err(at)?)?, how))
            }
            EntryType::Char => {
                let (major, minor) = device(entry.header()).map_err(unreadable)?;
                Kind::Char { major, minor }
            }
            EntryType::Block => {
                let (major, minor) = device(entry.header()).map_err(unreadable)?;
                Kind::Block { major, minor }
            }
            EntryType::Fifo => Kind::Fifo,
            other => {
                return Err(at(format!(
                    "an entry of type {other:?}, which a tree does not hold"
                )));
            }
        };
        let (mode, uid, gid, mtime) = numbers(entry.header()).map_err(unreadable)?;
        let Ok(uid) = u32::try_from(uid) else {
            return Err(at(format!("owner {uid} is too large")));
        };
        let Ok(gid) = u32::try_from(gid) else {
            return Err(at(format!("group {gid} is too large")));
        };
        let mut xattrs = Vec::new();
        if let Some(pax) = entry.pax_extensions().map_err(unreadable)? {
            for ext in pax {
                let ext = ext.map_err(unreadable)?;
                if let Some(name) = ext.key_bytes().strip_prefix(b"SCHILY.xattr.") {
                    let Ok(name) = std::str::from_utf8(name) else {
                        return Err(at(
                            "the name of an extended attribute is not UTF-8".to_owned()
                        ));
                    };
                    xattrs.push((name.to_owned(), ext.value_bytes().to_vec()));
                }
            }
        }
        let node = Node {
            kind,
            mode: mode & 0o7777,
            uid,
            gid,
            mtime,
            xattrs,
        };
        tree.add(&path, node, &mut entry, how.policy)?;
        index.set(index.get() + 1);
    }
    Ok(index.get())
}

/// The target a link entry names.
fn link_target<R: std::io::Read>(entry: &tar::Entry<'_, R>) -> Result<String, String> {
    let Some(name) = entry.link_name_bytes() else {
        return Err("a link names no target".to_owned());
    };
    let Ok(name) = std::str::from_utf8(&name) else {
        return Err("its link target is not UTF-8".to_owned());
    };
    Ok(name.to_owned())
}

/// A device entry's major and minor numbers (0 in a header with no field for them).
fn device(header: &tar::Header) -> std::io::Result<(u32, u32)> {
    let major = header.device_major()?.unwrap_or_default();
    let minor = header.device_minor()?.unwrap_or_default();
    Ok((major, minor))
}

/// An entry's mode, owner, group and time.
fn numbers(header: &tar::Header) -> std::io::Result<(u32, u64, u64, u64)> {
    Ok((
        header.mode()?,
        header.uid()?,
        header.gid()?,
        header.mtime()?,
    ))
}

/// Where an archive's path goes in the tree.
fn place(path: &str, how: How) -> String {
    if how.merged_usr {
        merged(path)
    } else {
        path.to_owned()
    }
}

/// Adds the files of the Debian package `deb` (called `what`) to `tree` as `how` says, and
/// returns how many entries it added.
///
/// # Errors
///
/// As [`deb_data`] and [`add_tar`].
pub fn add_deb(tree: &mut Tree, what: &str, deb: &[u8], how: How) -> Result<usize, Error> {
    let data = deb_data(what, deb)?;
    add_tar(tree, what, &data, how)
}

/// Reads the file at `path` whole.
///
/// # Errors
///
/// [`Error::Io`] when it cannot be read.
pub fn read(path: &std::path::Path) -> Result<Vec<u8>, Error> {
    std::fs::read(path).map_err(io(format!("read {}", path.display())))
}

#[cfg(test)]
pub(crate) mod tests {
    use std::fs;
    use std::io::Write as _;

    use js_testkit::dir::TestDir;
    use tar::{Builder, Header};

    use super::*;

    /// One entry for [`tar_of`]: path, type, mode, uid, gid, link target or bytes, and pax
    /// records.
    pub(crate) struct E<'a> {
        pub path: &'a str,
        pub kind: EntryType,
        pub mode: u32,
        pub owner: (u64, u64),
        pub data: &'a [u8],
        pub pax: &'a [(&'a str, &'a [u8])],
    }

    /// A tar archive of `entries`, in order.
    pub(crate) fn tar_of(entries: &[E<'_>]) -> Vec<u8> {
        let mut b = Builder::new(Vec::new());
        for e in entries {
            if !e.pax.is_empty() {
                b.append_pax_extensions(e.pax.iter().copied()).expect("pax");
            }
            let mut h = Header::new_ustar();
            h.set_entry_type(e.kind);
            h.set_mode(e.mode);
            h.set_uid(e.owner.0);
            h.set_gid(e.owner.1);
            h.set_mtime(1_788_220_800);
            match e.kind {
                EntryType::Symlink | EntryType::Link => {
                    h.set_size(0);
                    b.append_link(&mut h, e.path, std::str::from_utf8(e.data).expect("utf-8"))
                        .expect("link");
                }
                EntryType::Char | EntryType::Block => {
                    h.set_size(0);
                    h.set_device_major(u32::from(e.data[0])).expect("major");
                    h.set_device_minor(u32::from(e.data[1])).expect("minor");
                    h.set_path(e.path).expect("path");
                    h.set_cksum();
                    b.append(&h, &[][..]).expect("device");
                }
                _ => {
                    // The name as given, `..` included (set_path refuses it), to test the refusal.
                    h.set_size(e.data.len() as u64);
                    h.as_old_mut().name[..e.path.len()].copy_from_slice(e.path.as_bytes());
                    h.set_cksum();
                    b.append(&h, e.data).expect("data");
                }
            }
        }
        b.into_inner().expect("tar")
    }

    /// An `ar` archive of `members`.
    pub(crate) fn ar_of(members: &[(&str, &[u8])]) -> Vec<u8> {
        let mut out = b"!<arch>\n".to_vec();
        for (name, data) in members {
            writeln!(
                out,
                "{:<16}{:<12}{:<6}{:<6}{:<8}{:<10}`",
                format!("{name}/"),
                0,
                0,
                0,
                100_644,
                data.len()
            )
            .expect("header");
            out.extend_from_slice(data);
            if data.len() % 2 == 1 {
                out.push(b'\n');
            }
        }
        out
    }

    /// A Debian package whose data is `tar`, zstd-compressed.
    pub(crate) fn deb_of(tar: &[u8]) -> Vec<u8> {
        let data =
            ruzstd::encoding::compress_to_vec(tar, ruzstd::encoding::CompressionLevel::Fastest);
        ar_of(&[
            ("debian-binary", b"2.0\n"),
            ("control.tar.zst", b"x"),
            ("data.tar.zst", &data),
        ])
    }

    fn e<'a>(path: &'a str, kind: EntryType, data: &'a [u8]) -> E<'a> {
        E {
            path,
            kind,
            mode: 0o755,
            owner: (0, 0),
            data,
            pax: &[],
        }
    }

    const DEB: How = How {
        policy: Policy::Keep,
        merged_usr: true,
        relative_links: true,
    };

    const ROOT: How = How {
        policy: Policy::Keep,
        merged_usr: false,
        relative_links: false,
    };

    /// Catches a merge that moves a path whose first part only starts like a merged directory,
    /// and a relative target that climbs too far or not far enough.
    #[test]
    fn merged_and_relative_paths() {
        assert_eq!(
            merged("lib/x86_64-linux-gnu/libc.so.6"),
            "usr/lib/x86_64-linux-gnu/libc.so.6"
        );
        assert_eq!(merged("lib64"), "usr/lib64");
        assert_eq!(merged("library/x"), "library/x");
        assert_eq!(merged(""), "");
        assert_eq!(
            relative(
                "usr/lib64/ld-linux-x86-64.so.2",
                "usr/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2"
            ),
            "../lib/x86_64-linux-gnu/ld-linux-x86-64.so.2"
        );
        assert_eq!(relative("usr/bin/cc", "usr/bin/gcc"), "gcc");
        assert_eq!(relative("lib", "usr/lib"), "usr/lib");
        assert_eq!(relative("a/b/c", "a"), "..");
        assert_eq!(relative("a/b", "a"), ".");
    }

    /// Catches a reader that loses a member, keeps the name's `/`, or misreads an odd-length
    /// member's padding, and one that takes a damaged archive.
    #[test]
    fn ar_members_reads_each_member_and_refuses_damage() {
        let ar = ar_of(&[("a", b"odd"), ("bb", b"even")]);
        let got = ar_members("p", &ar).expect("members");
        assert_eq!(
            got,
            vec![
                ("a".to_owned(), &b"odd"[..]),
                ("bb".to_owned(), &b"even"[..])
            ]
        );
        let cases: [(&[u8], &str); 5] = [
            (b"not ar", "p: not an ar archive"),
            (&ar[..30], "p: a member header is cut short after 0 members"),
            (&ar[..70], "p: member \"a\" is cut short"),
            (
                b"!<arch>\na/              0           0     0     100644  xx        `\n",
                "p: member \"a\" has no size",
            ),
            (
                b"!<arch>\na/              0           0     0     100644  0         ``",
                "p: member \"a\" has a malformed header",
            ),
        ];
        for (bytes, want) in cases {
            assert_eq!(ar_members("p", bytes).expect_err(want).to_string(), want);
        }
        let mut bad = ar.clone();
        bad[8] = 0xff;
        assert_eq!(
            ar_members("p", &bad).expect_err("utf-8").to_string(),
            "p: a member header is not text"
        );
    }

    /// Catches a format chosen by anything but the name's ending, and damaged bytes passed on.
    #[test]
    fn decompress_by_the_ending() {
        let plain = b"tar bytes".to_vec();
        let mut gz = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
        gz.write_all(&plain).expect("gz");
        let gz = gz.finish().expect("gz");
        let mut xz = Vec::new();
        lzma_rs::xz_compress(&mut &plain[..], &mut xz).expect("xz");
        let zst = ruzstd::encoding::compress_to_vec(
            &plain[..],
            ruzstd::encoding::CompressionLevel::Fastest,
        );
        for (name, bytes) in [
            ("x.tar", &plain),
            ("x.tar.gz", &gz),
            ("x.tar.xz", &xz),
            ("x.tar.zst", &zst),
        ] {
            assert_eq!(decompress(name, bytes).expect(name), plain, "{name}");
        }
        for (name, want) in [
            ("x.tar.gz", "x.tar.gz: not gzip: "),
            ("x.tar.xz", "x.tar.xz: not xz: "),
            ("x.tar.zst", "x.tar.zst: not zstd: "),
            ("x.tar.bz2", "x.tar.bz2: not .tar, .gz, .xz or .zst"),
        ] {
            let err = decompress(name, b"garbage").expect_err(name);
            assert!(err.to_string().starts_with(want), "{err}");
        }
        let cut = &zst[..zst.len() - 3];
        let err = decompress("x.zst", cut).expect_err("cut");
        assert!(err.to_string().starts_with("x.zst: not zstd: "), "{err}");
    }

    /// Catches a package whose data member is missed, and one with none that is taken as empty.
    #[test]
    fn deb_data_is_the_data_member() {
        let tar = tar_of(&[e("./usr/", EntryType::Directory, b"")]);
        assert_eq!(deb_data("p", &deb_of(&tar)).expect("data"), tar);
        let err = deb_data("p", &ar_of(&[("debian-binary", b"2.0\n")])).expect_err("none");
        assert_eq!(err.to_string(), "p: no data.tar member");
    }

    /// Catches a package's entries put through a merged link, an absolute link left absolute in
    /// a sysroot, a hard link to the unmerged path, and a device, owner, mode or attribute lost.
    #[test]
    fn add_deb_merges_usr_and_keeps_links_inside() {
        let dir = TestDir::under(std::env::temp_dir(), "archive-deb");
        let mut tree = Tree::new(&dir.join("t")).expect("tree");
        let tar = tar_of(&[
            e("./", EntryType::Directory, b""),
            e("./lib/", EntryType::Directory, b""),
            e("./lib/x86_64-linux-gnu/", EntryType::Directory, b""),
            e(
                "./lib/x86_64-linux-gnu/libc.so.6",
                EntryType::Regular,
                b"elf",
            ),
            e(
                "./lib/x86_64-linux-gnu/libc.so",
                EntryType::Link,
                b"./lib/x86_64-linux-gnu/libc.so.6",
            ),
            e("./lib64/", EntryType::Directory, b""),
            e(
                "./lib64/ld.so",
                EntryType::Symlink,
                b"/lib/x86_64-linux-gnu/libc.so.6",
            ),
            e("./lib64/rel", EntryType::Symlink, b"ld.so"),
            E {
                path: "./lib64/null",
                kind: EntryType::Char,
                mode: 0o666,
                owner: (0, 5),
                data: &[1, 3],
                pax: &[],
            },
            E {
                path: "./lib64/sda",
                kind: EntryType::Block,
                mode: 0o660,
                owner: (0, 6),
                data: &[8, 0],
                pax: &[],
            },
            e("./lib64/pipe", EntryType::Fifo, b""),
            E {
                path: "./lib64/cap",
                kind: EntryType::Regular,
                mode: 0o4750,
                owner: (7, 42),
                data: b"x",
                pax: &[
                    ("SCHILY.xattr.security.capability", b"\x01\x02"),
                    ("mtime", b"1.5"),
                ],
            },
        ]);
        let added = add_deb(&mut tree, "p", &deb_of(&tar), DEB).expect("add");
        assert_eq!(added, 12);
        let n = tree.nodes();
        assert_eq!((&n["usr"].kind, n["usr"].mode), (&Kind::Dir, 0o755));
        assert_eq!(n["usr/lib/x86_64-linux-gnu/libc.so.6"].kind, Kind::File);
        assert_eq!(
            n["usr/lib/x86_64-linux-gnu/libc.so"].kind,
            Kind::HardLink("usr/lib/x86_64-linux-gnu/libc.so.6".into())
        );
        assert_eq!(
            n["usr/lib64/ld.so"].kind,
            Kind::Symlink("../lib/x86_64-linux-gnu/libc.so.6".into())
        );
        assert_eq!(n["usr/lib64/rel"].kind, Kind::Symlink("ld.so".into()));
        assert_eq!(n["usr/lib64/null"].kind, Kind::Char { major: 1, minor: 3 });
        assert_eq!(n["usr/lib64/sda"].kind, Kind::Block { major: 8, minor: 0 });
        assert_eq!(n["usr/lib64/pipe"].kind, Kind::Fifo);
        let cap = &n["usr/lib64/cap"];
        assert_eq!(
            (cap.mode, cap.uid, cap.gid, cap.mtime),
            (0o4750, 7, 42, 1_788_220_800)
        );
        assert_eq!(
            cap.xattrs,
            vec![("security.capability".to_owned(), vec![1, 2])]
        );
        assert_eq!(
            fs::read(tree.staged("usr/lib/x86_64-linux-gnu/libc.so")).expect("read"),
            b"elf"
        );
    }

    /// Catches a root archive merged or rewritten (it is a whole system, kept as it is), and an
    /// entry the tree cannot hold, a `..` path or a damaged archive taken in.
    #[test]
    fn add_tar_keeps_a_root_as_it_is_and_refuses_what_it_cannot_hold() {
        let dir = TestDir::under(std::env::temp_dir(), "archive-root");
        let mut tree = Tree::new(&dir.join("t")).expect("tree");
        let tar = tar_of(&[
            e("lib", EntryType::Symlink, b"usr/lib"),
            e("bin", EntryType::Symlink, b"/usr/bin"),
        ]);
        add_tar(&mut tree, "root", &tar, ROOT).expect("root");
        assert_eq!(tree.nodes()["lib"].kind, Kind::Symlink("usr/lib".into()));
        assert_eq!(tree.nodes()["bin"].kind, Kind::Symlink("/usr/bin".into()));

        let sock = tar_of(&[e("s", EntryType::new(b'V'), b"")]);
        let err = add_tar(&mut tree, "root", &sock, ROOT).expect_err("type");
        assert!(
            err.to_string().starts_with("root: s: an entry of type "),
            "{err}"
        );

        let up = tar_of(&[e("a/../../x", EntryType::Regular, b"")]);
        let err = add_tar(&mut tree, "root", &up, ROOT).expect_err("dotdot");
        assert_eq!(
            err.to_string(),
            "path \"a/../../x\": a path of the tree never holds .."
        );

        let mut damaged = tar_of(&[e("f", EntryType::Regular, b"abc")]);
        damaged[148] = b'9';
        let err = add_tar(&mut tree, "root", &damaged, ROOT).expect_err("checksum");
        assert!(err.to_string().starts_with("root: entry 0: "), "{err}");
    }
    /// `tar` with `bytes` written at `at` of its first header, and that header's checksum made
    /// right again, so only the field is damaged.
    fn patched(mut tar: Vec<u8>, at: usize, bytes: &[u8]) -> Vec<u8> {
        tar[at..at + bytes.len()].copy_from_slice(bytes);
        tar[148..156].fill(b' ');
        let sum: u32 = tar[..512].iter().map(|&b| u32::from(b)).sum();
        tar[148..156].copy_from_slice(format!("{sum:06o}\0 ").as_bytes());
        tar
    }

    /// Catches a damaged field of an entry passed over, or an error that does not say which
    /// entry and field it is about: a path or link target that is not UTF-8, a link with no
    /// target, a mode, owner, group, time or device number that is not a number, an owner or
    /// group too large for the tree, and an attribute name that is not UTF-8.
    #[test]
    fn add_tar_names_each_damaged_field() {
        let dir = TestDir::under(std::env::temp_dir(), "archive-fields");
        let mut tree = Tree::new(&dir.join("t")).expect("tree");
        let mut fail = |tar: &[u8]| {
            add_tar(&mut tree, "root", tar, ROOT)
                .expect_err("damaged")
                .to_string()
        };
        let file = || tar_of(&[e("f", EntryType::Regular, b"")]);

        assert_eq!(
            fail(&patched(file(), 0, &[0xff])),
            "root: entry 0: its path is not UTF-8"
        );
        for (at, field) in [(100, "mode"), (108, "uid"), (116, "gid"), (136, "mtime")] {
            assert_eq!(
                fail(&patched(file(), at, b"zzzzzzz\0")),
                format!(
                    "root: entry 0: numeric field was not a number: zzzzzzz when getting {field} for f"
                )
            );
        }
        let char_device = || tar_of(&[e("c", EntryType::Char, &[1, 3])]);
        for (at, field) in [(329, "device_major"), (337, "device_minor")] {
            assert_eq!(
                fail(&patched(char_device(), at, b"zzzzzzz\0")),
                format!(
                    "root: entry 0: numeric field was not a number: zzzzzzz when getting {field} for c"
                )
            );
        }
        let huge = [0x80, 0, 0, 1, 0, 0, 0, 0];
        assert_eq!(
            fail(&patched(file(), 108, &huge)),
            "root: f: owner 4294967296 is too large"
        );
        assert_eq!(
            fail(&patched(file(), 116, &huge)),
            "root: f: group 4294967296 is too large"
        );

        let symlink = || tar_of(&[e("l", EntryType::Symlink, b"t")]);
        assert_eq!(
            fail(&patched(symlink(), 157, &[0])),
            "root: l: a link names no target"
        );
        assert_eq!(
            fail(&patched(symlink(), 157, &[0xff])),
            "root: l: its link target is not UTF-8"
        );

        let mut named = tar_of(&[E {
            path: "f",
            kind: EntryType::Regular,
            mode: 0o644,
            owner: (0, 0),
            data: b"",
            pax: &[("SCHILY.xattr.k", b"v")],
        }]);
        let key = b"SCHILY.xattr.k";
        let at = named
            .windows(key.len())
            .position(|w| w == key)
            .expect("the record");
        named[at + key.len() - 1] = 0xff;
        assert_eq!(
            fail(&named),
            "root: f: the name of an extended attribute is not UTF-8"
        );
    }
}
