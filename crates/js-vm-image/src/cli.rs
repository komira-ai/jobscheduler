//! `js-vm-image`: the build actions and the test of the guest image (images/vm-guest/defs.bzl
//! writes each command line).
//!
//! ```text
//! js-vm-image deb-tree --out <dir> <package.deb>...
//! js-vm-image kernel --src <dir> --toolchain <dir> --libs <dir> --base-config <file>
//!     --fragment <file> --work <dir> --vmlinux <file> --config <file> [--jobs <n>]
//! js-vm-image rootfs --base <root.tar.xz> [--drop <path>]... [--deb <package.deb>]...
//!     [--file <dest>=<src>:<mode>]...
//!     [--dir <dest>:<mode>]... [--link <dest>=<target>]... --e2fsprogs <dir> --label <label>
//!     --work <dir> --out <file>
//! js-vm-image image --name <name> --kernel <file> --rootfs <file> --out <dir> --reference <file>
//! js-vm-image check --image <dir> --reference <file> --config <file> --fragment <file>
//!     --e2fsprogs <dir> --unit <path> --flag <flag> --marker <file>
//! js-vm-image payload --version <version> --driver <file> --firecracker <tgz>
//!     --firecracker-version <vX.Y.Z> --image <dir> --work <dir> --out <file>
//! js-vm-image payload-check --deb <file> --marker <file>
//! ```
//!
//! Exit status 0 on success, 1 when the action failed (the reason on stderr), 2 for a command
//! line it does not take.

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use clap::{Parser, Subcommand};

use crate::archive::{self, How, MERGED};
use crate::exec::{Exec, System};
use crate::rootfs::Add;
use crate::tree::{Kind, Node, Policy, Tree};
use crate::{Error, check, io, kernel, manifest, payload, payload_read, rootfs};

