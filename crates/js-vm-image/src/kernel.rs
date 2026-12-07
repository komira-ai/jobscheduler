//! The kernel: the pinned upstream source, configured from Firecracker's published guest config
//! with the image's fragment over it ([`crate::kconfig`]), built out of tree with a toolchain
//! of pinned Ubuntu 24.04 packages.
//!
//! The toolchain is two `deb-tree` directories. `toolchain` holds every package the build needs
//! (make, gcc 13, binutils, flex, bison, bc, and the headers and libraries the build's own host
//! programs link: libc, libelf, libcrypto): it is on `PATH`, and the host compiler's sysroot.
//! `libs` holds only the libraries those programs load at run time that the build machine's
//! system lacks (gcc's isl, mpc and mpfr, binutils', bc's readline, libelf): it is
//! `LD_LIBRARY_PATH`. It holds no C library: every program runs on the build machine's, which
//! must be at least the sysroot's (glibc 2.39), since the toolchain's programs were linked
//! against that one.
//!
//! The build is `make olddefconfig` (the kernel resolves the merged config's dependencies),
//! then `make vmlinux`. The built `.config` must hold every option of the fragment
//! ([`crate::kconfig::unmet`]), or the build fails naming each one.

use std::ffi::OsString;
use std::fs;
use std::path::{Path, PathBuf};

use crate::exec::{Cmd, Exec};
use crate::kconfig;
use crate::{Error, MTIME, fresh, io};

/// The compiler, by the name its package gives it, found on `PATH`.
pub const GCC: &str = "x86_64-linux-gnu-gcc-13";

/// One build of the kernel. Every path is absolute: make runs in another directory.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Spec {
    /// The unpacked kernel source.
    pub src: PathBuf,
    /// The toolchain's files (a `deb-tree`).
    pub toolchain: PathBuf,
    /// The toolchain's run-time libraries that the system lacks (a `deb-tree`).
    pub libs: PathBuf,
    /// Firecracker's published guest config.
    pub base_config: PathBuf,
    /// The image's fragment.
    pub fragment: PathBuf,
    /// The build directory (made if missing), left empty at the end.
    pub work: PathBuf,
    /// Where the built `vmlinux` goes.
    pub vmlinux: PathBuf,
    /// Where the built `.config` goes.
    pub config: PathBuf,
    /// How many jobs make runs at once.
    pub jobs: usize,
}

/// `make <target>` of `spec`'s source into its build directory, with the toolchain.
#[must_use]
pub fn make(spec: &Spec, target: &str) -> Cmd {
    let mut path = OsString::from(spec.toolchain.join("usr/bin"));
    path.push(":/usr/bin:/bin");
    let mut hostcc = OsString::from(format!("HOSTCC={GCC} --sysroot="));
    hostcc.push(&spec.toolchain);
    let mut src = OsString::from("O=");
    src.push(&spec.work);
    Cmd::new(spec.toolchain.join("usr/bin/make"))
        .arg("-C")
        .arg(&spec.src)
        .arg(src)
        .arg("ARCH=x86_64")
        .arg(format!("CC={GCC}"))
        .arg(hostcc)
        .arg(format!("KBUILD_BUILD_TIMESTAMP=@{MTIME}"))
        .arg("KBUILD_BUILD_USER=build")
        .arg("KBUILD_BUILD_HOST=build")
        .arg(format!("-j{}", spec.jobs))
        .arg(target)
        .env("PATH", path)
        .env(
            "LD_LIBRARY_PATH",
            spec.libs.join("usr/lib/x86_64-linux-gnu"),
        )
        .env("M4", spec.toolchain.join("usr/bin/m4"))
        .env("BISON_PKGDATADIR", spec.toolchain.join("usr/share/bison"))
        .env("TMPDIR", spec.work.join(".tmp"))
}

/// Reads `path` as text.
fn text(path: &Path) -> Result<String, Error> {
    fs::read_to_string(path).map_err(io(format!("read {}", path.display())))
}

