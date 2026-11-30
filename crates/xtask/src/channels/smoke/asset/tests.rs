use super::*;
use crate::release::deb as release_deb;
use js_testkit::dir::TestDir;

fn scratch(name: &str) -> TestDir {
    TestDir::under(std::env::temp_dir(), &format!("xtask-smoke-asset-{name}"))
}

/// The package's tmpfiles.d file as the repository has it.
const PACKAGED: &str = include_str!("../../../../../../packaging/js-agent/deb/tmpfiles.conf");

/// The `.deb` `release deb` builds, with its tmpfiles.d file's text replaced by `tmpfiles`.
pub(crate) fn deb_with(tmpfiles: &str) -> Vec<u8> {
    let files: Vec<release_deb::File> = release_deb::files(b"binary")
        .into_iter()
        .map(|(path, mode, bytes)| {
            if format!("/{path}") == TMPFILES {
                (path, mode, tmpfiles.as_bytes().to_vec())
            } else {
                (path, mode, bytes)
            }
        })
        .collect();
    release_deb::build(
        "1.2.3".parse().expect("version"),
        release_deb::Platform::LinuxX86_64,
        &files,
    )
    .expect("deb")
}

/// The package's tmpfiles.d file with the scratch mount point closed, as the package of
/// komira-ai/jobscheduler#1013 had it.
pub(crate) fn closed_scratch() -> String {
    let closed = PACKAGED.replace(
        "d /var/lib/js-agent/scratch 0711 root root -",
        "d /var/lib/js-agent/scratch 0700 root root -",
    );
    assert_ne!(
        closed, PACKAGED,
        "the packaged file declares the scratch mount point 0711"
    );
    closed
}

/// A `.tar.gz` of the directory `top` holding `files` (name, bytes), as the release packs one.
pub(crate) fn archive(top: &str, files: &[(&str, &[u8])]) -> Vec<u8> {
    let mut builder = tar::Builder::new(Vec::new());
    let mut dir = tar::Header::new_gnu();
    dir.set_entry_type(tar::EntryType::Directory);
    dir.set_mode(0o755);
    dir.set_size(0);
    dir.set_cksum();
    builder
        .append_data(&mut dir, format!("{top}/"), std::io::empty())
        .expect("dir");
    for (name, bytes) in files {
        let mut header = tar::Header::new_gnu();
        header.set_mode(0o755);
        header.set_size(bytes.len() as u64);
        header.set_cksum();
        builder
            .append_data(&mut header, format!("{top}/{name}"), *bytes)
            .expect("file");
    }
    let tar = builder.into_inner().expect("tar");
    let mut gz = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
    std::io::Write::write_all(&mut gz, &tar).expect("gz");
    gz.finish().expect("finish")
}

/// Writes `files` into `dir` and a `SHA256SUMS` listing each, plus the `listed_only` names with
/// a digest of nothing (listed, never read).
pub(crate) fn write_assets(dir: &Path, files: &[(String, Vec<u8>)], listed_only: &[String]) {
    let mut sums = String::new();
    for (name, bytes) in files {
        std::fs::write(dir.join(name), bytes).expect("asset");
        sums.push_str(&format!("{}  {name}\n", Sha256::of(bytes)));
    }
    for name in listed_only {
        sums.push_str(&format!("{}  {name}\n", Sha256::of(b"")));
    }
    std::fs::write(dir.join(SUMS), sums).expect("sums");
}

