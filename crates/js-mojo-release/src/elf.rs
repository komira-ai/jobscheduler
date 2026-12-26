//! Reads what an ELF64 little-endian file asks of the loader: the libraries it needs and the
//! directories it searches for them. Every offset is checked, so a damaged file is an error
//! and never a panic.

/// DT_NULL, the end of the dynamic table.
const DT_NULL: u64 = 0;
/// DT_NEEDED, the name of a library the file needs.
const DT_NEEDED: u64 = 1;
/// DT_STRTAB, the virtual address of the string table.
const DT_STRTAB: u64 = 5;
/// DT_RPATH, the older run path, used only when there is no DT_RUNPATH.
const DT_RPATH: u64 = 15;
/// DT_RUNPATH, the run path.
const DT_RUNPATH: u64 = 29;
/// PT_LOAD, a segment the loader maps.
const PT_LOAD: u32 = 1;
/// PT_DYNAMIC, the segment of the dynamic table.
const PT_DYNAMIC: u32 = 2;

/// What a file's dynamic section says.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Dynamic {
    /// The names of the libraries the file needs, in the order the file lists them.
    pub needed: Vec<String>,
    /// The run path entries (DT_RUNPATH, or DT_RPATH when there is no DT_RUNPATH), split at
    /// each colon; empty when the file has none.
    pub run_path: Vec<String>,
}

/// One program header, the four fields this reader uses.
struct Segment {
    kind: u32,
    offset: u64,
    vaddr: u64,
    filesz: u64,
}

/// Reads `N` bytes at `at`, or nothing when they are not all inside `bytes`.
fn read<const N: usize>(bytes: &[u8], at: u64) -> Option<[u8; N]> {
    usize::try_from(at)
        .ok()
        .and_then(|start| bytes.get(start..))
        .and_then(|rest| rest.first_chunk::<N>())
        .copied()
}

fn u16_at(bytes: &[u8], at: u64) -> Option<u16> {
    read(bytes, at).map(u16::from_le_bytes)
}

fn u32_at(bytes: &[u8], at: u64) -> Option<u32> {
    read(bytes, at).map(u32::from_le_bytes)
}

fn u64_at(bytes: &[u8], at: u64) -> Option<u64> {
    read(bytes, at).map(u64::from_le_bytes)
}

/// The program headers, or nothing when the table is not inside the file.
fn segments(bytes: &[u8]) -> Option<Vec<Segment>> {
    u64_at(bytes, 0x20)
        .zip(u16_at(bytes, 0x36))
        .zip(u16_at(bytes, 0x38))
        .and_then(|((phoff, size), count)| {
            (0..u64::from(count))
                .map(|i| {
                    let at = i.saturating_mul(u64::from(size)).saturating_add(phoff);
                    u32_at(bytes, at)
                        .zip(u64_at(bytes, at.saturating_add(8)))
                        .zip(u64_at(bytes, at.saturating_add(16)))
                        .zip(u64_at(bytes, at.saturating_add(32)))
                        .map(|(((kind, offset), vaddr), filesz)| Segment {
                            kind,
                            offset,
                            vaddr,
                            filesz,
                        })
                })
                .collect()
        })
}

/// The text from `at` up to its NUL, or nothing when `at` is outside the file or no NUL follows.
fn string_at(bytes: &[u8], at: Option<u64>) -> Option<String> {
    at.and_then(|at| usize::try_from(at).ok())
        .and_then(|at| bytes.get(at..))
        .and_then(|rest| {
            rest.iter()
                .position(|&byte| byte == 0)
                .and_then(|end| rest.get(..end))
        })
        .map(|text| String::from_utf8_lossy(text).into_owned())
}