/// The build actions and the test of the Linux VM guest image.
#[derive(Debug, Parser)]
#[command(name = "js-vm-image")]
pub struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Debug, Subcommand)]
enum Command {
    /// The files of Debian packages as one directory, `/usr` merged and every link inside it.
    DebTree {
        /// The directory to make; it must not exist.
        #[arg(long)]
        out: PathBuf,
        /// The packages.
        #[arg(required = true)]
        debs: Vec<PathBuf>,
    },
    /// The kernel and its built config.
    Kernel {
        /// The unpacked kernel source.
        #[arg(long)]
        src: PathBuf,
        /// The toolchain (a deb-tree).
        #[arg(long)]
        toolchain: PathBuf,
        /// The toolchain's run-time libraries the system lacks (a deb-tree).
        #[arg(long)]
        libs: PathBuf,
        /// Firecracker's published guest config.
        #[arg(long)]
        base_config: PathBuf,
        /// The image's config fragment.
        #[arg(long)]
        fragment: PathBuf,
        /// The build directory, left empty.
        #[arg(long)]
        work: PathBuf,
        /// Where `vmlinux` goes.
        #[arg(long)]
        vmlinux: PathBuf,
        /// Where the built `.config` goes.
        #[arg(long)]
        config: PathBuf,
        /// make's jobs; the machine's CPUs when not given.
        #[arg(long)]
        jobs: Option<usize>,
    },
    /// The root file system.
    Rootfs {
        /// The base root archive.
        #[arg(long)]
        base: PathBuf,
        /// A path of the base the image leaves out, with everything under it.
        #[arg(long = "drop")]
        drops: Vec<String>,
        /// A package installed over the base.
        #[arg(long = "deb")]
        debs: Vec<PathBuf>,
        /// A file the image adds: `<dest>=<src>:<octal mode>`.
        #[arg(long = "file", value_parser = parse_file)]
        files: Vec<Add>,
        /// A directory the image adds: `<dest>:<octal mode>`.
        #[arg(long = "dir", value_parser = parse_dir)]
        dirs: Vec<Add>,
        /// A symbolic link the image adds: `<dest>=<target>`.
        #[arg(long = "link", value_parser = parse_link)]
        links: Vec<Add>,
        /// e2fsprogs's files (a deb-tree).
        #[arg(long)]
        e2fsprogs: PathBuf,
        /// The file system's label.
        #[arg(long)]
        label: String,
        /// The working directory, left empty.
        #[arg(long)]
        work: PathBuf,
        /// The image file to write.
        #[arg(long)]
        out: PathBuf,
    },
    /// The image directory and its reference.
    Image {
        /// The image's name.
        #[arg(long)]
        name: String,
        /// The built `vmlinux`.
        #[arg(long)]
        kernel: PathBuf,
        /// The built `rootfs.ext4`.
        #[arg(long)]
        rootfs: PathBuf,
        /// The image directory to make.
        #[arg(long)]
        out: PathBuf,
        /// Where the reference `<name>@sha256:<hex>` goes.
        #[arg(long)]
        reference: PathBuf,
    },
    /// The image's test.
    Check {
        /// The image directory.
        #[arg(long)]
        image: PathBuf,
        /// The image target's reference.
        #[arg(long)]
        reference: PathBuf,
        /// The built kernel's config.
        #[arg(long)]
        config: PathBuf,
        /// The image's config fragment.
        #[arg(long)]
        fragment: PathBuf,
        /// e2fsprogs's files (a deb-tree).
        #[arg(long)]
        e2fsprogs: PathBuf,
        /// The guest agent's unit, a path in the root file system.
        #[arg(long)]
        unit: String,
        /// The flag the unit must pass.
        #[arg(long, allow_hyphen_values = true)]
        flag: String,
        /// The marker written on a pass.
        #[arg(long)]
        marker: PathBuf,
    },
    /// The VM payload package.
    Payload {
        /// The package's version.
        #[arg(long)]
        version: String,
        /// The built `js-vmm`.
        #[arg(long)]
        driver: PathBuf,
        /// Firecracker's release archive for x86_64.
        #[arg(long)]
        firecracker: PathBuf,
        /// The release's version, `v<X.Y.Z>`.
        #[arg(long)]
        firecracker_version: String,
        /// The guest image directory.
        #[arg(long)]
        image: PathBuf,
        /// The working directory, emptied first.
        #[arg(long)]
        work: PathBuf,
        /// The package file to write; it must not exist.
        #[arg(long)]
        out: PathBuf,
    },
    /// The VM payload package's test.
    PayloadCheck {
        /// The package.
        #[arg(long)]
        deb: PathBuf,
        /// The marker written on a pass: the package's version and the image's reference.
        #[arg(long)]
        marker: PathBuf,
    },
}

/// An octal mode.
fn mode(text: &str) -> Result<u32, String> {
    u32::from_str_radix(text, 8)
        .ok()
        .filter(|m| *m <= 0o7777)
        .ok_or_else(|| format!("{text:?} is not an octal mode"))
}

/// `<dest>=<src>:<mode>`.
fn parse_file(text: &str) -> Result<Add, String> {
    let (dest, rest) = text.split_once('=').ok_or("not <dest>=<src>:<mode>")?;
    let (src, m) = rest.rsplit_once(':').ok_or("not <dest>=<src>:<mode>")?;
    Ok(Add::File {
        dest: dest.to_owned(),
        src: src.into(),
        mode: mode(m)?,
    })
}

/// `<dest>:<mode>`.
fn parse_dir(text: &str) -> Result<Add, String> {
    let (dest, m) = text.rsplit_once(':').ok_or("not <dest>:<mode>")?;
    Ok(Add::Dir {
        dest: dest.to_owned(),
        mode: mode(m)?,
    })
}

/// `<dest>=<target>`.
fn parse_link(text: &str) -> Result<Add, String> {
    let (dest, target) = text.split_once('=').ok_or("not <dest>=<target>")?;
    Ok(Add::Link {
        dest: dest.to_owned(),
        target: target.to_owned(),
    })
}

/// `path` made absolute against the working directory.
fn absolute(path: &Path) -> Result<PathBuf, Error> {
    std::path::absolute(path).map_err(io(format!("resolve {}", path.display())))
}

