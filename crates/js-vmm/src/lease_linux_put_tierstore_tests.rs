//! Tests of the writes into the put mount when the mount is a put directory of tierstore's
//! file system, as every farm job's is: a stand-in [`PutDir`] answers each call as that put
//! directory answers the kernel (tierstore's `treefs/put/space.rs` and `space_rename.rs`), and
//! keeps what a commit stored by its key, which is what the build service reads after the job
//! ended.
//!
//! What the stand-in answers, for a directory that holds no committed file (each test's):
//!
//! - every name it holds nothing under is a directory, but for a `.part` name, which is not
//!   there: so `unlink` of another name is `EISDIR` and of a `.part` name `ENOENT`;
//! - a file is made only under a `.part` name (`EPERM` for another), and an `unlink` of it
//!   removes it;
//! - the rename of a `.part` file to a name without it is the commit: `EBUSY` while the file is
//!   still open, else the file's bytes are stored under the key `<directory>/<name>` and the
//!   file is gone.

use std::collections::BTreeMap;
use std::io::Write as _;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use js_testkit::dir::TestDir;

use super::*;

/// The put directory a farm job is given: `cas/b/<build>/<nonce>` below the put root.
const JOB_DIR: &str = "cas/b/build-1/nonce-1";

/// What the stand-in holds: the staged files by their directory and name, each a scratch
/// file, and the committed bytes by key.
struct Store {
    scratch: TestDir,
    staged: BTreeMap<String, PathBuf>,
    made: usize,
    committed: BTreeMap<String, Vec<u8>>,
}

/// A directory of the stand-in, by its path below the put root.
#[derive(Clone)]
struct Tierstore {
    store: Arc<Mutex<Store>>,
    dir: String,
}

impl Tierstore {
    /// The job's put directory of a new, empty stand-in.
    fn new() -> Self {
        let store = Store {
            scratch: TestDir::under(std::env::temp_dir(), "put-tierstore"),
            staged: BTreeMap::new(),
            made: 0,
            committed: BTreeMap::new(),
        };
        Self {
            store: Arc::new(Mutex::new(store)),
            dir: JOB_DIR.to_owned(),
        }
    }

    fn key(&self, name: &str) -> String {
        format!("{}/{name}", self.dir)
    }

    fn store(&self) -> std::sync::MutexGuard<'_, Store> {
        self.store.lock().expect("the stand-in's lock")
    }

    /// The committed bytes, as text, by key.
    fn committed(&self) -> BTreeMap<String, String> {
        let store = self.store();
        let text = |(k, v): (&String, &Vec<u8>)| (k.clone(), String::from_utf8_lossy(v).into());
        store.committed.iter().map(text).collect()
    }

    /// The keys of the staged files.
    fn staged(&self) -> Vec<String> {
        self.store().staged.keys().cloned().collect()
    }

    fn write(&self, path: &str, text: &str) -> Result<(), String> {
        write_boxed(
            self,
            path,
            Box::new(|file: &mut File| {
                file.write_all(text.as_bytes()).expect("a scratch write");
                Ok(())
            }),
        )
    }
}

fn errno(code: i32) -> io::Error {
    io::Error::from_raw_os_error(code)
}

impl PutDir for Tierstore {
    fn enter(&self, name: &str) -> io::Result<Box<dyn PutDir>> {
        Ok(Box::new(Self {
            store: Arc::clone(&self.store),
            dir: self.key(name),
        }))
    }

    fn unlink(&self, name: &str) -> io::Result<()> {
        let key = self.key(name);
        let mut store = self.store();
        match store.staged.remove(&key) {
            Some(path) => std::fs::remove_file(path),
            None if name.ends_with(".part") => Err(errno(libc::ENOENT)),
            None => Err(errno(libc::EISDIR)),
        }
    }

    fn create(&self, name: &str) -> io::Result<File> {
        if !name.ends_with(".part") {
            return Err(errno(libc::EPERM));
        }
        let mut store = self.store();
        store.made += 1;
        let path = store.scratch.join(store.made.to_string());
        let file = File::create_new(&path).expect("a new scratch file");
        // Held while the file is open, so that the commit sees whether it still is.
        file.lock().expect("the lock of a new file");
        let _ = store.staged.insert(self.key(name), path);
        Ok(file)
    }