/// Reads the dynamic section of an ELF file. A 64-bit little-endian file with no PT_DYNAMIC is
/// static and needs nothing. The error says why the file cannot be read, in words that follow
/// the file's name ("lib/x.so is not a 64-bit little-endian ELF file").
pub fn read_dynamic(bytes: &[u8]) -> Result<Dynamic, &'static str> {
    if bytes.get(4..6) != Some(&[2u8, 1][..]) {
        return Err("is not a 64-bit little-endian ELF file");
    }
    let segments = segments(bytes).ok_or("has program headers outside the file")?;
    let Some(dynamic) = segments.iter().find(|s| s.kind == PT_DYNAMIC) else {
        return Ok(Dynamic::default());
    };
    let table = usize::try_from(dynamic.offset)
        .ok()
        .zip(usize::try_from(dynamic.filesz).ok())
        .and_then(|(start, len)| start.checked_add(len).and_then(|end| bytes.get(start..end)))
        .ok_or("has a dynamic section outside the file")?;

    let mut needed = Vec::new();
    let (mut strtab, mut runpath, mut rpath) = (None, None, None);
    for entry in table.chunks_exact(16) {
        // `chunks_exact` gives whole 16-byte entries, so both reads succeed; the fallbacks only
        // give the reads a value without a branch of their own.
        let tag = u64_at(entry, 0).unwrap_or(DT_NULL);
        let val = u64_at(entry, 8).unwrap_or(0);
        match tag {
            DT_NULL => break,
            DT_NEEDED => needed.push(val),
            DT_STRTAB => strtab = Some(val),
            DT_RPATH => rpath = Some(val),
            DT_RUNPATH => runpath = Some(val),
            _ => {}
        }
    }

    let strtab = strtab.ok_or("has no string table")?;
    let base = segments
        .iter()
        .filter(|s| s.kind == PT_LOAD)
        .find_map(|s| {
            let into = strtab.checked_sub(s.vaddr)?;
            (into < s.filesz)
                .then_some(into)
                .and_then(|into| s.offset.checked_add(into))
        })
        .ok_or("has a string table outside every loadable segment")?;
    let name = |val: u64| {
        string_at(bytes, base.checked_add(val))
            .ok_or("has a name or run path that is not NUL-terminated inside the file")
    };
    Ok(Dynamic {
        needed: needed
            .into_iter()
            .map(name)
            .collect::<Result<Vec<_>, _>>()?,
        run_path: runpath
            .or(rpath)
            .map(name)
            .transpose()?
            .map_or_else(Vec::new, |path| path.split(':').map(String::from).collect()),
    })
}

#[cfg(test)]
mod tests {
    use super::{Dynamic, read_dynamic};
    use crate::testutil::Elf;

    fn names(list: &[&str]) -> Vec<String> {
        list.iter().map(|s| s.to_string()).collect()
    }

    /// A file with needs and a run path reads back both, the run path split at colons.
    #[test]
    fn reads_needed_names_and_a_run_path_split_at_colons() {
        let bytes = Elf::new(&["libc.so.6", "libm.so.6"])
            .runpath("$ORIGIN/../lib:$ORIGIN")
            .build();
        assert_eq!(
            read_dynamic(&bytes),
            Ok(Dynamic {
                needed: names(&["libc.so.6", "libm.so.6"]),
                run_path: names(&["$ORIGIN/../lib", "$ORIGIN"]),
            })
        );
    }

    /// DT_RUNPATH wins over DT_RPATH when a file has both.
    #[test]
    fn prefers_runpath_over_rpath() {
        let bytes = Elf::new(&["libc.so.6"])
            .runpath("$ORIGIN/a")
            .rpath("$ORIGIN/b")
            .build();
        assert_eq!(
            read_dynamic(&bytes).unwrap().run_path,
            names(&["$ORIGIN/a"])
        );
    }

    /// DT_RPATH is the run path when there is no DT_RUNPATH.
    #[test]
    fn uses_rpath_when_there_is_no_runpath() {
        let bytes = Elf::new(&["libc.so.6"]).rpath("$ORIGIN/b").build();
        assert_eq!(
            read_dynamic(&bytes).unwrap().run_path,
            names(&["$ORIGIN/b"])
        );
    }

    /// A file with neither run path entry has an empty run path.
    #[test]
    fn a_file_without_a_run_path_has_an_empty_one() {
        let bytes = Elf::new(&["libc.so.6"]).build();
        assert_eq!(read_dynamic(&bytes).unwrap().run_path, Vec::<String>::new());
    }

    /// A file with no PT_DYNAMIC is static and needs nothing.
    #[test]
    fn a_file_without_a_dynamic_segment_needs_nothing() {
        let bytes = Elf::new(&[]).no_dynamic().build();
        assert_eq!(read_dynamic(&bytes), Ok(Dynamic::default()));
    }

    /// A 32-bit file is refused.
    #[test]
    fn refuses_a_file_that_is_not_64_bit() {
        let bytes = Elf::new(&[]).class(1).build();
        assert_eq!(
            read_dynamic(&bytes),
            Err("is not a 64-bit little-endian ELF file")
        );
    }

    /// A big-endian file is refused.
    #[test]
    fn refuses_a_file_that_is_not_little_endian() {
        let bytes = Elf::new(&[]).data(2).build();
        assert_eq!(
            read_dynamic(&bytes),
            Err("is not a 64-bit little-endian ELF file")
        );
    }