/// The directory of the packages `debs` at `out`.
fn deb_tree(out: &Path, debs: &[PathBuf]) -> Result<(), Error> {
    let mut tree = Tree::new(out)?;
    let how = How {
        policy: Policy::Keep,
        merged_usr: true,
        relative_links: true,
    };
    for deb in debs {
        archive::add_deb(
            &mut tree,
            &deb.display().to_string(),
            &archive::read(deb)?,
            how,
        )?;
    }
    MERGED
        .iter()
        .try_for_each(|top| {
            tree.add(
                top,
                Node::root_owned(Kind::Symlink(format!("usr/{top}")), 0o777),
                &mut &b""[..],
                Policy::Keep,
            )
        })
        .and_then(|()| tree.seal())
}

/// Runs the action `cli` names, its programs through `exec`.
///
/// # Errors
///
/// The action's.
pub fn run(cli: Cli, exec: &mut dyn Exec) -> Result<(), Error> {
    match cli.command {
        Command::DebTree { out, debs } => deb_tree(&out, &debs),
        Command::Kernel {
            src,
            toolchain,
            libs,
            base_config,
            fragment,
            work,
            vmlinux,
            config,
            jobs,
        } => {
            let spec = kernel::Spec {
                src: absolute(&src)?,
                toolchain: absolute(&toolchain)?,
                libs: absolute(&libs)?,
                base_config,
                fragment,
                work: absolute(&work)?,
                vmlinux,
                config,
                jobs: jobs.unwrap_or_else(|| {
                    std::thread::available_parallelism().map_or(1, std::num::NonZero::get)
                }),
            };
            kernel::build(&spec, exec)
        }
        Command::Rootfs {
            base,
            drops,
            debs,
            files,
            dirs,
            links,
            e2fsprogs,
            label,
            work,
            out,
        } => {
            let spec = rootfs::Spec {
                base,
                drops,
                debs,
                adds: dirs.into_iter().chain(files).chain(links).collect(),
                e2fsprogs,
                label,
                work,
                out,
            };
            rootfs::build(&spec, exec).map(drop)
        }
        Command::Image {
            name,
            kernel,
            rootfs,
            out,
            reference,
        } => {
            let named = manifest::write(&name, &kernel, &rootfs, &out)?;
            std::fs::write(&reference, format!("{named}\n"))
                .map_err(io(format!("write {}", reference.display())))
        }
        Command::Check {
            image,
            reference,
            config,
            fragment,
            e2fsprogs,
            unit,
            flag,
            marker,
        } => check::run(
            &check::Spec {
                image,
                reference,
                config,
                fragment,
                e2fsprogs,
                unit,
                flag,
                marker,
            },
            exec,
        ),
        Command::Payload {
            version,
            driver,
            firecracker,
            firecracker_version,
            image,
            work,
            out,
        } => {
            let inputs = payload::Inputs {
                version,
                driver,
                firecracker,
                firecracker_version,
                image,
                work,
            };
            payload::build(&inputs, &out).map(drop)
        }
        Command::PayloadCheck { deb, marker } => {
            let checked = payload_read::check(&deb)?;
            let text = format!("{} {}\n", checked.version, checked.reference);
            std::fs::write(&marker, text).map_err(io(format!("write {}", marker.display())))
        }
    }
}

/// The program: parses `args` (the program's name first) and runs the action.
#[must_use]
pub fn main(args: impl IntoIterator<Item = OsString>) -> ExitCode {
    match Cli::try_parse_from(args) {
        Err(e) => {
            let _ = e.print();
            ExitCode::from(if e.use_stderr() { 2 } else { 0 })
        }
        Ok(cli) => match run(cli, &mut System) {
            Ok(()) => ExitCode::SUCCESS,
            Err(e) => {
                eprintln!("js-vm-image: {e}");
                ExitCode::FAILURE
            }
        },
    }
}

#[cfg(test)]
mod tests {
    use std::fs;

    use js_testkit::dir::TestDir;
    use tar::EntryType;

    use super::*;
    use crate::archive::tests::{E, deb_of, tar_of};
    use crate::exec::{Cmd, Output};

    fn cli(words: &[&str]) -> Cli {
        Cli::try_parse_from(std::iter::once("js-vm-image").chain(words.iter().copied()))
            .expect("parse")
    }

