//! The MCP access class of every method of the job service: the method option
//! `(buildrules.mcp.access)` of `proto/buildrules/mcp/options.proto`, which an MCP catalog reads
//! to decide whether an agent may call a method as a tool (ACCESS_READ, ACCESS_WRITE) or never
//! (ACCESS_HIDDEN).
//!
//! What is held here, on the real descriptor set [`FILE_DESCRIPTOR_SET`]:
//! - `options.proto` is byte for byte buildrules' file: its sha256 is the one written by hand
//!   below, the same constant buildrules' own hash test holds;
//! - every method of every service in the set has a class the option defines, and the classes
//!   are the ones listed by hand in [`CLASSES`], so a new method is classified on purpose;
//! - a method classed ACCESS_READ has a comment that says "Changes nothing", and one classed
//!   ACCESS_WRITE has a comment that does not: the catalog's lint. It reports a disagreement;
//!   a person decides whether the class or the comment is wrong;
//! - no method that changes state, listed by hand in [`STATE_CHANGING`], is ACCESS_READ.
//!
//! Each check is also run on a copy of the set with one method changed, and must report it.

use std::collections::BTreeSet;

use js_proto::FILE_DESCRIPTOR_SET;
use prost::Message;
use prost_reflect::{DescriptorPool, DynamicMessage, ExtensionDescriptor, MethodDescriptor, Value};

/// The full name of the option.
const ACCESS: &str = "buildrules.mcp.access";

/// The sha256 of `proto/buildrules/mcp/options.proto`, in lower-case hex, written by hand: the
/// value buildrules' `//proto/buildrules/mcp:options_hash` holds its own copy to.
const OPTIONS_SHA256: &str = "084d7ea26cf47a0107b481971c0493dadcc1904888b0311ee6fa0c1685732530";

/// The bytes of the copy.
const OPTIONS_PROTO: &[u8] = include_bytes!("../proto/buildrules/mcp/options.proto");

/// What the comment of an ACCESS_READ method says, and that of an ACCESS_WRITE method does not,
/// each run of white space read as one space; case counts. The catalog's phrase.
const READ_PHRASE: &str = "Changes nothing";

/// The class of each method of `JobService` in the order `service.proto` declares them, as a
/// person signed them off. A method added to the service without a row here fails
/// [`every_method_is_classified`].
const CLASSES: &[(&str, &str)] = &[
    ("SubmitJob", "ACCESS_HIDDEN"),
    ("GetJob", "ACCESS_READ"),
    ("ListJobs", "ACCESS_READ"),
    ("CancelJob", "ACCESS_WRITE"),
    ("GetResult", "ACCESS_READ"),
    ("GetLogs", "ACCESS_HIDDEN"),
    ("ListHosts", "ACCESS_READ"),
    ("CordonHost", "ACCESS_WRITE"),
    ("UncordonHost", "ACCESS_WRITE"),
    ("ClearHostTaint", "ACCESS_HIDDEN"),
    ("RetireHost", "ACCESS_HIDDEN"),
    ("ListPools", "ACCESS_READ"),
    ("ListProviders", "ACCESS_READ"),
    ("GetUsage", "ACCESS_READ"),
];

/// The methods of `JobService` that change state, by name in sorted order, listed by hand from
/// their comments: none of them may be ACCESS_READ.
const STATE_CHANGING: &[&str] = &[
    "CancelJob",
    "ClearHostTaint",
    "CordonHost",
    "RetireHost",
    "SubmitJob",
    "UncordonHost",
];

/// The set's pool.
fn pool() -> DescriptorPool {
    DescriptorPool::decode(FILE_DESCRIPTOR_SET).expect("the descriptor set decodes")
}

/// The option's extension in `pool`.
fn access_extension(pool: &DescriptorPool) -> ExtensionDescriptor {
    pool.get_extension_by_name(ACCESS)
        .expect("the set holds buildrules.mcp.access")
}

