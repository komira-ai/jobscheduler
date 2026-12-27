# js-mojo-release

What the release holds the Mojo `js` to before it ships it. The Rust programs of the release are
static. The Mojo program is not: komira's bundle ships it as a launcher, the program's library and
the vendor runtime libraries in one tarball under `<program>-<version>/`, and this checker is the
build action that reads that tarball.

```
js-mojo-release --tarball <archive.tar.gz> --program js --version X.Y.Z --scratch <dir> --out <file>
```

It refuses the archive, naming every defect in one run, unless

- every entry is a regular file or a directory under `<program>-<version>/` (no links, devices,
  absolute paths or `.` and `..` components, so the archive stands alone);
- `bin/<program>` is executable and `VERSION` has the line `version=<version>`;
- every run path entry of every ELF file is `$ORIGIN` or under it, and every library an ELF file
  needs is shipped by the archive (in a directory of its run path, or in `lib/`, where the vendor
  runtime libraries find each other) or is one of glibc's own, which the host provides (glibc 2.34
  or newer);
- the unpacked `bin/<program> --version`, run with an empty environment, prints
  `<program> <version>`.

Only an archive that passes is copied to `--out`; the tree unpacked under `--scratch` is removed
either way. The checker reads each ELF file's dynamic section itself (`src/elf.rs`), so it needs no
tool of the build host.