    /// Records the programs; makes what each would.
    #[derive(Default)]
    struct Fake {
        ran: Vec<Cmd>,
    }

    impl Exec for Fake {
        fn run(&mut self, cmd: &Cmd) -> Result<Output, Error> {
            self.ran.push(cmd.clone());
            let name = cmd
                .program
                .file_name()
                .unwrap_or_default()
                .to_string_lossy()
                .into_owned();
            let last = |n: usize| PathBuf::from(&cmd.args[cmd.args.len() - n]);
            match name.as_str() {
                "make" if cmd.args.last().is_some_and(|a| a == "vmlinux") => {
                    let work =
                        PathBuf::from(cmd.args[2].to_string_lossy().trim_start_matches("O="));
                    fs::write(work.join("vmlinux"), b"ELF").expect("vmlinux");
                }
                "mkfs.ext4" => fs::write(last(2), b"ext4").expect("image"),
                _ => {}
            }
            let stdout = if name == "debugfs" && cmd.args[0] == "-R" {
                b"ExecStart=/k serve --root-guest\n".to_vec()
            } else {
                Vec::new()
            };
            Ok(Output {
                stdout,
                stderr: Vec::new(),
            })
        }
    }

    /// Catches a deb-tree whose packages are not merged into `/usr`, that lacks the merged top
    /// links a sysroot needs, or whose programs cannot run.
    #[test]
    fn deb_tree_merges_links_and_seals() {
        use std::os::unix::fs::PermissionsExt as _;
        let dir = TestDir::under(std::env::temp_dir(), "cli-deb-tree");
        let deb = dir.join("p.deb");
        let tar = tar_of(&[
            E {
                path: "./bin/",
                kind: EntryType::Directory,
                mode: 0o755,
                owner: (0, 0),
                data: b"",
                pax: &[],
            },
            E {
                path: "./bin/make",
                kind: EntryType::Regular,
                mode: 0o755,
                owner: (0, 0),
                data: b"elf",
                pax: &[],
            },
        ]);
        fs::write(&deb, deb_of(&tar)).expect("deb");
        let out = dir.join("tree");
        let args = [
            "deb-tree",
            "--out",
            out.to_str().expect("utf-8"),
            deb.to_str().expect("utf-8"),
        ];
        run(cli(&args), &mut Fake::default()).expect("deb-tree");
        assert_eq!(
            fs::read(out.join("bin/make")).expect("through the link"),
            b"elf"
        );
        assert_eq!(
            fs::metadata(out.join("usr/bin/make"))
                .expect("meta")
                .permissions()
                .mode()
                & 0o777,
            0o755
        );
        for top in MERGED {
            assert_eq!(
                fs::read_link(out.join(top)).expect("link"),
                Path::new("usr").join(top)
            );
        }
        let err = run(cli(&args), &mut Fake::default()).expect_err("exists");
        assert!(err.to_string().starts_with("make "), "{err}");
        let nowhere = dir.join("absent/x");
        let absent = [
            "deb-tree",
            "--out",
            nowhere.to_str().expect("utf-8"),
            deb.to_str().expect("utf-8"),
        ];
        assert!(run(cli(&absent), &mut Fake::default()).is_err());
        let missing = dir.join("t2");
        let gone = dir.join("absent.deb");
        let args = [
            "deb-tree",
            "--out",
            missing.to_str().expect("utf-8"),
            gone.to_str().expect("utf-8"),
        ];
        let err = run(cli(&args), &mut Fake::default()).expect_err("missing deb");
        assert!(
            err.to_string()
                .starts_with(&format!("read {}", gone.display())),
            "{err}"
        );
        let junk = dir.join("junk.deb");
        fs::write(&junk, b"not an ar archive").expect("junk");
        let t3 = dir.join("t3");
        let args = [
            "deb-tree",
            "--out",
            t3.to_str().expect("utf-8"),
            junk.to_str().expect("utf-8"),
        ];
        let err = run(cli(&args), &mut Fake::default()).expect_err("not a deb");
        assert_eq!(
            err.to_string(),
            format!("{}: not an ar archive", junk.display())
        );
    }