/// The class `method` carries: the name of the value of the option, or why it has none the
/// option defines.
fn class_of(method: &MethodDescriptor, access: &ExtensionDescriptor) -> Result<String, String> {
    let options = method.options();
    if !options.has_extension(access) {
        return Err("no access class".to_owned());
    }
    let value = options.get_extension(access);
    let defined = value
        .as_enum_number()
        .and_then(|number| access.kind().as_enum().and_then(|e| e.get_value(number)));
    let Some(enum_value) = defined else {
        return Err(format!(
            "the option holds {value:?}, a value it does not define"
        ));
    };
    match enum_value.name() {
        "ACCESS_UNSPECIFIED" => Err("ACCESS_UNSPECIFIED".to_owned()),
        name => Ok(name.to_owned()),
    }
}

/// Every method of every service in `pool`, in declaration order.
fn methods(pool: &DescriptorPool) -> Vec<MethodDescriptor> {
    pool.services()
        .flat_map(|service| service.methods().collect::<Vec<_>>())
        .collect()
}

/// One line for each method of `pool` with no class the option defines: `<method>: <why>`.
fn unclassified(pool: &DescriptorPool) -> Vec<String> {
    let access = access_extension(pool);
    methods(pool)
        .iter()
        .filter_map(|method| {
            class_of(method, &access)
                .err()
                .map(|why| format!("{}: {why}", method.full_name()))
        })
        .collect()
}

/// The comment of `method`, as the catalog reads it: its leading comment, else its trailing
/// one; None when it has neither or both are blank.
fn comment(method: &MethodDescriptor) -> Option<String> {
    let file = method.parent_file();
    let location = file
        .file_descriptor_proto()
        .source_code_info
        .iter()
        .flat_map(|info| &info.location)
        .find(|location| location.path == method.path())?;
    [location.leading_comments(), location.trailing_comments()]
        .into_iter()
        .find(|text| !text.trim().is_empty())
        .map(str::to_owned)
}

/// Whether `text` says [`READ_PHRASE`], each run of white space in it read as one space.
fn says_changes_nothing(text: &str) -> bool {
    text.split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .contains(READ_PHRASE)
}

/// One line for each method of `pool` whose class its comment disagrees with: ACCESS_READ
/// without [`READ_PHRASE`] or without a comment, ACCESS_WRITE with the phrase or without a
/// comment. An ACCESS_HIDDEN method is never a tool, so its comment is not read.
fn disagreements(pool: &DescriptorPool) -> Vec<String> {
    let access = access_extension(pool);
    let mut found = Vec::new();
    for method in methods(pool) {
        let Ok(class) = class_of(&method, &access) else {
            continue;
        };
        let read = match class.as_str() {
            "ACCESS_READ" => true,
            "ACCESS_WRITE" => false,
            _ => continue,
        };
        let name = method.full_name();
        match comment(&method) {
            None => found.push(format!("{name}: {class}, but it has no comment")),
            Some(text) if read && !says_changes_nothing(&text) => found.push(format!(
                "{name}: ACCESS_READ, but the comment does not say \"{READ_PHRASE}\""
            )),
            Some(text) if !read && says_changes_nothing(&text) => found.push(format!(
                "{name}: ACCESS_WRITE, but the comment says \"{READ_PHRASE}\""
            )),
            Some(_) => {}
        }
    }
    found
}

/// The methods of `JobService` in `pool` that are named in `names` and are ACCESS_READ.
fn reads_among(pool: &DescriptorPool, names: &[&str]) -> Vec<String> {
    let access = access_extension(pool);
    service_methods(pool)
        .into_iter()
        .filter(|method| names.contains(&method.name()))
        .filter(|method| class_of(method, &access).as_deref() == Ok("ACCESS_READ"))
        .map(|method| method.name().to_owned())
        .collect()
}

/// The methods of `jobscheduler.v1.JobService` in `pool`.
fn service_methods(pool: &DescriptorPool) -> Vec<MethodDescriptor> {
    pool.get_service_by_name("jobscheduler.v1.JobService")
        .expect("the set holds the job service")
        .methods()
        .collect()
}

