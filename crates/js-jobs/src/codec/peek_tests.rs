//! The look at a job row's labels and client before it is decoded ([`super::peek_job`]): it reads
//! what decoding reads from the row's two fields, and reads nothing from a row whose framing
//! decoding would not parse the same way.

use crate::codec::tests::full_job;
use crate::codec::{FORMAT, decode_job, encode_job, job_tag, rearranged, set_field};

use super::{decodes, peek_job, rootfs_fields};

/// The bytes of a field `tag` holding `value`.
fn field(tag: u16, value: &[u8]) -> Vec<u8> {
    let mut out = tag.to_be_bytes().to_vec();
    out.extend_from_slice(&u32::try_from(value.len()).expect("short").to_be_bytes());
    out.extend_from_slice(value);
    out
}

/// A map value of `pairs`, as a row holds one: each key and value as `len:u32` and the bytes.
fn map(pairs: &[(&str, &str)]) -> Vec<u8> {
    let mut out = Vec::new();
    for item in pairs.iter().flat_map(|(key, value)| [key, value]) {
        out.extend_from_slice(&u32::try_from(item.len()).expect("short").to_be_bytes());
        out.extend_from_slice(item.as_bytes());
    }
    out
}

/// Asserts that the look reads, from a full job's row, each label's value and the client as the
/// decoded record holds them, and no value for a label the job does not carry; the same from a
/// job with no image (the other format byte of a job row) and from a row whose fields are in
/// descending tag order; and that it decodes nothing. Catches a look that reads another field,
/// matches a key by a prefix, or refuses a job row decoding reads.
#[test]
fn the_look_reads_the_labels_and_client_decoding_reads() {
    let job = full_job();
    let row = encode_job(&job).expect("encodes");
    let before = decodes();
    let peek = peek_job(&row).expect("a job row");
    assert_eq!(decodes(), before, "the look decodes nothing");
    for (key, value) in job.spec.labels.iter() {
        assert_eq!(peek.label(key), Some(value.as_bytes()), "{key}");
    }
    assert_eq!(peek.label("team"), Some(&b"infra"[..]));
    assert_eq!(peek.label("tea"), None);
    assert_eq!(peek.label("teams"), None);
    assert_eq!(peek.label("infra"), None);
    assert_eq!(peek.client(), Some(&b"ci-1"[..]));

    let mut imageless = full_job();
    imageless.spec.image = None;
    let row = encode_job(&imageless).expect("encodes");
    assert_eq!(row.first(), Some(&rootfs_fields::FORMAT_NO_IMAGE));
    let peek = peek_job(&row).expect("a job row of the other format");
    assert_eq!(peek.label("team"), Some(&b"infra"[..]));
    assert_eq!(peek.client(), Some(&b"ci-1"[..]));

    let backwards = rearranged(&encode_job(&job).expect("encodes"), &[]).expect("a row");
    let peek = peek_job(&backwards).expect("a row in another field order");
    assert_eq!(peek.label("team"), Some(&b"infra"[..]));
    assert_eq!(peek.client(), Some(&b"ci-1"[..]));
}

/// Asserts that a row without the label tag has no labels and one without the client tag has no
/// client, as decoding reads them: a job recorded with no client, and a row an earlier build
/// wrote without labels. Catches a look that reads a missing field as a refusal, which would
/// leave the row to decoding, or as some value.
#[test]
fn a_missing_label_or_client_field_reads_as_none() {
    let mut job = full_job();
    job.client = None;
    let row = encode_job(&job).expect("encodes");
    let peek = peek_job(&row).expect("a job row");
    assert_eq!(peek.client(), None);
    assert_eq!(peek.label("team"), Some(&b"infra"[..]));

    let bare = rearranged(&row, &[job_tag::LABELS]).expect("a row");
    let decoded = decode_job(&bare).expect("an earlier build's row decodes");
    assert!(decoded.spec.labels.iter().next().is_none());
    let peek = peek_job(&bare).expect("a row without labels");
    assert_eq!(peek.label("team"), None);
    assert_eq!(peek.client(), None);
}