    /// Catches a kernel action that passes make a relative path (make runs in another directory)
    /// or no job count, and an image action that writes no reference.
    #[test]
    fn kernel_image_and_check_actions() {
        let dir = TestDir::under(std::env::temp_dir(), "cli-actions");
        let p = |name: &str| dir.join(name).display().to_string();
        fs::write(dir.join("base"), "CONFIG_A=y\n").expect("base");
        fs::write(dir.join("frag"), "CONFIG_A=y\n").expect("frag");
        let mut fake = Fake::default();
        let kernel_args = [
            "kernel",
            "--src",
            "src",
            "--toolchain",
            "tc",
            "--libs",
            "libs",
            "--base-config",
            &p("base"),
            "--fragment",
            &p("frag"),
            "--work",
            &p("work"),
            "--vmlinux",
            &p("vmlinux"),
            "--config",
            &p("config"),
        ];
        run(cli(&kernel_args), &mut fake).expect("kernel");
        let make = &fake.ran[0];
        let cwd = std::env::current_dir().expect("cwd");
        assert_eq!(make.args[1], cwd.join("src").into_os_string());
        assert!(
            make.args
                .iter()
                .any(|a| a.to_string_lossy().starts_with("-j"))
        );
        let mut with_jobs = kernel_args.to_vec();
        with_jobs.extend(["--jobs", "3"]);
        run(cli(&with_jobs), &mut fake).expect("kernel");
        assert!(
            fake.ran
                .last()
                .expect("make")
                .args
                .contains(&OsString::from("-j3"))
        );

        let image_args = [
            "image",
            "--name",
            "blackbox",
            "--kernel",
            &p("vmlinux"),
            "--rootfs",
            &p("base"),
            "--out",
            &p("image"),
            "--reference",
            &p("ref"),
        ];
        run(cli(&image_args), &mut fake).expect("image");
        let reference = fs::read_to_string(dir.join("ref")).expect("ref");
        let manifest = fs::read(dir.join("image/manifest.json")).expect("manifest");
        assert_eq!(
            reference,
            format!("{}\n", manifest::reference("blackbox", &manifest))
        );
        let image_args = [
            "image",
            "--name",
            "blackbox",
            "--kernel",
            &p("vmlinux"),
            "--rootfs",
            &p("base"),
            "--out",
            &p("image2"),
            "--reference",
            &p("absent/ref"),
        ];
        assert!(
            run(cli(&image_args), &mut fake)
                .expect_err("reference")
                .to_string()
                .starts_with("write ")
        );

        let check_args = [
            "check",
            "--image",
            &p("image"),
            "--reference",
            &p("ref"),
            "--config",
            &p("config"),
            "--fragment",
            &p("frag"),
            "--e2fsprogs",
            &p("e2fs"),
            "--unit",
            "/u",
            "--flag",
            "--root-guest",
            "--marker",
            &p("passed"),
        ];
        run(cli(&check_args), &mut fake).expect("check");
        assert!(dir.join("passed").is_file());
    }

