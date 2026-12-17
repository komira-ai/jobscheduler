//! The FUSE stand-in's tree (`js_blackbox::fuse`), on request bytes written out here and the
//! replies decoded back: no `/dev/fuse` is opened and nothing is mounted.

use js_blackbox::fuse::{BUFFER, Health, MAX_WRITE, Owner, Tree, mount_data};

const EIO: i32 = 5;
const ENOENT: i32 = 2;
const EACCES: i32 = 13;
const EROFS: i32 = 30;
const ENOSYS: i32 = 38;
const ENOTDIR: i32 = 20;
const EISDIR: i32 = 21;
const EPROTO: i32 = 71;

const LOOKUP: u32 = 1;
const FORGET: u32 = 2;
const GETATTR: u32 = 3;
const OPEN: u32 = 14;
const READ: u32 = 15;
const STATFS: u32 = 17;
const RELEASE: u32 = 18;
const FLUSH: u32 = 25;
const INIT: u32 = 26;
const OPENDIR: u32 = 27;
const READDIR: u32 = 28;
const RELEASEDIR: u32 = 29;
const INTERRUPT: u32 = 36;
const DESTROY: u32 = 38;
const BATCH_FORGET: u32 = 42;

const UNIQUE: u64 = 0x1122_3344_5566_7788;
const ROOT: u64 = 1;

/// The node ids of [`sample`]: `vm`, `vm/job`, `vm/job/0`, its file `a.txt` and its empty file `b`.
const VM: u64 = 2;
const JOB: u64 = 3;
const ZERO: u64 = 4;
const A_TXT: u64 = 5;
const B: u64 = 6;

/// A reply as decoded.
#[derive(Debug)]
struct Reply {
    error: i32,
    body: Vec<u8>,
}

fn owner(uid: u32, gid: u32, mode: u32) -> Owner {
    Owner { uid, gid, mode }
}