/// Builds the kernel `spec` describes, running make through `exec`.
///
/// # Errors
///
/// [`Error::Malformed`] when the fragment is not one; [`Error::Failed`] when make fails;
/// [`Error::Check`] naming each option of the fragment the built config does not set as asked;
/// [`Error::Io`] when a file cannot be read, written or copied.
pub fn build(spec: &Spec, exec: &mut dyn Exec) -> Result<(), Error> {
    let fragment = kconfig::fragment(&spec.fragment.display().to_string(), &text(&spec.fragment)?)?;
    let base = text(&spec.base_config)?;
    fresh(&spec.work)?;
    let tmp = spec.work.join(".tmp");
    fs::create_dir(&tmp).map_err(io(format!("make {}", tmp.display())))?;
    let config = spec.work.join(".config");
    fs::write(&config, kconfig::merge(&base, &fragment))
        .map_err(io(format!("write {}", config.display())))?;
    exec.run(&make(spec, "olddefconfig"))?;
    exec.run(&make(spec, "vmlinux"))?;
    let unmet = kconfig::unmet(&fragment, &text(&config)?);
    if !unmet.is_empty() {
        return Err(Error::Check(format!(
            "the built kernel config does not set every option of {}: {}",
            spec.fragment.display(),
            unmet.join("; ")
        )));
    }
    for (from, to) in [
        (spec.work.join("vmlinux"), &spec.vmlinux),
        (config, &spec.config),
    ] {
        fs::copy(&from, to).map_err(io(format!("copy {} to {}", from.display(), to.display())))?;
    }
    fresh(&spec.work)
}

#[cfg(test)]
mod tests {
    use js_testkit::dir::TestDir;

    use super::*;
    use crate::exec::Output;

    /// Answers as make would: `olddefconfig` rewrites `.config` (here: turns `CONFIG_OFF` off),
    /// `vmlinux` writes the kernel.
    struct Make {
        targets: Vec<String>,
        fail: bool,
    }

    impl Exec for Make {
        fn run(&mut self, cmd: &Cmd) -> Result<Output, Error> {
            let target = cmd
                .args
                .last()
                .expect("target")
                .to_string_lossy()
                .into_owned();
            let work = PathBuf::from(
                cmd.args[2]
                    .to_string_lossy()
                    .strip_prefix("O=")
                    .expect("O="),
            );
            assert!(work.join(".tmp").is_dir(), "TMPDIR exists");
            self.targets.push(target.clone());
            if self.fail {
                return Err(Error::Failed {
                    program: "make".into(),
                    status: "exit status: 2".into(),
                    detail: "its output is above".into(),
                });
            }
            if target == "olddefconfig" {
                let config = fs::read_to_string(work.join(".config")).expect("config");
                fs::write(
                    work.join(".config"),
                    config.replace("CONFIG_OFF=y", "# CONFIG_OFF is not set"),
                )
                .expect("write");
            } else {
                fs::write(work.join("vmlinux"), b"ELF").expect("vmlinux");
            }
            Ok(Output::default())
        }
    }

    fn spec(dir: &Path, fragment: &str) -> Spec {
        fs::write(
            dir.join("base.config"),
            "CONFIG_A=m\n# CONFIG_B is not set\n",
        )
        .expect("base");
        fs::write(dir.join("fragment.config"), fragment).expect("fragment");
        Spec {
            src: dir.join("src"),
            toolchain: dir.join("tc"),
            libs: dir.join("libs"),
            base_config: dir.join("base.config"),
            fragment: dir.join("fragment.config"),
            work: dir.join("work"),
            vmlinux: dir.join("vmlinux"),
            config: dir.join("config"),
            jobs: 8,
        }
    }