#[test]
fn the_version_is_the_one_js_agent_archive_of_the_target_the_sums_list() {
    // Catches: a run that installs another platform's release, or guesses among two.
    let dir = scratch("version");
    let names = |names: &[&str]| names.iter().map(|n| (*n).to_owned()).collect::<Vec<_>>();
    write_assets(
        &dir,
        &[],
        &names(&[
            "js-agent-1.2.3-x86_64-unknown-linux-musl.tar.gz",
            "js-agent-1.2.3-aarch64-apple-darwin.tar.gz",
            "js-agent-1.2.x-aarch64-unknown-linux-musl.tar.gz",
            "js-1.2.3-x86_64-unknown-linux-musl.tar.gz",
        ]),
    );
    assert_eq!(version(&dir, Platform::LinuxAmd64).expect("amd64"), "1.2.3");
    assert_eq!(version(&dir, Platform::MacosArm64).expect("macos"), "1.2.3");
    assert_eq!(
        version(&dir, Platform::LinuxArm64).unwrap_err(),
        Error::Failed(
            "SHA256SUMS names 0 js-agent archives for aarch64-unknown-linux-musl, not one: []"
                .to_owned()
        )
    );

    write_assets(
        &dir,
        &[],
        &names(&[
            "js-agent-1.2.3-x86_64-unknown-linux-musl.tar.gz",
            "js-agent-1.2.4-x86_64-unknown-linux-musl.tar.gz",
        ]),
    );
    assert_eq!(
        version(&dir, Platform::LinuxAmd64).unwrap_err(),
        Error::Failed(
            "SHA256SUMS names 2 js-agent archives for x86_64-unknown-linux-musl, not one: [\"1.2.3\", \"1.2.4\"]"
                .to_owned()
        )
    );

    let empty = scratch("version-none");
    let Err(Error::Spawn { what, .. }) = version(&empty, Platform::LinuxAmd64) else {
        panic!("a missing sums file is a read error");
    };
    assert_eq!(what, format!("read {}", empty.join(SUMS).display()));
}

#[test]
fn the_files_installed_are_the_agent_the_client_and_the_server_unless_one_is_given() {
    // Catches: a Linux run that installs the archive instead of the package, or a macOS run that
    // asks for a lease server the release does not ship.
    assert_eq!(
        needed("1.2.3", Platform::LinuxAmd64, false),
        [
            "js-agent_1.2.3_amd64.deb",
            "js-1.2.3-x86_64-unknown-linux-musl.tar.gz",
            "js-lease-server-1.2.3-x86_64-unknown-linux-musl.tar.gz",
        ]
    );
    assert_eq!(
        needed("1.2.3", Platform::LinuxArm64, false),
        [
            "js-agent_1.2.3_arm64.deb",
            "js-1.2.3-aarch64-unknown-linux-musl.tar.gz",
            "js-lease-server-1.2.3-aarch64-unknown-linux-musl.tar.gz",
        ]
    );
    assert_eq!(
        needed("1.2.3", Platform::MacosArm64, true),
        [
            "js-agent-1.2.3-aarch64-apple-darwin.tar.gz",
            "js-1.2.3-aarch64-apple-darwin.tar.gz",
        ]
    );
}

#[test]
fn every_file_installed_must_be_listed_present_and_of_its_digest() {
    // Catches: an install of a file the release does not vouch for: unlisted, missing, or with
    // other bytes than the sums say.
    let dir = scratch("verify");
    write_assets(
        &dir,
        &[
            ("good".to_owned(), b"good".to_vec()),
            ("bad".to_owned(), b"bad".to_vec()),
        ],
        &["missing".to_owned()],
    );
    std::fs::write(dir.join("bad"), b"other").expect("tamper");
    let names = |names: &[&str]| names.iter().map(|n| (*n).to_owned()).collect::<Vec<_>>();
    assert_eq!(verify(&dir, &names(&["good"])), Ok(()));
    let Err(Error::Refused(problems)) =
        verify(&dir, &names(&["good", "bad", "missing", "unlisted"]))
    else {
        panic!("refused");
    };
    assert_eq!(
        problems,
        [
            format!(
                "bad: sha256 {}, SHA256SUMS says {}",
                Sha256::of(b"other"),
                Sha256::of(b"bad")
            ),
            "missing: No such file or directory (os error 2)".to_owned(),
            "unlisted: not listed in SHA256SUMS".to_owned(),
        ]
    );
    let empty = scratch("verify-none");
    assert!(matches!(
        verify(&empty, &names(&["good"])),
        Err(Error::Spawn { .. })
    ));
}