    /// Catches a rootfs action that drops a kind of addition, adds a directory after the files
    /// it holds, reads a mode as decimal, or does not pass on a path of the base to leave out.
    #[test]
    fn rootfs_action_and_its_additions() {
        let dir = TestDir::under(std::env::temp_dir(), "cli-rootfs");
        let p = |name: &str| dir.join(name).display().to_string();
        let dir_entry = |path| E {
            path,
            kind: EntryType::Directory,
            mode: 0o755,
            owner: (0, 0),
            data: b"",
            pax: &[],
        };
        let tar = tar_of(&[dir_entry("./"), dir_entry("./boot/")]);
        let mut xz = Vec::new();
        lzma_rs::xz_compress(&mut &tar[..], &mut xz).expect("xz");
        fs::write(dir.join("root.tar.xz"), xz).expect("base");
        fs::write(dir.join("unit"), "[Service]\n").expect("unit");
        let args = [
            "rootfs",
            "--base",
            &p("root.tar.xz"),
            "--drop",
            "/boot",
            "--file",
            &format!("/etc/u.service={}:644", p("unit")),
            "--dir",
            "/etc:755",
            "--link",
            "/etc/m.service=/dev/null",
            "--e2fsprogs",
            &p("e2fs"),
            "--label",
            "root",
            "--work",
            &p("work"),
            "--out",
            &p("rootfs.ext4"),
        ];
        let mut fake = Fake::default();
        run(cli(&args), &mut fake).expect("rootfs");
        assert_eq!(fake.ran.len(), 4);
        let mut gone = args;
        gone[4] = "/gone";
        let err = run(cli(&gone), &mut Fake::default()).expect_err("drop");
        assert_eq!(
            err.to_string(),
            "tree entry \"gone\": it is not a path of the tree"
        );
        assert_eq!(
            parse_file("/a=/b:c:0755").expect("file"),
            Add::File {
                dest: "/a".into(),
                src: "/b:c".into(),
                mode: 0o755
            }
        );
        assert_eq!(
            parse_dir("/d:1777").expect("dir"),
            Add::Dir {
                dest: "/d".into(),
                mode: 0o1777
            }
        );
        assert_eq!(
            parse_link("/l=/t").expect("link"),
            Add::Link {
                dest: "/l".into(),
                target: "/t".into()
            }
        );
        assert_eq!(
            parse_file("/a").expect_err("file"),
            "not <dest>=<src>:<mode>"
        );
        assert_eq!(
            parse_file("/a=/b").expect_err("file"),
            "not <dest>=<src>:<mode>"
        );
        assert_eq!(parse_dir("/d").expect_err("dir"), "not <dest>:<mode>");
        assert_eq!(
            parse_dir("/d:9").expect_err("dir"),
            "\"9\" is not an octal mode"
        );
        assert_eq!(
            parse_dir("/d:17777").expect_err("dir"),
            "\"17777\" is not an octal mode"
        );
        assert_eq!(parse_link("/l").expect_err("link"), "not <dest>=<target>");
    }

    /// Catches a relative path that cannot be resolved taken as it is.
    #[test]
    fn absolute_refuses_an_empty_path() {
        assert!(
            absolute(Path::new(""))
                .expect_err("empty")
                .to_string()
                .starts_with("resolve ")
        );
    }

    /// Asserts that `payload` writes the package its flags name and `payload-check` passes it,
    /// writing the version and the image's reference as its marker, and that `payload-check` of
    /// a package that fails writes no marker. Catches flags that reach the build in other places,
    /// and a test target marked passed for a package that is wrong.
    #[test]
    fn payload_builds_the_package_and_payload_check_marks_it() {
        let fixture = crate::payload::tests::Fixture::new("cli-payload");
        let inputs = &fixture.inputs;
        let deb = fixture.dir.join("js-vm-payload.deb");
        let marker = fixture.dir.join("passed");
        let path = |p: &Path| p.display().to_string();
        let words = [
            "payload".to_owned(),
            "--version".to_owned(),
            "1.2.3".to_owned(),
            "--driver".to_owned(),
            path(&inputs.driver),
            "--firecracker".to_owned(),
            path(&inputs.firecracker),
            "--firecracker-version".to_owned(),
            inputs.firecracker_version.clone(),
            "--image".to_owned(),
            path(&inputs.image),
            "--work".to_owned(),
            path(&inputs.work),
            "--out".to_owned(),
            path(&deb),
        ];
        let words: Vec<&str> = words.iter().map(String::as_str).collect();
        run(cli(&words), &mut Fake::default()).expect("payload");
        let check = |deb: &Path| {
            let words = [
                "payload-check",
                "--deb",
                &path(deb),
                "--marker",
                &path(&marker),
            ];
            run(cli(&words), &mut Fake::default())
        };
        check(&deb).expect("payload-check");
        assert_eq!(
            fs::read_to_string(&marker).expect("marker"),
            format!("1.2.3 {}\n", fixture.reference)
        );
        fs::remove_file(&marker).expect("remove");
        let other = fixture.dir.join("not-a-package.deb");
        fs::write(&other, b"not a package").expect("write");
        assert!(check(&other).is_err());
        assert!(!marker.exists());
    }
}