/// A request of `opcode` on `node` with `body`, as the kernel writes it.
fn request(opcode: u32, node: u64, body: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    out.extend_from_slice(
        &u32::try_from(40 + body.len())
            .expect("length")
            .to_le_bytes(),
    );
    out.extend_from_slice(&opcode.to_le_bytes());
    out.extend_from_slice(&UNIQUE.to_le_bytes());
    out.extend_from_slice(&node.to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    out.extend_from_slice(&1234u32.to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    out.extend_from_slice(body);
    out
}

/// The reply of `tree` to the request, checked to be whole and to echo the unique.
fn ask(tree: &mut Tree, opcode: u32, node: u64, body: &[u8]) -> Reply {
    let bytes = tree.answer(&request(opcode, node, body)).expect("a reply");
    assert_eq!(
        usize::try_from(le32(&bytes, 0)).expect("length"),
        bytes.len()
    );
    assert_eq!(le64(&bytes, 8), UNIQUE);
    Reply {
        error: i32::from_le_bytes(bytes[4..8].try_into().expect("error")),
        body: bytes[16..].to_vec(),
    }
}

fn le32(bytes: &[u8], at: usize) -> u32 {
    u32::from_le_bytes(bytes[at..at + 4].try_into().expect("u32"))
}

fn le64(bytes: &[u8], at: usize) -> u64 {
    u64::from_le_bytes(bytes[at..at + 8].try_into().expect("u64"))
}

/// The body of a lookup: `name` and its NUL.
fn name(name: &str) -> Vec<u8> {
    let mut out = name.as_bytes().to_vec();
    out.push(0);
    out
}

/// The body of a read or readdir.
fn read_body(offset: u64, size: u32) -> Vec<u8> {
    let mut out = vec![0; 8];
    out.extend_from_slice(&offset.to_le_bytes());
    out.extend_from_slice(&size.to_le_bytes());
    out.resize(40, 0);
    out
}

/// The body of an open.
fn open_body(flags: u32) -> Vec<u8> {
    let mut out = flags.to_le_bytes().to_vec();
    out.extend_from_slice(&0u32.to_le_bytes());
    out
}

/// The body of an init.
fn init_body(major: u32, minor: u32, readahead: u32) -> Vec<u8> {
    let mut out = Vec::new();
    for field in [major, minor, readahead, 0] {
        out.extend_from_slice(&field.to_le_bytes());
    }
    out
}

/// A tree of `vm/job/0` (owned 1000:1000, `0o700`) holding `a.txt` (`hello world`, 1000:1000,
/// `0o640`) and the empty file `b` (7:8, `0o444`).
fn sample() -> Tree {
    let mut tree = Tree::new();
    tree.add_dir("vm/job/0", &owner(1000, 1000, 0o700))
        .expect("dir");
    tree.add_file("vm/job/0/a.txt", &owner(1000, 1000, 0o640), b"hello world")
        .expect("a.txt");
    tree.add_file("vm/job/0/b", &owner(7, 8, 0o444), b"")
        .expect("b");
    tree
}

/// The fields of a `fuse_attr`: ino, size, blocks, mode, nlink, uid, gid, blksize.
fn attr(bytes: &[u8]) -> [u64; 8] {
    assert_eq!(bytes.len(), 88);
    assert_eq!(bytes[24..60], [0; 36]);
    assert_eq!(le32(bytes, 76), 0);
    assert_eq!(le32(bytes, 84), 0);
    [
        le64(bytes, 0),
        le64(bytes, 8),
        le64(bytes, 16),
        u64::from(le32(bytes, 60)),
        u64::from(le32(bytes, 64)),
        u64::from(le32(bytes, 68)),
        u64::from(le32(bytes, 72)),
        u64::from(le32(bytes, 80)),
    ]
}

/// The attributes `lookup` of `name` under `parent` answers, after checking the entry's own
/// fields: the node id, and no validity.
fn looked_up(tree: &mut Tree, parent: u64, entry: &str) -> (u64, [u64; 8]) {
    let reply = ask(tree, LOOKUP, parent, &name(entry));
    assert_eq!(reply.error, 0);
    assert_eq!(reply.body.len(), 128);
    assert_eq!(reply.body[8..40], [0; 32]);
    let fields = attr(&reply.body[40..]);
    assert_eq!(le64(&reply.body, 0), fields[0]);
    (fields[0], fields)
}

/// One `fuse_dirent` as the kernel reads it.
fn dirent(ino: u64, next: u64, kind: u32, entry: &str) -> Vec<u8> {
    let mut out = Vec::new();
    out.extend_from_slice(&ino.to_le_bytes());
    out.extend_from_slice(&next.to_le_bytes());
    out.extend_from_slice(&u32::try_from(entry.len()).expect("length").to_le_bytes());
    out.extend_from_slice(&kind.to_le_bytes());
    out.extend_from_slice(entry.as_bytes());
    out.resize(out.len().next_multiple_of(8), 0);
    out
}

/// The listing of `vm/job/0`, entry by entry.
fn listing() -> [Vec<u8>; 4] {
    [
        dirent(ZERO, 1, 4, "."),
        dirent(JOB, 2, 4, ".."),
        dirent(A_TXT, 3, 8, "a.txt"),
        dirent(B, 4, 8, "b"),
    ]
}

#[test]
fn the_mount_data_names_the_descriptor_and_the_permission_checks() {
    assert_eq!(
        mount_data(7),
        "fd=7,rootmode=40755,user_id=0,group_id=0,allow_other,default_permissions"
    );
}

#[test]
fn the_buffer_holds_a_largest_write_and_a_header() {
    assert_eq!(MAX_WRITE, 131_072);
    assert_eq!(BUFFER, usize::try_from(MAX_WRITE).expect("fits") + 4096);
}

#[test]
fn init_answers_version_7_with_the_kernels_minor_and_readahead() {
    let mut tree = Tree::new();
    let reply = ask(&mut tree, INIT, 0, &init_body(7, 12, 0x2_0000));
    assert_eq!(reply.error, 0);
    let mut expected = Vec::new();
    for field in [7u32, 12, 0x2_0000, 0] {
        expected.extend_from_slice(&field.to_le_bytes());
    }
    expected.extend_from_slice(&16u16.to_le_bytes());
    expected.extend_from_slice(&12u16.to_le_bytes());
    expected.extend_from_slice(&MAX_WRITE.to_le_bytes());
    expected.extend_from_slice(&1u32.to_le_bytes());
    expected.resize(64, 0);
    assert_eq!(reply.body, expected);
}

#[test]
fn init_caps_a_newer_minor_at_31() {
    let mut tree = Tree::new();
    let reply = ask(&mut tree, INIT, 0, &init_body(7, 45, 0));
    assert_eq!(reply.error, 0);
    assert_eq!(reply.body.len(), 64);
    assert_eq!(le32(&reply.body, 4), 31);
}

#[test]
fn init_refuses_another_major_with_eproto() {
    let mut tree = Tree::new();
    let reply = ask(&mut tree, INIT, 0, &init_body(8, 31, 0));
    assert_eq!((reply.error, reply.body), (-EPROTO, Vec::new()));
}

#[test]
fn init_with_a_short_body_answers_eio() {
    let mut tree = Tree::new();
    for length in [0, 4, 8, 11] {
        let reply = ask(&mut tree, INIT, 0, &init_body(7, 31, 0)[..length]);
        assert_eq!((reply.error, reply.body), (-EIO, Vec::new()), "{length}");
    }
}

#[test]
fn lookup_finds_a_directory_with_its_owner_and_mode() {
    let mut tree = sample();
    assert_eq!(
        looked_up(&mut tree, ROOT, "vm"),
        (VM, [VM, 4096, 8, 0o040_755, 2, 0, 0, 4096])
    );
    assert_eq!(
        looked_up(&mut tree, JOB, "0"),
        (ZERO, [ZERO, 4096, 8, 0o040_700, 2, 1000, 1000, 4096])
    );
}

#[test]
fn lookup_finds_a_file_with_its_owner_mode_and_size() {
    let mut tree = sample();
    assert_eq!(
        looked_up(&mut tree, ZERO, "a.txt"),
        (A_TXT, [A_TXT, 11, 1, 0o100_640, 1, 1000, 1000, 4096])
    );
    assert_eq!(
        looked_up(&mut tree, ZERO, "b"),
        (B, [B, 0, 0, 0o100_444, 1, 7, 8, 4096])
    );
}

#[test]
fn lookup_of_an_unknown_name_answers_enoent() {
    let mut tree = sample();
    let reply = ask(&mut tree, LOOKUP, ROOT, &name("nothing"));
    assert_eq!((reply.error, reply.body), (-ENOENT, Vec::new()));
}

#[test]
fn lookup_of_a_name_that_is_not_utf8_answers_enoent() {
    let mut tree = sample();
    let reply = ask(&mut tree, LOOKUP, ROOT, &[0xff, 0xfe, 0]);
    assert_eq!((reply.error, reply.body), (-ENOENT, Vec::new()));
}

#[test]
fn lookup_beneath_a_file_answers_enotdir() {
    let mut tree = sample();
    let reply = ask(&mut tree, LOOKUP, A_TXT, &name("x"));
    assert_eq!((reply.error, reply.body), (-ENOTDIR, Vec::new()));
}

#[test]
fn lookup_beneath_an_unknown_node_answers_enoent() {
    let mut tree = sample();
    let reply = ask(&mut tree, LOOKUP, 99, &name("x"));
    assert_eq!((reply.error, reply.body), (-ENOENT, Vec::new()));
}

#[test]
fn lookup_of_a_name_without_its_nul_answers_eio() {
    let mut tree = sample();
    for body in [&b"vm"[..], &b""[..]] {
        let reply = ask(&mut tree, LOOKUP, ROOT, body);
        assert_eq!((reply.error, reply.body), (-EIO, Vec::new()));
    }
}

#[test]
fn getattr_answers_the_attributes_of_the_root_and_of_a_file() {
    let mut tree = sample();
    let root = ask(&mut tree, GETATTR, ROOT, &[0; 16]);
    assert_eq!(root.error, 0);
    assert_eq!(root.body.len(), 104);
    assert_eq!(root.body[..16], [0; 16]);
    assert_eq!(
        attr(&root.body[16..]),
        [ROOT, 4096, 8, 0o040_755, 2, 0, 0, 4096]
    );
    let file = ask(&mut tree, GETATTR, A_TXT, &[]);
    assert_eq!(file.error, 0);
    assert_eq!(
        attr(&file.body[16..]),
        [A_TXT, 11, 1, 0o100_640, 1, 1000, 1000, 4096]
    );
}

#[test]
fn getattr_of_an_unknown_node_answers_enoent() {
    let mut tree = sample();
    let reply = ask(&mut tree, GETATTR, 99, &[]);
    assert_eq!((reply.error, reply.body), (-ENOENT, Vec::new()));
}

#[test]
fn statfs_answers_a_full_read_only_file_system_of_the_trees_nodes() {
    let mut tree = sample();
    let reply = ask(&mut tree, STATFS, ROOT, &[]);
    assert_eq!(reply.error, 0);
    let mut expected = Vec::new();
    for field in [1u64 << 20, 0, 0, 6, 0] {
        expected.extend_from_slice(&field.to_le_bytes());
    }
    for field in [4096u32, 255, 4096] {
        expected.extend_from_slice(&field.to_le_bytes());
    }
    expected.resize(80, 0);
    assert_eq!(reply.body, expected);
}

#[test]
fn open_of_a_file_for_reading_answers_its_node_as_the_handle() {
    let mut tree = sample();
    for flags in [0, 0x8000] {
        let reply = ask(&mut tree, OPEN, A_TXT, &open_body(flags));
        assert_eq!(reply.error, 0);
        let mut expected = A_TXT.to_le_bytes().to_vec();
        expected.resize(16, 0);
        assert_eq!(reply.body, expected);
    }
}

#[test]
fn open_of_a_file_for_writing_answers_erofs() {
    let mut tree = sample();
    for flags in [1, 2, 0x8002] {
        let reply = ask(&mut tree, OPEN, A_TXT, &open_body(flags));
        assert_eq!((reply.error, reply.body), (-EROFS, Vec::new()), "{flags}");
    }
}

#[test]
fn open_of_a_directory_answers_eisdir() {
    let mut tree = sample();
    let reply = ask(&mut tree, OPEN, ZERO, &open_body(0));
    assert_eq!((reply.error, reply.body), (-EISDIR, Vec::new()));
}

#[test]
fn open_of_an_unknown_node_answers_enoent() {
    let mut tree = sample();
    let reply = ask(&mut tree, OPEN, 99, &open_body(0));
    assert_eq!((reply.error, reply.body), (-ENOENT, Vec::new()));
}

#[test]
fn open_with_a_short_body_answers_eio() {
    let mut tree = sample();
    let reply = ask(&mut tree, OPEN, A_TXT, &[0, 0, 0]);
    assert_eq!((reply.error, reply.body), (-EIO, Vec::new()));
}

#[test]
fn read_answers_the_bytes_from_the_offset_up_to_the_size() {
    let mut tree = sample();
    for (offset, size, expected) in [
        (0, 4096, &b"hello world"[..]),
        (6, 4096, &b"world"[..]),
        (0, 5, &b"hello"[..]),
        (3, 4, &b"lo w"[..]),
        (11, 4096, &b""[..]),
        (100, 4096, &b""[..]),
        (u64::MAX, 4096, &b""[..]),
    ] {
        let reply = ask(&mut tree, READ, A_TXT, &read_body(offset, size));
        assert_eq!(
            (reply.error, reply.body.as_slice()),
            (0, expected),
            "{offset}+{size}"
        );
    }
}

#[test]
fn read_of_an_empty_file_answers_no_bytes() {
    let mut tree = sample();
    let reply = ask(&mut tree, READ, B, &read_body(0, 4096));
    assert_eq!((reply.error, reply.body), (0, Vec::new()));
}

#[test]
fn read_of_a_directory_answers_eisdir() {
    let mut tree = sample();
    let reply = ask(&mut tree, READ, ZERO, &read_body(0, 4096));
    assert_eq!((reply.error, reply.body), (-EISDIR, Vec::new()));
}

#[test]
fn read_of_an_unknown_node_answers_enoent() {
    let mut tree = sample();
    let reply = ask(&mut tree, READ, 99, &read_body(0, 4096));
    assert_eq!((reply.error, reply.body), (-ENOENT, Vec::new()));
}

#[test]
fn read_with_a_short_body_answers_eio() {
    let mut tree = sample();
    for length in [0, 10, 16, 19] {
        let reply = ask(&mut tree, READ, A_TXT, &read_body(0, 4096)[..length]);
        assert_eq!((reply.error, reply.body), (-EIO, Vec::new()), "{length}");
    }
}

#[test]
fn opendir_of_the_root_answers_eacces() {
    let mut tree = sample();
    let reply = ask(&mut tree, OPENDIR, ROOT, &open_body(0));
    assert_eq!((reply.error, reply.body), (-EACCES, Vec::new()));
}

#[test]
fn opendir_of_another_directory_answers_its_node_as_the_handle() {
    let mut tree = sample();
    for node in [VM, ZERO] {
        let reply = ask(&mut tree, OPENDIR, node, &open_body(0));
        assert_eq!(reply.error, 0);
        let mut expected = node.to_le_bytes().to_vec();
        expected.resize(16, 0);
        assert_eq!(reply.body, expected);
    }
}

#[test]
fn opendir_of_a_file_answers_enotdir() {
    let mut tree = sample();
    let reply = ask(&mut tree, OPENDIR, A_TXT, &open_body(0));
    assert_eq!((reply.error, reply.body), (-ENOTDIR, Vec::new()));
}

#[test]
fn opendir_of_an_unknown_node_answers_enoent() {
    let mut tree = sample();
    let reply = ask(&mut tree, OPENDIR, 99, &open_body(0));
    assert_eq!((reply.error, reply.body), (-ENOENT, Vec::new()));
}

#[test]
fn readdir_lists_the_dots_then_the_children_by_name() {
    let mut tree = sample();
    let reply = ask(&mut tree, READDIR, ZERO, &read_body(0, 4096));
    assert_eq!(reply.error, 0);
    assert_eq!(reply.body, listing().concat());
    assert_eq!(reply.body.len(), 128);
}

#[test]
fn readdir_resumes_at_the_offset_and_ends_empty() {
    let mut tree = sample();
    let [_, _, a_txt, b] = listing();
    let reply = ask(&mut tree, READDIR, ZERO, &read_body(2, 4096));
    assert_eq!(reply.body, [a_txt, b.clone()].concat());
    let reply = ask(&mut tree, READDIR, ZERO, &read_body(3, 4096));
    assert_eq!(reply.body, b);
    let reply = ask(&mut tree, READDIR, ZERO, &read_body(4, 4096));
    assert_eq!((reply.error, reply.body), (0, Vec::new()));
}

#[test]
fn readdir_adds_only_the_entries_that_fit_the_size() {
    let mut tree = sample();
    let [dot, dotdot, _, _] = listing();
    let reply = ask(&mut tree, READDIR, ZERO, &read_body(0, 64));
    assert_eq!(reply.body, [dot.clone(), dotdot].concat());
    let reply = ask(&mut tree, READDIR, ZERO, &read_body(0, 63));
    assert_eq!(reply.body, dot);
    let reply = ask(&mut tree, READDIR, ZERO, &read_body(0, 31));
    assert_eq!((reply.error, reply.body), (0, Vec::new()));
}

#[test]
fn readdir_of_the_root_has_the_root_as_its_parent() {
    let mut tree = sample();
    let reply = ask(&mut tree, READDIR, ROOT, &read_body(0, 4096));
    assert_eq!(
        reply.body,
        [
            dirent(ROOT, 1, 4, "."),
            dirent(ROOT, 2, 4, ".."),
            dirent(VM, 3, 4, "vm")
        ]
        .concat()
    );
}

#[test]
fn readdir_of_a_file_answers_enotdir() {
    let mut tree = sample();
    let reply = ask(&mut tree, READDIR, A_TXT, &read_body(0, 4096));
    assert_eq!((reply.error, reply.body), (-ENOTDIR, Vec::new()));
}

#[test]
fn readdir_of_an_unknown_node_answers_enoent() {
    let mut tree = sample();
    let reply = ask(&mut tree, READDIR, 99, &read_body(0, 4096));
    assert_eq!((reply.error, reply.body), (-ENOENT, Vec::new()));
}

#[test]
fn readdir_with_a_short_body_answers_eio() {
    let mut tree = sample();
    for length in [0, 12, 16, 19] {
        let reply = ask(&mut tree, READDIR, ZERO, &read_body(0, 4096)[..length]);
        assert_eq!((reply.error, reply.body), (-EIO, Vec::new()), "{length}");
    }
}

#[test]
fn release_releasedir_flush_and_destroy_answer_with_the_header_alone() {
    let mut tree = sample();
    for opcode in [RELEASE, RELEASEDIR, FLUSH, DESTROY] {
        let reply = ask(&mut tree, opcode, A_TXT, &[0; 24]);
        assert_eq!((reply.error, reply.body), (0, Vec::new()), "{opcode}");
    }
}

#[test]
fn forget_batch_forget_and_interrupt_take_no_reply() {
    let mut tree = sample();
    for opcode in [FORGET, BATCH_FORGET, INTERRUPT] {
        assert_eq!(
            tree.answer(&request(opcode, A_TXT, &[0; 16])),
            None,
            "{opcode}"
        );
    }
}

#[test]
fn an_operation_the_file_system_does_not_serve_answers_enosys() {
    let mut tree = sample();
    for opcode in [4, 16, 22, 23, 34, 35, 52] {
        let reply = ask(&mut tree, opcode, A_TXT, &[0; 24]);
        assert_eq!((reply.error, reply.body), (-ENOSYS, Vec::new()), "{opcode}");
    }
}

#[test]
fn bytes_too_short_for_a_header_take_no_reply() {
    let mut tree = sample();
    let whole = request(GETATTR, ROOT, &[]);
    for length in [0, 3, 7, 15, 23, 39] {
        assert_eq!(tree.answer(&whole[..length]), None, "{length}");
    }
    assert!(tree.answer(&whole).is_some());
}

#[test]
fn a_dead_tree_answers_eio_to_everything_but_the_handshake() {
    let mut tree = sample();
    assert_eq!(tree.health(), Health::Serves);
    tree.set_health(Health::Dead);
    assert_eq!(tree.health(), Health::Dead);
    let requests = [
        (LOOKUP, ROOT, name("vm")),
        (GETATTR, ROOT, Vec::new()),
        (STATFS, ROOT, Vec::new()),
        (OPEN, A_TXT, open_body(0)),
        (READ, A_TXT, read_body(0, 4096)),
        (OPENDIR, VM, open_body(0)),
        (OPENDIR, ROOT, open_body(0)),
        (READDIR, ZERO, read_body(0, 4096)),
        (RELEASE, A_TXT, Vec::new()),
        (34, A_TXT, Vec::new()),
    ];
    for (opcode, node, body) in requests {
        let reply = ask(&mut tree, opcode, node, &body);
        assert_eq!((reply.error, reply.body), (-EIO, Vec::new()), "{opcode}");
    }
    assert_eq!(ask(&mut tree, INIT, 0, &init_body(7, 31, 0)).error, 0);
    assert_eq!(ask(&mut tree, DESTROY, 0, &[]).error, 0);
    for opcode in [FORGET, BATCH_FORGET, INTERRUPT] {
        assert_eq!(tree.answer(&request(opcode, A_TXT, &[])), None);
    }
}

#[test]
fn a_tree_that_serves_again_answers_again() {
    let mut tree = sample();
    tree.set_health(Health::Dead);
    assert_eq!(ask(&mut tree, GETATTR, ROOT, &[]).error, -EIO);
    tree.set_health(Health::Serves);
    assert_eq!(tree.health(), Health::Serves);
    assert_eq!(ask(&mut tree, GETATTR, ROOT, &[]).error, 0);
}

#[test]
fn a_default_tree_is_a_new_one() {
    let mut made = Tree::new();
    let mut default = Tree::default();
    assert_eq!(default.health(), Health::Serves);
    for (opcode, body) in [
        (STATFS, Vec::new()),
        (GETATTR, Vec::new()),
        (OPENDIR, open_body(0)),
    ] {
        assert_eq!(
            default.answer(&request(opcode, ROOT, &body)),
            made.answer(&request(opcode, ROOT, &body))
        );
    }
    let statfs = ask(&mut default, STATFS, ROOT, &[]);
    assert_eq!(le64(&statfs.body, 24), 1);
}

#[test]
fn add_dir_refuses_an_empty_dot_or_dotdot_component() {
    let mut tree = Tree::new();
    for path in ["", "/", "a//b", "a/./b", "a/..", "../a"] {
        assert_eq!(
            tree.add_dir(path, &owner(1, 2, 0o700)),
            Err(format!("{path}: a component is empty, \".\" or \"..\""))
        );
    }
}

#[test]
fn add_dir_makes_the_missing_parents_owned_by_root() {
    let mut tree = Tree::new();
    tree.add_dir("p/q", &owner(5, 6, 0o700)).expect("dir");
    assert_eq!(
        looked_up(&mut tree, ROOT, "p"),
        (2, [2, 4096, 8, 0o040_755, 2, 0, 0, 4096])
    );
    assert_eq!(
        looked_up(&mut tree, 2, "q"),
        (3, [3, 4096, 8, 0o040_700, 2, 5, 6, 4096])
    );
}

#[test]
fn add_dir_ignores_a_leading_and_a_trailing_slash() {
    let mut tree = Tree::new();
    tree.add_dir("/x/y/", &owner(5, 6, 0o700)).expect("dir");
    assert_eq!(looked_up(&mut tree, ROOT, "x").0, 2);
    assert_eq!(looked_up(&mut tree, 2, "y").0, 3);
}

#[test]
fn add_dir_gives_an_existing_directory_the_new_owner_and_leaves_the_ones_above() {
    let mut tree = Tree::new();
    tree.add_dir("p/q", &owner(5, 6, 0o700)).expect("dir");
    tree.add_dir("p/q", &owner(9, 10, 0o750)).expect("again");
    assert_eq!(
        looked_up(&mut tree, 2, "q"),
        (3, [3, 4096, 8, 0o040_750, 2, 9, 10, 4096])
    );
    assert_eq!(looked_up(&mut tree, ROOT, "p").1[5], 0);
    tree.add_dir("p", &owner(11, 12, 0o711)).expect("parent");
    assert_eq!(
        looked_up(&mut tree, ROOT, "p"),
        (2, [2, 4096, 8, 0o040_711, 2, 11, 12, 4096])
    );
}

#[test]
fn add_dir_refuses_a_file_in_the_way() {
    let mut tree = Tree::new();
    tree.add_file("f", &owner(1, 2, 0o600), b"x").expect("file");
    assert_eq!(
        tree.add_dir("f/x", &owner(1, 2, 0o700)),
        Err("f/x: a file is in the way".to_owned())
    );
    assert_eq!(
        tree.add_dir("f", &owner(1, 2, 0o700)),
        Err("f: a file is in the way".to_owned())
    );
}

#[test]
fn add_file_refuses_a_bad_component_a_missing_parent_a_file_parent_and_a_directory() {
    let mut tree = sample();
    let who = owner(1, 2, 0o600);
    assert_eq!(
        tree.add_file("a//b", &who, b""),
        Err("a//b: a component is empty, \".\" or \"..\"".to_owned())
    );
    assert_eq!(
        tree.add_file("nope/f", &who, b""),
        Err("nope/f: the parent is not an existing directory".to_owned())
    );
    assert_eq!(
        tree.add_file("vm/job/0/a.txt/g", &who, b""),
        Err("vm/job/0/a.txt/g: the parent is not an existing directory".to_owned())
    );
    assert_eq!(
        tree.add_file("vm/job/0", &who, b""),
        Err("vm/job/0: a directory is there".to_owned())
    );
}

#[test]
fn add_file_replaces_the_bytes_and_the_owner_of_a_file_and_keeps_its_node() {
    let mut tree = sample();
    tree.add_file("/vm/job/0/a.txt", &owner(3, 4, 0o600), b"bye")
        .expect("replace");
    assert_eq!(
        looked_up(&mut tree, ZERO, "a.txt"),
        (A_TXT, [A_TXT, 3, 1, 0o100_600, 1, 3, 4, 4096])
    );
    let reply = ask(&mut tree, READ, A_TXT, &read_body(0, 4096));
    assert_eq!(reply.body, b"bye");
}

#[test]
fn add_file_at_the_root_is_listed_there() {
    let mut tree = Tree::new();
    tree.add_file("top", &owner(1, 2, 0o644), b"t")
        .expect("file");
    assert_eq!(looked_up(&mut tree, ROOT, "top").0, 2);
    let reply = ask(&mut tree, READDIR, ROOT, &read_body(2, 4096));
    assert_eq!(reply.body, dirent(2, 3, 8, "top"));
}