#[test]
fn a_tmpfiles_file_is_read_as_systemd_reads_its_directory_lines() {
    // Catches: a later line read over the first (systemd applies the first), or a mode read as
    // decimal.
    let text = "# a comment\nd /a 0711 root root -\nd /a 0700 root root -\nf /file 0600 - - -\nd /b rwx root root -\n\nd /c 0750\n";
    assert_eq!(
        directories(text),
        BTreeMap::from([
            ("/a".to_owned(), Some(0o711)),
            ("/b".to_owned(), None),
            ("/c".to_owned(), Some(0o750)),
        ])
    );
    assert!(searchable(0o711) && searchable(0o701) && !searchable(0o700) && !searchable(0o750));
}

#[test]
fn the_packaged_tmpfiles_file_opens_the_walk_and_the_one_of_1013_does_not() {
    // Catches: the package of komira-ai/jobscheduler#1013, whose tmpfiles.d file gave the scratch
    // mount point 0700, so that no job's ids could reach its run directory.
    assert_eq!(walk_problems(PACKAGED), Vec::<String>::new());
    assert_eq!(
        walk_problems(&closed_scratch()),
        [
            "/usr/lib/tmpfiles.d/js-agent-crun.conf gives /var/lib/js-agent/scratch mode 0700: a job's ids cannot search it on the way to the run directory (others need x)"
        ]
    );
    assert_eq!(
        walk_problems(
            "d /var/lib/js-agent 0711 root root -\nd /var/lib/js-agent/scratch 7x1 root root -\n"
        ),
        [
            "/usr/lib/tmpfiles.d/js-agent-crun.conf gives /var/lib/js-agent/scratch a mode that is not octal",
            "/usr/lib/tmpfiles.d/js-agent-crun.conf does not declare /var/lib/js-agent/scratch/runs",
        ]
    );
}

#[test]
fn the_package_is_judged_by_the_tmpfiles_file_its_own_bytes_hold() {
    // Catches: a check that reads the repository's file instead of the published package's.
    let dir = scratch("deb");
    let good = dir.join("good.deb");
    let closed = dir.join("closed.deb");
    std::fs::write(&good, deb_with(PACKAGED)).expect("good");
    std::fs::write(&closed, deb_with(&closed_scratch())).expect("closed");
    assert_eq!(check_deb(&good), Ok(()));
    assert_eq!(
        check_deb(&closed),
        Err(Error::Refused(vec![
            "/usr/lib/tmpfiles.d/js-agent-crun.conf gives /var/lib/js-agent/scratch mode 0700: a job's ids cannot search it on the way to the run directory (others need x)".to_owned()
        ]))
    );
    let foreign = dir.join("foreign.deb");
    std::fs::write(&foreign, b"not a package").expect("foreign");
    assert_eq!(
        check_deb(&foreign),
        Err(Error::Failed(
            "not a Debian package: no ar magic".to_owned()
        ))
    );
    let Err(Error::Spawn { what, .. }) = check_deb(&dir.join("absent.deb")) else {
        panic!("an absent package is a read error");
    };
    assert_eq!(what, format!("read {}", dir.join("absent.deb").display()));
}

#[test]
fn an_archive_unpacks_to_the_directory_named_like_it() {
    // Catches: a program looked for where the archive did not put it, or a broken archive taken.
    let dir = scratch("unpack");
    let into = dir.join("into");
    let name = "js-1.2.3-x86_64-unknown-linux-musl";
    let archive_path = dir.join(format!("{name}.tar.gz"));
    std::fs::write(&archive_path, archive(name, &[("js", b"client")])).expect("archive");
    let top = unpack(&archive_path, &into).expect("unpack");
    assert_eq!(top, into.join(name));
    assert_eq!(std::fs::read(top.join("js")).expect("js"), b"client");

    let broken = dir.join("broken.tar.gz");
    std::fs::write(&broken, b"not gzip").expect("broken");
    let Err(Error::Spawn { what, .. }) = unpack(&broken, &into) else {
        panic!("a broken archive is refused");
    };
    assert_eq!(what, format!("unpack {}", broken.display()));
    let Err(Error::Spawn { what, .. }) = unpack(&dir.join("absent.tar.gz"), &into) else {
        panic!("an absent archive is refused");
    };
    assert_eq!(
        what,
        format!("unpack {}", dir.join("absent.tar.gz").display())
    );
}