    fn rename(&self, from: &str, to: &str) -> io::Result<()> {
        let mut store = self.store();
        let path = store.staged[&self.key(from)].clone();
        if File::open(&path)
            .expect("the staged file")
            .try_lock()
            .is_err()
        {
            return Err(errno(libc::EBUSY));
        }
        let _ = store.staged.remove(&self.key(from));
        let _ = store.committed.insert(
            self.key(to),
            std::fs::read(&path).expect("the staged bytes"),
        );
        std::fs::remove_file(path)
    }
}

/// Asserts a VM job's output, copied into a put directory of tierstore's file system, is
/// stored under its key (`<put directory>/pack`) with its bytes once the copy returns, and
/// nothing is left staged: what the build service looks up after the job ended. Catches a
/// temporary name tierstore takes for a directory (`clear …: Is a directory`) and a commit of
/// a file that is still open (`EBUSY`).
#[test]
fn a_vm_jobs_output_is_stored_under_its_key_in_tierstores_put_directory() {
    let put = Tierstore::new();
    put.write("pack", "the job's pack").expect("the copy");
    let want = BTreeMap::from([(format!("{JOB_DIR}/pack"), "the job's pack".to_owned())]);
    assert_eq!(put.committed(), want);
    assert_eq!(put.staged(), Vec::<String>::new());
}

/// Asserts an output below directories of the put mount is stored under its whole key, and
/// a second output beside it under its own. Catches a temporary file committed in the put
/// directory itself or under the temporary name.
#[test]
fn outputs_below_directories_are_stored_under_their_whole_keys() {
    let put = Tierstore::new();
    put.write("a/b/pack", "deep").expect("the first");
    put.write("a/other", "beside").expect("the second");
    let want = BTreeMap::from([
        (format!("{JOB_DIR}/a/b/pack"), "deep".to_owned()),
        (format!("{JOB_DIR}/a/other"), "beside".to_owned()),
    ]);
    assert_eq!(put.committed(), want);
    assert_eq!(put.staged(), Vec::<String>::new());
}

/// Asserts a fill that fails after writing part of the file stores nothing, leaves nothing
/// staged in tierstore's put directory, and returns the fill's error. Catches a part of an
/// output committed under its key, and a staged file left behind.
#[test]
fn a_failed_fill_stores_nothing_and_leaves_nothing_staged() {
    let put = Tierstore::new();
    let err = write_boxed(
        &put,
        "pack",
        Box::new(|file: &mut File| {
            file.write_all(b"partial").expect("a scratch write");
            Err("the disk failed".to_owned())
        }),
    )
    .unwrap_err();
    assert_eq!(err, "the disk failed");
    assert_eq!(put.committed(), BTreeMap::new());
    assert_eq!(put.staged(), Vec::<String>::new());
}

/// Asserts the stand-in answers as the module text says tierstore's put directory does: a
/// name without `.part` it holds nothing under cannot be removed (`EISDIR`) or made
/// (`EPERM`), a `.part` name it does not hold is not there (`ENOENT`), and a commit of a
/// file still open is `EBUSY` and stores nothing until the file is closed. Catches a
/// stand-in that would pass the copy of the earlier temporary name or of a file still open.
#[test]
fn the_stand_in_answers_as_tierstores_put_directory() {
    let put = Tierstore::new();
    let code = |r: io::Result<()>| r.unwrap_err().raw_os_error();
    assert_eq!(code(put.unlink(".js-vm-copy.tmp")), Some(libc::EISDIR));
    assert_eq!(code(put.unlink("x.part")), Some(libc::ENOENT));
    assert_eq!(code(put.create("pack").map(drop)), Some(libc::EPERM));
    let mut open = put.create("x.part").expect("a .part file");
    open.write_all(b"bytes").expect("write");
    assert_eq!(code(put.rename("x.part", "pack")), Some(libc::EBUSY));
    assert_eq!(put.committed(), BTreeMap::new());
    drop(open);
    put.rename("x.part", "pack").expect("the commit");
    let want = BTreeMap::from([(format!("{JOB_DIR}/pack"), "bytes".to_owned())]);
    assert_eq!(put.committed(), want);
}
