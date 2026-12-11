//! The open files a job asks for (`spec.needs.openFiles`): kept apart from `validate_tests.rs`,
//! which is near its line limit, over the same helpers.

use js_types::{MAX_OPEN_FILES, MIN_OPEN_FILES};

use super::*;

/// The needs of a job that asks for `open_files` and nothing else.
fn asking(open_files: Option<u64>) -> Option<v1::Needs> {
    Some(v1::Needs {
        open_files,
        ..v1::Needs::default()
    })
}

/// Asserts that a job's ask of 16384 open files, and each end of the accepted range, is
/// recorded on the job as given, and that a job that sends none records none. Catches an ask
/// dropped on the way to the tables, which would book the job its host's default and cap its
/// processes there.
#[test]
fn an_ask_for_open_files_is_recorded_as_given() {
    for files in [MIN_OPEN_FILES, 16_384, MAX_OPEN_FILES] {
        let kept = valid(|spec| spec.needs = asking(Some(files)));
        let asked = Resources::new(0, 0, 0, None)
            .unwrap()
            .with_open_files(files);
        assert_eq!(kept.spec.needs, Needs::Shape(asked));
    }
    let kept = valid(|spec| spec.needs = asking(None));
    assert_eq!(kept.spec.needs, Needs::Shape(Resources::default()));
}

/// Asserts that an ask below 256 (0 among them) or above 2^30 is refused naming
/// `spec.needs.openFiles`, and that a whole-host job that asks for open files is refused
/// naming `spec.needs`. Catches a zero read as no ask, a count no host can give recorded as a
/// job that waits for ever, and an ask beside a whole host booked as if it meant something.
#[test]
fn an_ask_outside_its_range_or_beside_a_whole_host_is_refused() {
    for files in [0, 1, MIN_OPEN_FILES - 1, MAX_OPEN_FILES + 1, u64::MAX] {
        let refused = fault(|spec| spec.needs = asking(Some(files)));
        assert_eq!(refused, Fault::Field("spec.needs.openFiles"), "{files}");
    }
    let refused = fault(|spec| {
        spec.needs = Some(v1::Needs {
            whole_host: true,
            open_files: Some(16_384),
            ..v1::Needs::default()
        })
    });
    assert_eq!(refused, Fault::Field("spec.needs"));
}