    /// Catches a make run without the toolchain's sysroot, libraries, m4 or bison data, with a
    /// build stamp that changes from build to build, or in the source tree.
    #[test]
    fn make_runs_out_of_tree_with_the_toolchain() {
        let dir = TestDir::under(std::env::temp_dir(), "kernel-make");
        let s = spec(&dir, "");
        let cmd = make(&s, "vmlinux");
        let d = |p: &Path| p.display().to_string();
        assert_eq!(cmd.program, s.toolchain.join("usr/bin/make"));
        let args: Vec<String> = cmd
            .args
            .iter()
            .map(|a| a.to_string_lossy().into_owned())
            .collect();
        assert_eq!(
            args,
            [
                "-C".to_owned(),
                d(&s.src),
                format!("O={}", d(&s.work)),
                "ARCH=x86_64".to_owned(),
                format!("CC={GCC}"),
                format!("HOSTCC={GCC} --sysroot={}", d(&s.toolchain)),
                "KBUILD_BUILD_TIMESTAMP=@1788220800".to_owned(),
                "KBUILD_BUILD_USER=build".to_owned(),
                "KBUILD_BUILD_HOST=build".to_owned(),
                "-j8".to_owned(),
                "vmlinux".to_owned(),
            ]
        );
        let env: Vec<(String, String)> = cmd
            .env
            .iter()
            .map(|(k, v)| {
                (
                    k.to_string_lossy().into_owned(),
                    v.to_string_lossy().into_owned(),
                )
            })
            .collect();
        assert_eq!(
            env,
            [
                (
                    "PATH".to_owned(),
                    format!("{}:/usr/bin:/bin", d(&s.toolchain.join("usr/bin")))
                ),
                (
                    "LD_LIBRARY_PATH".to_owned(),
                    d(&s.libs.join("usr/lib/x86_64-linux-gnu"))
                ),
                ("M4".to_owned(), d(&s.toolchain.join("usr/bin/m4"))),
                (
                    "BISON_PKGDATADIR".to_owned(),
                    d(&s.toolchain.join("usr/share/bison"))
                ),
                ("TMPDIR".to_owned(), d(&s.work.join(".tmp"))),
            ]
        );
    }

    /// Catches a build that skips olddefconfig, does not put the fragment over the base, keeps
    /// its build directory, or copies out something other than what make built.
    #[test]
    fn build_configures_builds_and_copies_out() {
        let dir = TestDir::under(std::env::temp_dir(), "kernel-build");
        let s = spec(&dir, "CONFIG_A=y\nCONFIG_B=y\nCONFIG_C=\"quiet\"\n");
        let mut make = Make {
            targets: Vec::new(),
            fail: false,
        };
        build(&s, &mut make).expect("build");
        assert_eq!(make.targets, ["olddefconfig", "vmlinux"]);
        assert_eq!(fs::read(&s.vmlinux).expect("vmlinux"), b"ELF");
        assert_eq!(
            fs::read_to_string(&s.config).expect("config"),
            "CONFIG_A=y\nCONFIG_B=y\nCONFIG_C=\"quiet\"\n"
        );
        assert_eq!(fs::read_dir(&s.work).expect("work").count(), 0);
    }

    /// Catches a kernel built without an option of the fragment (the resolution turned it off)
    /// passed as good, and a failed make or a missing input passed over.
    #[test]
    fn build_fails_on_an_unmet_option_a_failed_make_and_a_missing_input() {
        let dir = TestDir::under(std::env::temp_dir(), "kernel-unmet");
        let s = spec(&dir, "CONFIG_A=y\nCONFIG_OFF=y\n");
        let err = build(
            &s,
            &mut Make {
                targets: Vec::new(),
                fail: false,
            },
        )
        .expect_err("unmet");
        assert_eq!(
            err.to_string(),
            format!(
                "the built kernel config does not set every option of {}: CONFIG_OFF: wanted y, built n",
                s.fragment.display()
            )
        );
        assert!(!s.vmlinux.exists());
        let err = build(
            &s,
            &mut Make {
                targets: Vec::new(),
                fail: true,
            },
        )
        .expect_err("make");
        assert_eq!(err.to_string(), "make: exit status: 2: its output is above");

        let s = spec(&dir, "CONFIG_A y\n");
        assert!(matches!(
            build(
                &s,
                &mut Make {
                    targets: Vec::new(),
                    fail: false
                }
            ),
            Err(Error::Malformed { .. })
        ));
        let mut s = spec(&dir, "CONFIG_A=y\n");
        s.base_config = dir.join("absent");
        let err = build(
            &s,
            &mut Make {
                targets: Vec::new(),
                fail: false,
            },
        )
        .expect_err("absent");
        assert!(err.to_string().starts_with("read "), "{err}");
        s.base_config = dir.join("base.config");
        s.vmlinux = dir.join("absent/vmlinux");
        let err = build(
            &s,
            &mut Make {
                targets: Vec::new(),
                fail: false,
            },
        )
        .expect_err("copy");
        assert!(err.to_string().starts_with("copy "), "{err}");
        s.work = dir.join("base.config/w");
        let err = build(
            &s,
            &mut Make {
                targets: Vec::new(),
                fail: false,
            },
        )
        .expect_err("work");
        assert!(err.to_string().starts_with("make "), "{err}");
    }
}
