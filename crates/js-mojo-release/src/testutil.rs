//! Test-only builder of small ELF64 files, with a knob for each defect the reader refuses.

/// An ELF64 little-endian file under construction: one PT_LOAD over the whole file, one
/// PT_DYNAMIC, a dynamic table and a string table.
pub struct Elf {
    needed: Vec<String>,
    runpath: Option<String>,
    rpath: Option<String>,
    class: u8,
    data: u8,
    phoff: Option<u64>,
    dyn_offset: Option<u64>,
    dyn_size: Option<u64>,
    strtab_address: Option<u64>,
    load_vaddr: u64,
    first_name_offset: Option<u64>,
    no_nul: bool,
    no_strtab: bool,
    no_dynamic: bool,
}

impl Elf {
    /// A well-formed file that needs `needed`.
    pub fn new(needed: &[&str]) -> Elf {
        Elf {
            needed: needed.iter().map(|s| s.to_string()).collect(),
            runpath: None,
            rpath: None,
            class: 2,
            data: 1,
            phoff: None,
            dyn_offset: None,
            dyn_size: None,
            strtab_address: None,
            load_vaddr: 0,
            first_name_offset: None,
            no_nul: false,
            no_strtab: false,
            no_dynamic: false,
        }
    }

    /// Sets DT_RUNPATH.
    pub fn runpath(mut self, path: &str) -> Elf {
        self.runpath = Some(path.to_string());
        self
    }

    /// Sets DT_RPATH.
    pub fn rpath(mut self, path: &str) -> Elf {
        self.rpath = Some(path.to_string());
        self
    }

    /// Sets the class byte.
    pub fn class(mut self, class: u8) -> Elf {
        self.class = class;
        self
    }

    /// Sets the data (byte order) byte.
    pub fn data(mut self, data: u8) -> Elf {
        self.data = data;
        self
    }

    /// Moves the program header table to `phoff`.
    pub fn phoff(mut self, phoff: u64) -> Elf {
        self.phoff = Some(phoff);
        self
    }

    /// Points PT_DYNAMIC at `offset`.
    pub fn dynamic_offset(mut self, offset: u64) -> Elf {
        self.dyn_offset = Some(offset);
        self
    }

    /// Gives PT_DYNAMIC the file size `size`.
    pub fn dynamic_size(mut self, size: u64) -> Elf {
        self.dyn_size = Some(size);
        self
    }

    /// Points DT_STRTAB at `address`.
    pub fn strtab_address(mut self, address: u64) -> Elf {
        self.strtab_address = Some(address);
        self
    }

    /// Maps the PT_LOAD at `vaddr` instead of 0.
    pub fn load_vaddr(mut self, vaddr: u64) -> Elf {
        self.load_vaddr = vaddr;
        self
    }

    /// Gives the first DT_NEEDED the string offset `offset`.
    pub fn first_name_offset(mut self, offset: u64) -> Elf {
        self.first_name_offset = Some(offset);
        self
    }

    /// Cuts the NUL that ends the last string.
    pub fn no_nul(mut self) -> Elf {
        self.no_nul = true;
        self
    }

    /// Leaves DT_STRTAB out.
    pub fn no_strtab(mut self) -> Elf {
        self.no_strtab = true;
        self
    }

    /// Leaves PT_DYNAMIC out.
    pub fn no_dynamic(mut self) -> Elf {
        self.no_dynamic = true;
        self
    }

    /// The file's bytes.
    pub fn build(self) -> Vec<u8> {
        let mut strings = vec![0u8];
        let mut add = |text: &str| {
            let at = strings.len() as u64;
            strings.extend_from_slice(text.as_bytes());
            strings.push(0);
            at
        };
        let mut entries: Vec<(u64, u64)> = Vec::new();
        for name in &self.needed {
            entries.push((1, add(name)));
        }
        if let (Some(first), Some(entry)) = (self.first_name_offset, entries.first_mut()) {
            entry.1 = first;
        }
        if let Some(path) = &self.runpath {
            entries.push((29, add(path)));
        }
        if let Some(path) = &self.rpath {
            entries.push((15, add(path)));
        }
        if self.no_nul {
            strings.pop();
        }
        entries.push((14, 0));
        let phnum: u64 = if self.no_dynamic { 1 } else { 2 };
        let dyn_at = 64 + 56 * phnum;
        let count = entries.len() as u64 + 2;
        let str_at = dyn_at + 16 * count;
        if !self.no_strtab {
            let address = self.strtab_address.unwrap_or(self.load_vaddr + str_at);
            entries.push((5, address));
        }
        entries.push((0, 0));
        let total = str_at + strings.len() as u64;

        let mut out = vec![0u8; 64];
        out[..4].copy_from_slice(b"\x7fELF");
        out[4] = self.class;
        out[5] = self.data;
        out[6] = 1;
        out[0x20..0x28].copy_from_slice(&self.phoff.unwrap_or(64).to_le_bytes());
        out[0x36..0x38].copy_from_slice(&56u16.to_le_bytes());
        out[0x38..0x3a].copy_from_slice(&(phnum as u16).to_le_bytes());
        let mut header = |kind: u32, offset: u64, vaddr: u64, filesz: u64| {
            let mut ph = vec![0u8; 56];
            ph[..4].copy_from_slice(&kind.to_le_bytes());
            ph[8..16].copy_from_slice(&offset.to_le_bytes());
            ph[16..24].copy_from_slice(&vaddr.to_le_bytes());
            ph[32..40].copy_from_slice(&filesz.to_le_bytes());
            out.extend_from_slice(&ph);
        };
        header(1, 0, self.load_vaddr, total);
        if !self.no_dynamic {
            header(
                2,
                self.dyn_offset.unwrap_or(dyn_at),
                self.load_vaddr + dyn_at,
                self.dyn_size.unwrap_or(16 * entries.len() as u64),
            );
        }
        for (tag, val) in &entries {
            out.extend_from_slice(&tag.to_le_bytes());
            out.extend_from_slice(&val.to_le_bytes());
        }
        // The table is padded to the size the string table's address assumes.
        out.resize(str_at as usize, 0);
        out.extend_from_slice(&strings);
        out
    }
}