/// Asserts that the look reads nothing from a row decoding would not read as it reads its
/// framing: an empty row, a format byte below a job row's and one past it (a later build's), a
/// field whose length runs past the row, a header cut short, a byte after the last field, the
/// label or client tag written twice, and a label map of an odd number of items (a key with no
/// value); while a tag it does not look at written
/// twice, and a row of the format byte alone, are read. Catches a look that rules out a row
/// whose labels it cannot read, which would hide a later build's row or a broken one from the
/// listing's judgement.
#[test]
fn a_row_whose_framing_does_not_parse_is_not_read() {
    let client = field(job_tag::CLIENT, b"ci");
    let labels = field(job_tag::LABELS, &map(&[("team", "infra")]));
    let row = |format: u8, fields: &[&[u8]]| {
        let mut out = vec![format];
        fields.iter().for_each(|bytes| out.extend_from_slice(bytes));
        out
    };
    let read = row(FORMAT, &[&labels, &client]);
    let peek = peek_job(&read).expect("a row of the two fields");
    assert_eq!(peek.label("team"), Some(&b"infra"[..]));
    assert_eq!(peek.client(), Some(&b"ci"[..]));

    let mut long = field(job_tag::CLIENT, b"ci");
    long[5] = 9;
    let odd = field(job_tag::LABELS, &map(&[("team", "infra")])[..8]);
    let refused: [(&str, Vec<u8>); 9] = [
        ("empty", Vec::new()),
        ("format zero", row(0, &[&labels, &client])),
        (
            "a later format",
            row(rootfs_fields::FORMAT_NO_IMAGE + 1, &[&labels, &client]),
        ),
        ("a length past the row", row(FORMAT, &[&labels, &long])),
        ("a header cut short", row(FORMAT, &[&labels, &client[..3]])),
        (
            "a byte after the last field",
            row(FORMAT, &[&labels, &client, &[7]]),
        ),
        ("labels twice", row(FORMAT, &[&labels, &labels, &client])),
        ("client twice", row(FORMAT, &[&labels, &client, &client])),
        ("an odd label map", row(FORMAT, &[&odd, &client])),
    ];
    for (case, bytes) in refused {
        assert_eq!(peek_job(&bytes), None, "{case}");
    }

    let other = field(job_tag::STATE, &[0]);
    let twice = row(FORMAT, &[&other, &other, &labels]);
    let peek = peek_job(&twice).expect("another tag twice is not looked at");
    assert_eq!(peek.label("team"), Some(&b"infra"[..]));
    let alone = peek_job(&[FORMAT]).expect("the format byte alone");
    assert_eq!((alone.label("team"), alone.client()), (None, None));
}

/// Asserts that a row whose label field holds a value decoding refuses as a label (bytes that are
/// not UTF-8) is still read by its bytes: the look compares bytes, and a filter's labels are
/// text, so such a value matches no filter. Catches a look that panics or reads past a value it
/// does not check.
#[test]
fn a_label_value_decoding_refuses_is_read_as_bytes() {
    let row = encode_job(&full_job()).expect("encodes");
    let mut value = Vec::new();
    for item in [&b"team"[..], &[0xff, 0xfe][..]] {
        value.extend_from_slice(&u32::try_from(item.len()).expect("short").to_be_bytes());
        value.extend_from_slice(item);
    }
    let bad = set_field(&row, job_tag::LABELS, &value).expect("a row");
    assert!(decode_job(&bad).is_err(), "decoding refuses it");
    let peek = peek_job(&bad).expect("the framing parses");
    assert_eq!(peek.label("team"), Some(&[0xff, 0xfe][..]));
    assert_eq!(peek.client(), Some(&b"ci-1"[..]));
}