/// A copy of the set with `edit` applied to the method list of `JobService`, each method a
/// `google.protobuf.MethodDescriptorProto` with its options decoded, the custom ones among
/// them. The source info is kept as it is, so a method keeps the comment of its index.
fn edited(edit: impl FnOnce(&mut Vec<Value>, &ExtensionDescriptor)) -> DescriptorPool {
    let pool = pool();
    let access = access_extension(&pool);
    let set_type = pool
        .get_message_by_name("google.protobuf.FileDescriptorSet")
        .expect("the set holds descriptor.proto");
    let mut set = DynamicMessage::decode(set_type, FILE_DESCRIPTOR_SET).expect("the set decodes");
    let files = set
        .get_field_by_name_mut("file")
        .and_then(Value::as_list_mut)
        .expect("a set has files");
    let service_proto = files
        .iter_mut()
        .filter_map(Value::as_message_mut)
        .find(|file| {
            file.get_field_by_name("name").as_deref()
                == Some(&Value::String("jobscheduler/v1/service.proto".to_owned()))
        })
        .expect("the set holds service.proto");
    let service = service_proto
        .get_field_by_name_mut("service")
        .and_then(Value::as_list_mut)
        .and_then(|services| services.first_mut())
        .and_then(Value::as_message_mut)
        .expect("service.proto declares the service");
    let methods = service
        .get_field_by_name_mut("method")
        .and_then(Value::as_list_mut)
        .expect("the service has methods");
    edit(methods, &access);
    DescriptorPool::decode(set.encode_to_vec().as_slice()).expect("the edited set decodes")
}

/// The method of `methods` named `name`.
fn method_named<'a>(methods: &'a mut [Value], name: &str) -> &'a mut DynamicMessage {
    methods
        .iter_mut()
        .filter_map(Value::as_message_mut)
        .find(|method| {
            method.get_field_by_name("name").as_deref() == Some(&Value::String(name.to_owned()))
        })
        .expect("the service has the method")
}

/// The options message of `method`.
fn options_of(method: &mut DynamicMessage) -> &mut DynamicMessage {
    method
        .get_field_by_name_mut("options")
        .and_then(Value::as_message_mut)
        .expect("a method descriptor has options")
}

/// A copy of the set with the class of method `name` set to the option's value `number`.
fn with_class(name: &str, number: i32) -> DescriptorPool {
    edited(|methods, access| {
        options_of(method_named(methods, name)).set_extension(access, Value::EnumNumber(number));
    })
}

