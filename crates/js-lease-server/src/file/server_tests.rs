//! The tests of reading the `[server]` table.

use super::*;

/// Asserts that a ceiling of 30 days is accepted and one a second longer is refused,
/// naming the key. It catches a ceiling above the longest wall time that passes as valid.
#[test]
fn a_ceiling_above_thirty_days_is_refused_naming_the_key() {
    let s = Section::open(toml::Table::new(), "server.".to_owned());
    let longest = super::super::lifetime::LONGEST;
    assert!(check_ceiling(&s, longest).is_ok());
    let said = check_ceiling(&s, longest + Duration::from_secs(1))
        .unwrap_err()
        .to_string();
    assert_eq!(
        said,
        "server.max_lease_wall: must not be longer than 30 days"
    );
}

/// The text of the refusal of the `[server]` table `text`.
fn refusal(text: &str) -> String {
    let table: toml::Table = text.parse().unwrap();
    read_server(table).err().unwrap().to_string()
}

/// The cold size the `[server]` table with its required keys and `extra` gives.
fn cold_of(extra: &str) -> Result<ColdSize, String> {
    let required = "state_file = \"js\"\nboot = \"initialise\"\nclient_token_file = \"t\"";
    let table: toml::Table = format!("{required}\n{extra}").parse().unwrap();
    let server = read_server(table).map_err(|err| err.to_string())?;
    Ok(server.agents.cold())
}

/// Asserts that `cold_cpu_millis` and `cold_memory_bytes` are read as given, each on its
/// own, from their least (250 and 1 GiB) up to the most CPU (4294967295); that left out
/// each is its default (22000 and 4 GiB, not anything of a host); and that a value under the
/// least, negative or not an integer is refused at start naming the key and what it must be.
/// Catches a key that is not read, a key read into the other dimension, and a cold size of
/// no CPU or under the estimator's least memory.
#[test]
fn the_cold_size_keys_are_read_each_on_its_own_and_refused_out_of_range() {
    let none = ColdSize {
        cpu_millis: 22_000,
        memory_bytes: 4 << 30,
    };
    assert_eq!(cold_of(""), Ok(none));
    assert_eq!(ColdSize::default(), none);
    let farm = "cold_cpu_millis = 2000\ncold_memory_bytes = 8589934592";
    let read = cold_of(farm).unwrap();
    assert_eq!((read.cpu_millis, read.memory_bytes), (2000, 8 << 30));
    let least = cold_of("cold_cpu_millis = 250\ncold_memory_bytes = 1073741824").unwrap();
    assert_eq!((least.cpu_millis, least.memory_bytes), (250, 1 << 30));
    let most = cold_of("cold_cpu_millis = 4294967295").unwrap();
    assert_eq!(most.cpu_millis, u64::from(u32::MAX));
    let cpu = cold_of("cold_cpu_millis = 2000").unwrap();
    assert_eq!((cpu.cpu_millis, cpu.memory_bytes), (2000, 4 << 30));
    let memory = cold_of("cold_memory_bytes = 8589934592").unwrap();
    assert_eq!((memory.cpu_millis, memory.memory_bytes), (22_000, 8 << 30));
    let cpu_range = "server.cold_cpu_millis: must be from 250 to 4294967295";
    let memory_range = "server.cold_memory_bytes: must be from 1073741824 to 18446744073709551615";
    for (extra, said) in [
        ("cold_cpu_millis = 249", cpu_range),
        ("cold_cpu_millis = 0", cpu_range),
        ("cold_cpu_millis = 4294967296", cpu_range),
        (
            "cold_cpu_millis = -1",
            "server.cold_cpu_millis: must not be negative",
        ),
        (
            "cold_cpu_millis = \"2000\"",
            "server.cold_cpu_millis: must be an integer",
        ),
        (
            "cold_cpu_millis = 2.5",
            "server.cold_cpu_millis: must be an integer",
        ),
        ("cold_memory_bytes = 1073741823", memory_range),
        ("cold_memory_bytes = 0", memory_range),
        (
            "cold_memory_bytes = \"8GiB\"",
            "server.cold_memory_bytes: must be an integer",
        ),
    ] {
        assert_eq!(cold_of(extra), Err(said.to_owned()), "{extra}");
    }
}

/// The cold memory of each operating system the `[server]` table with its required keys
/// and `extra` gives.
fn cold_on_of(extra: &str) -> Result<ColdMemoryOn, String> {
    let required = "state_file = \"js\"\nboot = \"initialise\"\nclient_token_file = \"t\"";
    let table: toml::Table = format!("{required}\n{extra}").parse().unwrap();
    let server = read_server(table).map_err(|err| err.to_string())?;
    Ok(server.agents.cold_memory_on())
}