    /// A file too short to hold its class byte is refused.
    #[test]
    fn refuses_a_file_that_ends_in_the_magic() {
        assert_eq!(
            read_dynamic(b"\x7fELF"),
            Err("is not a 64-bit little-endian ELF file")
        );
    }

    /// A program header table past the end of the file is refused.
    #[test]
    fn refuses_program_headers_outside_the_file() {
        let bytes = Elf::new(&[]).phoff(1 << 40).build();
        assert_eq!(
            read_dynamic(&bytes),
            Err("has program headers outside the file")
        );
    }

    /// A file whose header stops before the program header fields is refused.
    #[test]
    fn refuses_a_header_cut_short() {
        let mut bytes = Elf::new(&[]).build();
        bytes.truncate(0x30);
        assert_eq!(
            read_dynamic(&bytes),
            Err("has program headers outside the file")
        );
    }

    /// A dynamic segment that starts past the end of the file is refused.
    #[test]
    fn refuses_a_dynamic_section_outside_the_file() {
        let bytes = Elf::new(&["libc.so.6"]).dynamic_offset(1 << 40).build();
        assert_eq!(
            read_dynamic(&bytes),
            Err("has a dynamic section outside the file")
        );
    }

    /// A dynamic segment whose size overflows the file is refused.
    #[test]
    fn refuses_a_dynamic_section_whose_size_overflows() {
        let bytes = Elf::new(&["libc.so.6"]).dynamic_size(u64::MAX).build();
        assert_eq!(
            read_dynamic(&bytes),
            Err("has a dynamic section outside the file")
        );
    }

    /// A dynamic table without DT_STRTAB is refused.
    #[test]
    fn refuses_a_dynamic_table_without_a_string_table() {
        let bytes = Elf::new(&["libc.so.6"]).no_strtab().build();
        assert_eq!(read_dynamic(&bytes), Err("has no string table"));
    }

    /// A string table address outside every PT_LOAD is refused.
    #[test]
    fn refuses_a_string_table_outside_every_loadable_segment() {
        let bytes = Elf::new(&["libc.so.6"]).strtab_address(1 << 40).build();
        assert_eq!(
            read_dynamic(&bytes),
            Err("has a string table outside every loadable segment")
        );
    }

    /// A string table address below the only PT_LOAD is refused.
    #[test]
    fn refuses_a_string_table_below_the_loadable_segment() {
        let bytes = Elf::new(&["libc.so.6"])
            .load_vaddr(1 << 20)
            .strtab_address(8)
            .build();
        assert_eq!(
            read_dynamic(&bytes),
            Err("has a string table outside every loadable segment")
        );
    }

    /// A segment's virtual address is mapped to its file offset.
    #[test]
    fn maps_the_string_table_through_the_loadable_segment() {
        let bytes = Elf::new(&["libc.so.6"]).load_vaddr(0x4000).build();
        assert_eq!(read_dynamic(&bytes).unwrap().needed, names(&["libc.so.6"]));
    }

    /// A name offset past the end of the file is refused.
    #[test]
    fn refuses_a_name_offset_past_the_end() {
        let bytes = Elf::new(&["libc.so.6"]).first_name_offset(1 << 20).build();
        assert_eq!(
            read_dynamic(&bytes),
            Err("has a name or run path that is not NUL-terminated inside the file")
        );
    }

    /// A name offset that overflows is refused.
    #[test]
    fn refuses_a_name_offset_that_overflows() {
        let bytes = Elf::new(&["libc.so.6"]).first_name_offset(u64::MAX).build();
        assert_eq!(
            read_dynamic(&bytes),
            Err("has a name or run path that is not NUL-terminated inside the file")
        );
    }

    /// A run path with no NUL before the end of the file is refused.
    #[test]
    fn refuses_a_run_path_without_a_nul() {
        let bytes = Elf::new(&["libc.so.6"]).runpath("$ORIGIN").no_nul().build();
        assert_eq!(
            read_dynamic(&bytes),
            Err("has a name or run path that is not NUL-terminated inside the file")
        );
    }

    /// A last name with no NUL before the end of the file is refused.
    #[test]
    fn refuses_a_name_without_a_nul() {
        let bytes = Elf::new(&["libc.so.6"]).no_nul().build();
        assert_eq!(
            read_dynamic(&bytes),
            Err("has a name or run path that is not NUL-terminated inside the file")
        );
    }

    /// A dynamic section that stops inside an entry ignores that entry and reads the rest.
    #[test]
    fn a_dynamic_section_cut_inside_an_entry_loses_the_rest() {
        let bytes = Elf::new(&["libc.so.6"]).dynamic_size(24).build();
        assert_eq!(read_dynamic(&bytes), Err("has no string table"));
    }
}