/// Asserts that `options.proto` is buildrules' file: its sha256 is the constant written by
/// hand, and the hash below is the standard one (the examples of FIPS 180-4) and moves when one
/// byte is added.
#[test]
fn options_proto_hash_matches() {
    assert_eq!(
        sha256_hex(b""),
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    );
    assert_eq!(
        sha256_hex(b"abc"),
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    );
    assert_eq!(
        sha256_hex(b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
        "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
    );
    assert_eq!(sha256_hex(OPTIONS_PROTO), OPTIONS_SHA256);
    let mut longer = OPTIONS_PROTO.to_vec();
    longer.push(b'\n');
    assert_ne!(sha256_hex(&longer), OPTIONS_SHA256);
}

/// Asserts that every method of every service in the set carries a class the option defines,
/// and that the classes are [`CLASSES`]. On copies of the set it asserts that a method added
/// without the option, one set to ACCESS_UNSPECIFIED and one set to a number the enum does not
/// define are each reported by name, and only they.
#[test]
fn every_method_is_classified() {
    let pool = pool();
    assert_eq!(unclassified(&pool), Vec::<String>::new());
    let access = access_extension(&pool);
    let classes: Vec<(String, String)> = methods(&pool)
        .iter()
        .map(|method| {
            (
                method.full_name().to_owned(),
                class_of(method, &access).expect("every method is classified"),
            )
        })
        .collect();
    let listed: Vec<(String, String)> = CLASSES
        .iter()
        .map(|(name, class)| {
            (
                format!("jobscheduler.v1.JobService.{name}"),
                (*class).to_owned(),
            )
        })
        .collect();
    assert_eq!(classes, listed);

    let added = edited(|methods, access| {
        let mut new = methods
            .first()
            .and_then(Value::as_message)
            .expect("the service has a method")
            .clone();
        new.set_field_by_name("name", Value::String("Unclassified".to_owned()));
        options_of(&mut new).clear_extension(access);
        methods.push(Value::Message(new));
    });
    assert_eq!(
        unclassified(&added),
        ["jobscheduler.v1.JobService.Unclassified: no access class"]
    );

    assert_eq!(
        unclassified(&with_class("GetJob", 0)),
        ["jobscheduler.v1.JobService.GetJob: ACCESS_UNSPECIFIED"]
    );
    assert_eq!(
        unclassified(&with_class("CancelJob", 7)),
        [
            "jobscheduler.v1.JobService.CancelJob: the option holds EnumNumber(7), a value it does not define"
        ]
    );
}

/// Asserts the catalog's lint on the real set: no ACCESS_READ method whose comment does not say
/// "Changes nothing", and no ACCESS_WRITE method whose comment does. UncordonHost, ACCESS_WRITE,
/// says "changes nothing" in lower case about the no-op case, which is not the phrase. On copies
/// of the set it asserts that a write marked ACCESS_READ, a read marked ACCESS_WRITE and a
/// method with no comment marked ACCESS_READ are each reported, and that an ACCESS_HIDDEN
/// method's comment is not read.
#[test]
fn read_class_matches_changes_nothing_comment() {
    assert_eq!(disagreements(&pool()), Vec::<String>::new());

    assert_eq!(
        disagreements(&with_class("CordonHost", 1)),
        [
            "jobscheduler.v1.JobService.CordonHost: ACCESS_READ, but the comment does not say \"Changes nothing\""
        ]
    );
    assert_eq!(
        disagreements(&with_class("ListHosts", 2)),
        [
            "jobscheduler.v1.JobService.ListHosts: ACCESS_WRITE, but the comment says \"Changes nothing\""
        ]
    );
    let uncommented = edited(|methods, access| {
        let mut new = methods
            .first()
            .and_then(Value::as_message)
            .expect("the service has a method")
            .clone();
        new.set_field_by_name("name", Value::String("Uncommented".to_owned()));
        options_of(&mut new).set_extension(access, Value::EnumNumber(1));
        methods.push(Value::Message(new));
    });
    assert_eq!(
        disagreements(&uncommented),
        ["jobscheduler.v1.JobService.Uncommented: ACCESS_READ, but it has no comment"]
    );
    // GetJob's comment says "Changes nothing" and CancelJob's does not; hidden, neither
    // comment is read, and an unclassified method is left to every_method_is_classified.
    assert_eq!(
        disagreements(&with_class("GetJob", 3)),
        Vec::<String>::new()
    );
    assert_eq!(
        disagreements(&with_class("CancelJob", 3)),
        Vec::<String>::new()
    );
    assert_eq!(
        disagreements(&with_class("CordonHost", 0)),
        Vec::<String>::new()
    );

    assert!(says_changes_nothing("Lists the pools. Changes nothing."));
    assert!(says_changes_nothing(
        " Reads a job.\n Changes\n   nothing.\n"
    ));
    assert!(!says_changes_nothing(
        "Lifting a host that is not cordoned changes\n nothing."
    ));
    assert!(!says_changes_nothing("Changes the job; nothing else."));
}

/// Asserts that no method listed by hand in [`STATE_CHANGING`] is ACCESS_READ, that the list is
/// every method whose HTTP route is a POST (a call that changes state, as `service.proto`'s
/// rule says), and on a copy of the set that a listed method marked ACCESS_READ is reported.
#[test]
fn write_methods_are_not_read() {
    let pool = pool();
    assert_eq!(reads_among(&pool, STATE_CHANGING), Vec::<String>::new());

    let http = pool
        .get_extension_by_name("google.api.http")
        .expect("the set holds google.api.http");
    let posts: BTreeSet<String> = service_methods(&pool)
        .iter()
        .filter(|method| {
            method
                .options()
                .get_extension(&http)
                .as_message()
                .is_some_and(|rule| rule.has_field_by_name("post"))
        })
        .map(|method| method.name().to_owned())
        .collect();
    let listed: BTreeSet<String> = STATE_CHANGING.iter().map(|&name| name.to_owned()).collect();
    assert_eq!(posts, listed);

    assert_eq!(
        reads_among(&with_class("CancelJob", 1), STATE_CHANGING),
        ["CancelJob"]
    );
    assert_eq!(
        reads_among(&with_class("RetireHost", 1), STATE_CHANGING),
        ["RetireHost"]
    );
}

/// The sha256 of `bytes` in lower-case hex (FIPS 180-4), written out here so that the test
/// needs no crate beyond the package's own.
fn sha256_hex(bytes: &[u8]) -> String {
    const K: [u32; 64] = [
        0x428a_2f98,
        0x7137_4491,
        0xb5c0_fbcf,
        0xe9b5_dba5,
        0x3956_c25b,
        0x59f1_11f1,
        0x923f_82a4,
        0xab1c_5ed5,
        0xd807_aa98,
        0x1283_5b01,
        0x2431_85be,
        0x550c_7dc3,
        0x72be_5d74,
        0x80de_b1fe,
        0x9bdc_06a7,
        0xc19b_f174,
        0xe49b_69c1,
        0xefbe_4786,
        0x0fc1_9dc6,
        0x240c_a1cc,
        0x2de9_2c6f,
        0x4a74_84aa,
        0x5cb0_a9dc,
        0x76f9_88da,
        0x983e_5152,
        0xa831_c66d,
        0xb003_27c8,
        0xbf59_7fc7,
        0xc6e0_0bf3,
        0xd5a7_9147,
        0x06ca_6351,
        0x1429_2967,
        0x27b7_0a85,
        0x2e1b_2138,
        0x4d2c_6dfc,
        0x5338_0d13,
        0x650a_7354,
        0x766a_0abb,
        0x81c2_c92e,
        0x9272_2c85,
        0xa2bf_e8a1,
        0xa81a_664b,
        0xc24b_8b70,
        0xc76c_51a3,
        0xd192_e819,
        0xd699_0624,
        0xf40e_3585,
        0x106a_a070,
        0x19a4_c116,
        0x1e37_6c08,
        0x2748_774c,
        0x34b0_bcb5,
        0x391c_0cb3,
        0x4ed8_aa4a,
        0x5b9c_ca4f,
        0x682e_6ff3,
        0x748f_82ee,
        0x78a5_636f,
        0x84c8_7814,
        0x8cc7_0208,
        0x90be_fffa,
        0xa450_6ceb,
        0xbef9_a3f7,
        0xc671_78f2,
    ];
    let mut h: [u32; 8] = [
        0x6a09_e667,
        0xbb67_ae85,
        0x3c6e_f372,
        0xa54f_f53a,
        0x510e_527f,
        0x9b05_688c,
        0x1f83_d9ab,
        0x5be0_cd19,
    ];
    let mut message = bytes.to_vec();
    let bits = (bytes.len() as u64).wrapping_mul(8);
    message.push(0x80);
    while message.len() % 64 != 56 {
        message.push(0);
    }
    message.extend_from_slice(&bits.to_be_bytes());
    for block in message.chunks_exact(64) {
        let mut w = [0u32; 64];
        for (word, chunk) in w.iter_mut().zip(block.chunks_exact(4)) {
            *word = u32::from_be_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for (k, word) in K.iter().zip(w) {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ (!e & g);
            let t1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(*k)
                .wrapping_add(word);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);
            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }
        for (state, add) in h.iter_mut().zip([a, b, c, d, e, f, g, hh]) {
            *state = state.wrapping_add(add);
        }
    }
    h.iter().map(|word| format!("{word:08x}")).collect()
}