/// Asserts that `cold_memory_bytes_on` is read as a table of each operating system's
/// bytes, from the least (1 GiB), and that left out it names none; and that a value that is
/// not a whole number of bytes, one under the least, an empty name or a key that is not a
/// table is refused at start naming the key and what is wrong. Catches a table that is not
/// read, an entry under the estimator's least memory, and a name no job could give.
#[test]
fn the_cold_memory_of_each_os_is_read_and_refused_out_of_range() {
    assert_eq!(cold_on_of(""), Ok(ColdMemoryOn::default()));
    let both = "cold_memory_bytes_on = { macos = 4294967296, linux = 1073741824 }";
    let entries = [("macos".to_owned(), 4 << 30), ("linux".to_owned(), 1 << 30)];
    assert_eq!(
        cold_on_of(both),
        Ok(ColdMemoryOn::new(entries.into_iter().collect()))
    );
    let key = "server.cold_memory_bytes_on";
    for (extra, said) in [
        (
            "cold_memory_bytes_on = { macos = \"4GiB\" }",
            format!("{key}: macos: must be a whole number of bytes"),
        ),
        (
            "cold_memory_bytes_on = { macos = -1 }",
            format!("{key}: macos: must be a whole number of bytes"),
        ),
        (
            "cold_memory_bytes_on = { macos = 1073741823 }",
            format!("{key}: macos: 1073741823 is below the least, 1073741824 (1 GiB)"),
        ),
        (
            "cold_memory_bytes_on = { \"\" = 4294967296 }",
            format!("{key}: the operating system is empty"),
        ),
        (
            "cold_memory_bytes_on = 4294967296",
            format!("{key}: must be a table"),
        ),
    ] {
        assert_eq!(cold_on_of(extra), Err(said), "{extra}");
    }
}

/// The cold CPU of each operating system the `[server]` table with its required keys and
/// `extra` gives.
fn cold_cpu_on_of(extra: &str) -> Result<ColdCpuOn, String> {
    let required = "state_file = \"js\"\nboot = \"initialise\"\nclient_token_file = \"t\"";
    let table: toml::Table = format!("{required}\n{extra}").parse().unwrap();
    let server = read_server(table).map_err(|err| err.to_string())?;
    Ok(server.agents.cold_cpu_on())
}

/// Asserts that `cold_cpu_millis_on` is read as a table of each operating system's
/// millicores, from the least (250) to the most (4294967295), beside the cold memory of
/// `cold_memory_bytes_on` and apart from it, and that left out it names none; and that a
/// value that is not a whole number of millicores, one under the least or over the most, an
/// empty name or a key that is not a table is refused at start naming the key and what is
/// wrong. Catches a table that is not read, one read into the cold memory's place, an entry
/// under the estimator's least CPU, and a name no job could give.
#[test]
fn the_cold_cpu_of_each_os_is_read_and_refused_out_of_range() {
    assert_eq!(cold_cpu_on_of(""), Ok(ColdCpuOn::default()));
    let both = "cold_cpu_millis_on = { macos = 250, linux = 4294967295 }\n\
                cold_memory_bytes_on = { macos = 4294967296 }";
    let entries = [
        ("macos".to_owned(), 250),
        ("linux".to_owned(), 4_294_967_295),
    ];
    assert_eq!(
        cold_cpu_on_of(both),
        Ok(ColdCpuOn::new(entries.into_iter().collect()))
    );
    let memory = [("macos".to_owned(), 4 << 30)];
    assert_eq!(
        cold_on_of(both),
        Ok(ColdMemoryOn::new(memory.into_iter().collect()))
    );
    let key = "server.cold_cpu_millis_on";
    let range = "is not from 250 (a quarter core) to 4294967295";
    for (extra, said) in [
        (
            "cold_cpu_millis_on = { macos = \"1000m\" }",
            format!("{key}: macos: must be a whole number of millicores"),
        ),
        (
            "cold_cpu_millis_on = { macos = -1 }",
            format!("{key}: macos: must be a whole number of millicores"),
        ),
        (
            "cold_cpu_millis_on = { macos = 249 }",
            format!("{key}: macos: 249 {range}"),
        ),
        (
            "cold_cpu_millis_on = { macos = 4294967296 }",
            format!("{key}: macos: 4294967296 {range}"),
        ),
        (
            "cold_cpu_millis_on = { \"\" = 1000 }",
            format!("{key}: the operating system is empty"),
        ),
        (
            "cold_cpu_millis_on = 1000",
            format!("{key}: must be a table"),
        ),
    ] {
        assert_eq!(cold_cpu_on_of(extra), Err(said), "{extra}");
    }
}

/// Asserts that `server.default_ttl` and `server.max_ttl` are told as unknown keys, as
/// any key the section does not read is, and that the list of known keys names neither.
#[test]
fn a_ttl_key_is_an_unknown_key() {
    let head = "known: ";
    for key in ["default_ttl", "max_ttl"] {
        let said = refusal(&format!("{key} = \"60s\""));
        assert!(
            said.starts_with(&format!("server.{key}: unknown field; {head}")),
            "{said}"
        );
        assert!(!said[said.find(head).unwrap()..].contains("ttl"), "{said}");
    }
}
