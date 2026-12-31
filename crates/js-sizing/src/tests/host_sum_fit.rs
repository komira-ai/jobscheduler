//! Whether a new job fits a host's total ([`HostSum::fit`]), how full the host gets with it
//! ([`HostSum::fullest`]) and the earliest start at which it fits ([`HostSum::earliest_start_from`]).

use super::*;

/// A job of points of 1 s (`1_000` ms).
fn per_second(values: &[u64]) -> JobCurve {
    JobCurve::new(1_000, 0, values.to_vec())
}

/// Asserts the first point that does not fit is the binding one and the figures are its: a host
/// with a job reporting 1300 against a curve of 1000, 100 of leases and a host term of 50 totals
/// 1450 for its first 2 s, so a job of 0, 500, 0 and 300 over 1 s points does not fit under 1900
/// at its second point, whose total is 1450 at the start of the point, with the corrections there
/// (the report's 300 above the curve and the host's 50), and fits under 1950 (the last point sees
/// 1438, the job's report held and the host term faded). Catches a refusal that names a figure
/// other than the point's own, or a point of 0 that is tested.
#[test]
fn the_first_point_that_does_not_fit_is_named_with_its_figures() {
    let job = JobTerm::reported(JobCurve::held(1_000, 10_000), 1_300);
    let sum = HostSum::new(vec![job], 100, 50);
    assert_eq!(sum.total_at(0), 1_450);
    assert_eq!(sum.total_at(2_000), 1_438);
    let new = per_second(&[0, 500, 0, 300]);
    let refused = sum.fit(&new, 0, 1_900).expect_err("1450 + 500 is over");
    assert_eq!(
        refused,
        Binding {
            point: 1,
            from_ms: 1_000,
            at_ms: 1_000,
            total: 1_450,
            new_term: 500,
            correction: 350,
            limit: 1_900,
        }
    );
    assert_eq!(sum.fit(&new, 0, 1_950), Ok(()));
}

/// Asserts the total is the largest over the point and the binding offset is where it is first
/// reached: a host that steps up to 900 at 1 s and a job of one point of 3 s and 50 does not fit
/// under 900, binding at 1 s of a point that began at 0. Catches a refusal that reads the total at the
/// start of the point only.
#[test]
fn a_point_is_tested_against_the_largest_total_in_it() {
    let host = HostSum::new(vec![JobTerm::new(per_second(&[100, 900]))], 0, 0);
    let new = JobCurve::held(50, 3_000);
    let refused = host.fit(&new, 0, 900).expect_err("900 + 50");
    assert_eq!(
        (refused.point, refused.from_ms, refused.at_ms),
        (0, 0, 1_000)
    );
    assert_eq!(
        (refused.total, refused.new_term, refused.correction),
        (900, 50, 0)
    );
    assert_eq!(host.fit(&new, 0, 950), Ok(()));
    assert!(host.fit(&new, 0, 949).is_err());
}

/// Asserts a point where the new job uses nothing is tested too, against the host's total alone:
/// a host totalling 2000 for 1 s then 1000 does not fit under 1500 a job of 0 then 400, binding at
/// its first point (2000 there, the job's 0), nor a job that uses nothing, binding at the offsets
/// from now on (its point 0, as it has none); under 2000 it fits both (2000 + 0, then 1000 + 400).
/// Catches a fit that skips a moment at which the job uses nothing while the host is over.
#[test]
fn a_point_where_the_new_job_uses_nothing_is_tested_against_the_hosts_total() {
    let host = HostSum::new(vec![JobTerm::new(per_second(&[2_000, 1_000]))], 0, 0);
    let over_now = Binding {
        point: 0,
        from_ms: 0,
        at_ms: 0,
        total: 2_000,
        new_term: 0,
        correction: 0,
        limit: 1_500,
    };
    assert_eq!(host.fit(&per_second(&[0, 400]), 0, 1_500), Err(over_now));
    assert_eq!(host.fit(&JobCurve::default(), 0, 1_500), Err(over_now));
    assert_eq!(host.fit(&per_second(&[0, 400]), 0, 2_000), Ok(()));
    assert_eq!(host.fit(&JobCurve::default(), 0, 2_000), Ok(()));
}

/// Asserts a job is tested at every offset from its start, past its last point too: a host whose
/// jobs total 100 for 3 s and then 2000 for 1 s does not fit, under 1500, a job of 200 for 1 s that
/// ends 2 s before the host is over, binding past the job's last point (its point 1, the first
/// after its one point, 0 there) from 1 s, at the host's 2000 at 3 s; started at 4 s, after the
/// 2000, it fits, and 4 s is its earliest start, the first a fit tried at every millisecond
/// accepts. Catches a fit that tests only the job's own points, which admitted it onto a host its
/// own jobs put over the limit 3 s on.
#[test]
fn a_host_over_its_limit_after_a_short_job_ends_does_not_fit_it() {
    let host = HostSum::new(
        vec![JobTerm::new(per_second(&[100, 100, 100, 2_000]))],
        0,
        0,
    );
    let new = JobCurve::held(200, 1_000);
    let refused = host
        .fit(&new, 0, 1_500)
        .expect_err("2000 at 3 s is over 1500");
    assert_eq!(
        refused,
        Binding {
            point: 1,
            from_ms: 1_000,
            at_ms: 3_000,
            total: 2_000,
            new_term: 0,
            correction: 0,
            limit: 1_500,
        }
    );
    assert!(host.fit(&new, 3_999, 1_500).is_err());
    assert_eq!(host.fit(&new, 4_000, 1_500), Ok(()));
    assert_eq!(host.earliest_start_from(&new, 1_500, 0), Some(4_000));
    let first = (0..10_000).find(|start| host.fit(&new, *start, 1_500).is_ok());
    assert_eq!(first, Some(4_000));
}

/// Asserts a host whose total stays over the limit for ever fits no job at any start, a job that
/// uses nothing included, and a host over it until an offset fits a job from that offset on and
/// not before it: 3000 of leases under 2500 has no start for a job of 100 for 1 s nor for one that
/// uses nothing; a job of 1000 for 5 s with 200 of leases, under 1000, fits a job that uses
/// nothing from 5 s on, where the first fit tried at every millisecond is. Catches a search that
/// takes a start before the host is back within its limit for one, and one that ends.
#[test]
fn a_host_over_its_limit_fits_nothing_until_it_is_back_within_it() {
    let full = HostSum::new(Vec::new(), 3_000, 0);
    let nothing = JobCurve::default();
    assert_eq!(full.earliest_start_from(&nothing, 2_500, 0), None);
    assert_eq!(
        full.earliest_start_from(&JobCurve::held(100, 1_000), 2_500, 0),
        None
    );
    let until = HostSum::new(vec![JobTerm::new(JobCurve::held(1_000, 5_000))], 200, 0);
    assert_eq!(until.earliest_start_from(&nothing, 1_000, 0), Some(5_000));
    assert_eq!(
        until.earliest_start_from(&nothing, 1_000, 6_000),
        Some(6_000)
    );
    let first = (0..10_000).find(|start| until.fit(&nothing, *start, 1_000).is_ok());
    assert_eq!(first, Some(5_000));
}

/// Asserts a start in the future moves the windows: a host with a bump to 2000 from 1 s to 2 s fits a
/// job of 800 for 1 s now, not at 1 s (the bump is its window), not at 1.5 s (half the bump is), and
/// again at 2 s; the limit is the total plus the point, so 2800 fits under 2800 and not 2799. Catches
/// a start that is not applied, or a limit that is exclusive.
#[test]
fn a_later_start_is_tested_against_the_windows_it_falls_in() {
    let host = HostSum::new(vec![JobTerm::new(per_second(&[100, 2_000, 100]))], 0, 0);
    let new = JobCurve::held(800, 1_000);
    assert_eq!(host.fit(&new, 0, 2_500), Ok(()));
    let at_bump = host.fit(&new, 1_000, 2_500).expect_err("the bump");
    assert_eq!(
        (at_bump.from_ms, at_bump.at_ms, at_bump.total),
        (1_000, 1_000, 2_000)
    );
    let half = host.fit(&new, 1_500, 2_500).expect_err("half of the bump");
    assert_eq!(
        (half.from_ms, half.at_ms, half.total),
        (1_500, 1_500, 2_000)
    );
    assert_eq!(host.fit(&new, 2_000, 2_500), Ok(()));
    assert_eq!(host.fit(&new, 1_000, 2_800), Ok(()));
    assert!(host.fit(&new, 1_000, 2_799).is_err());
}

/// Asserts the earliest start is the first start at which the fit holds, exactly: a host at 500 with
/// a bump to 2000 in its second second, a job of four points of 800 under 2500 can start at 2 s
/// and not before (at 0 or 1 s a point falls in the bump), and the start found is the first one a
/// fit accepts, tried at every millisecond; a job that uses nothing, under a limit of 0, starts at
/// 10 s, where the host's job has ended. Catches a search that steps over the first fit, or stops
/// at a coarse grid.
#[test]
fn the_earliest_start_is_the_first_start_the_fit_accepts() {
    let host = HostSum::new(
        vec![JobTerm::new(per_second(&[
            500, 2_000, 500, 500, 500, 500, 500, 500, 500, 500,
        ]))],
        0,
        0,
    );
    let new = per_second(&[800, 800, 800, 800]);
    assert_eq!(host.earliest_start_from(&new, 2_500, 0), Some(2_000));
    assert_eq!(host.earliest_start_from(&new, 2_800, 0), Some(0));
    let first = (0..12_000).find(|start| host.fit(&new, *start, 2_500).is_ok());
    assert_eq!(first, Some(2_000));
    assert_eq!(
        host.earliest_start_from(&JobCurve::default(), 0, 0),
        Some(10_000)
    );
}

/// Asserts the search reaches past 128 s: a host holding 2000 for 5 minutes fits a job of 800 under
/// 2500 only from 300 s, and a job needing more than the leases leave never fits. Catches a search
/// capped at a short horizon.
#[test]
fn the_earliest_start_is_found_beyond_128_seconds_and_a_job_that_cannot_fit_has_none() {
    let host = HostSum::new(vec![JobTerm::new(JobCurve::held(2_000, 300_000))], 0, 0);
    let new = JobCurve::held(800, 1_000);
    assert_eq!(host.earliest_start_from(&new, 2_500, 0), Some(300_000));
    assert!(host.fit(&new, 299_999, 2_500).is_err());
    assert_eq!(host.fit(&new, 300_000, 2_500), Ok(()));
    let full = HostSum::new(vec![], 3_000, 0);
    assert_eq!(
        full.earliest_start_from(&JobCurve::held(100, 1_000), 2_500, 0),
        None
    );
    assert_eq!(
        full.earliest_start_from(&JobCurve::held(100, 1_000), 3_100, 0),
        Some(0)
    );
}

/// Asserts the earliest start is the first one the fit accepts over a host of jobs of two periods,
/// one held at its report where its curve is below it, and a host term, checked at every millisecond
/// for 40 s. Catches a candidate set
/// that misses a start where a point leaves a step of one of the terms.
#[test]
fn the_earliest_start_matches_the_fit_on_a_host_of_many_steps() {
    let fine = JobTerm::reported(per_second(&[300, 900, 200, 700, 100, 600, 800, 100]), 650);
    let coarse = JobTerm::new(JobCurve::new(3_000, 1_500, vec![400, 1_100, 300, 900]));
    let host = HostSum::new(vec![fine, coarse], 150, -80);
    let new = JobCurve::new(3_000, 0, vec![700, 0, 900]);
    for limit in [1_200, 1_600, 1_800, 2_000, 2_400] {
        let by_search = host.earliest_start_from(&new, limit, 0);
        let by_trial = (0..40_000).find(|start| host.fit(&new, *start, limit).is_ok());
        assert_eq!(by_search, by_trial, "limit {limit}");
    }
}

/// Asserts a search that starts at an offset finds the first start at or after it that the fit
/// accepts, checked at every millisecond for 40 s on the host of many steps: from 0 it is the
/// earliest start; from a start the fit accepts it is that start; from one it refuses it is the next
/// the fit accepts; and from past the last step it is the offset itself, where the leases alone are
/// held. A job that fits nowhere has none from any offset. Catches a search that restarts at 0, one
/// that returns a start before the offset, and one that skips the offset itself.
#[test]
fn the_earliest_start_from_an_offset_is_the_first_fit_at_or_after_it() {
    let fine = JobTerm::reported(per_second(&[300, 900, 200, 700, 100, 600, 800, 100]), 650);
    let coarse = JobTerm::new(JobCurve::new(3_000, 1_500, vec![400, 1_100, 300, 900]));
    let host = HostSum::new(vec![fine, coarse], 150, -80);
    let new = JobCurve::new(3_000, 0, vec![700, 0, 900]);
    for limit in [1_200, 1_600, 2_000] {
        for from in [0, 1, 999, 1_000, 2_500, 7_777, 12_000, 30_000] {
            let by_search = host.earliest_start_from(&new, limit, from);
            let by_trial = (from..40_000).find(|start| host.fit(&new, *start, limit).is_ok());
            assert_eq!(by_search, by_trial, "limit {limit} from {from}");
            assert!(by_search.is_none_or(|start| start >= from));
        }
        let from_now = host.earliest_start_from(&new, limit, 0);
        let first_fit = (0..40_000).find(|start| host.fit(&new, *start, limit).is_ok());
        assert_eq!(from_now, first_fit, "limit {limit}");
        // From any offset up to the earliest start from now, the start found is that one.
        let earliest = from_now.unwrap_or(0);
        for from in [0, earliest / 2, earliest.saturating_sub(1), earliest] {
            let from_offset = host.earliest_start_from(&new, limit, from);
            assert_eq!(from_offset, from_now, "limit {limit} from {from}");
        }
    }
    let full = HostSum::new(vec![JobTerm::new(per_second(&[100, 100]))], 3_000, 0);
    assert_eq!(
        full.earliest_start_from(&per_second(&[100]), 2_500, 500),
        None
    );
    assert_eq!(
        full.earliest_start_from(&per_second(&[100]), 3_200, 500),
        Some(500)
    );
}

/// Asserts a host whose reading says it uses less than its leases, which fades to nothing, has
/// room for a job early and none later: 1000 of leases with a correction of -600, a job of 450
/// under a limit of 1000 fits at 0, where the total is at most about 470 in the first second, and
/// from 10 s on, where the correction has faded to a third, at no start, though the search from 0
/// is told 0. Catches a
/// search from an offset taken to be told whenever the search from 0 is, and one that fits a job
/// where the reading's correction has faded.
#[test]
fn a_host_whose_reading_fades_has_room_early_and_no_start_from_later() {
    let host = HostSum::new(Vec::new(), 1_000, -600);
    let new = per_second(&[450]);
    assert_eq!(host.earliest_start_from(&new, 1_000, 0), Some(0));
    assert_eq!(host.earliest_start_from(&new, 1_000, 10_000), None);
    assert!(host.fit(&new, 10_000, 1_000).is_err());
}

/// Asserts the figure that ranks a host is the largest total plus the job's point over the job's
/// points, a point of 0 included: a host at 2000 for 1 s then 1000 with a job of 300 then 400 reads
/// 2300; a job of 0 then 400 reads 2000 (the host's own, where the job is idle), and so does one that
/// starts after it; a job that uses nothing reads the total now. Catches a figure that ignores the
/// host's total where the job is idle.
#[test]
fn the_fullest_figure_is_the_largest_total_plus_the_new_point() {
    let host = HostSum::new(vec![JobTerm::new(per_second(&[2_000, 1_000]))], 0, 0);
    assert_eq!(host.fullest(&per_second(&[300, 400])), 2_300);
    assert_eq!(host.fullest(&per_second(&[0, 400])), 2_000);
    assert_eq!(host.fullest(&per_second(&[0, 0, 5])), 2_000);
    assert_eq!(host.fullest(&JobCurve::default()), 2_000);
}

/// Asserts the largest total over an interval and over all offsets is the maximum and the first
/// offset it is reached at: a host with steps 100, 900, 300, 900 and then 0 has its largest, 900,
/// first at 1 s; over 1.5 s to 3 s it is 900 first reached at 1.5 s (where the interval starts); over
/// 2 s to 3 s it is 300. Catches a maximum that is not the largest, or an offset before the interval.
#[test]
fn the_largest_total_over_an_interval_is_found_with_where_it_is_first_reached() {
    let host = HostSum::new(vec![JobTerm::new(per_second(&[100, 900, 300, 900]))], 0, 0);
    assert_eq!(
        host.peak(),
        Peak {
            total: 900,
            at_ms: 1_000
        }
    );
    assert_eq!(
        host.max_over(1_500, 3_000),
        Peak {
            total: 900,
            at_ms: 1_500
        }
    );
    assert_eq!(
        host.max_over(2_000, 3_000),
        Peak {
            total: 300,
            at_ms: 2_000
        }
    );
    assert_eq!(
        host.max_over(0, 1),
        Peak {
            total: 100,
            at_ms: 0
        }
    );
    assert_eq!(
        host.max_over(1_000, 4_000),
        Peak {
            total: 900,
            at_ms: 1_000
        }
    );
    assert_eq!(
        host.max_over(10_000, 20_000),
        Peak {
            total: 0,
            at_ms: 10_000
        }
    );
}

/// Asserts the peaks over equal windows are the largest totals in each, the last window open ended,
/// and the leases are what the host was built with: a host of 100, 900, 300 and 900 per second,
/// with 40 of leases, read in windows of 2 s over 3 windows is 940, 940 and 40 (the last holds
/// nothing but the leases); read over two windows it is 940 and 940 (the second window reaches the
/// end); read in windows of 1 s over 6 windows the figures follow the steps, and the last window
/// holds the leases alone. Windows of 0 ms are read as 1 ms and no windows give none. Catches a
/// window that stops at the end of the curve, one that leaves out the steps inside it, and a last
/// window that is closed.
#[test]
fn the_peaks_over_equal_windows_are_the_largest_total_in_each_and_the_last_is_open_ended() {
    let host = HostSum::new(vec![JobTerm::new(per_second(&[100, 900, 300, 900]))], 40, 0);
    assert_eq!(host.leases(), 40);
    assert_eq!(host.peaks(2_000, 3), vec![940, 940, 40]);
    assert_eq!(host.peaks(2_000, 2), vec![940, 940]);
    assert_eq!(host.peaks(1_000, 6), vec![140, 940, 340, 940, 40, 40]);
    assert_eq!(host.peaks(0, 2), vec![140, 940]);
    assert_eq!(host.peaks(1_000, 0), Vec::<u64>::new());
    assert_eq!(host.peaks(3_000, 1), vec![940]);
}

/// Asserts the earliest start is the first start the fit accepts when tried at every millisecond,
/// over a host of jobs of 1 s and 16 s points with two bumps 9 s apart, 50 of leases and a host
/// term of -40, for jobs with a point of 0 between two others, of two points, and of one 16 s point,
/// under three limits; and that a job with a point above the limit fits at no start. Catches a
/// search that rules out a start a point does not meet, misses one it does, or stops at the first
/// bump.
#[test]
fn the_earliest_start_is_the_first_fit_tried_at_every_millisecond_over_bumps_apart() {
    let host = HostSum::new(
        vec![
            JobTerm::new(per_second(&[
                500, 2_000, 500, 500, 500, 500, 500, 500, 500, 500, 2_000, 500,
            ])),
            JobTerm::new(JobCurve::new(16_000, 0, vec![100, 300])),
        ],
        50,
        -40,
    );
    let jobs = [
        per_second(&[800, 0, 800]),
        per_second(&[800, 800]),
        JobCurve::new(16_000, 0, vec![900]),
    ];
    for new in &jobs {
        for limit in [2_000, 2_600, 3_000] {
            let first = (0..40_000).find(|start| host.fit(new, *start, limit).is_ok());
            assert_eq!(
                host.earliest_start_from(new, limit, 0),
                first,
                "limit {limit}"
            );
        }
    }
    assert_eq!(
        host.earliest_start_from(&per_second(&[100, 3_001]), 3_000, 0),
        None
    );
}

/// Asserts a job held to start later is in the total from its start alone, and a fit and a search
/// read it there: a job of 300 then 900 over points of 1 s held to start at 2.5 s, beside a job of
/// 1000 for 3 s, makes the total 1000 to 2.5 s, 1300 to 3 s, 300 to 3.5 s, 900 to 4.5 s and 0 after
/// (the held job is 0 before its start); a job of 400 for 1 s fits under 1500 now and from 1 s, not
/// at 2 s (it meets the held job's first point beside the running job: 1300 at 2.5 s), and from
/// 1.6 s on first at 3 s, where it meets the held job's second point and fits (900 + 400). The
/// search agrees with the fit tried at every millisecond. Catches a held job counted from now, one
/// left out, and one whose points are shifted by anything but its start.
#[test]
fn a_job_held_to_start_later_is_in_the_total_from_its_start_alone() {
    let held = JobTerm::starting(per_second(&[300, 900]), 2_500);
    assert_eq!(
        [0, 2_499, 2_500, 3_499, 3_500, 4_499, 4_500].map(|s_ms| held.at(s_ms)),
        [0, 0, 300, 300, 900, 900, 0]
    );
    let running = JobTerm::new(JobCurve::held(1_000, 3_000));
    let host = HostSum::new(vec![running, held], 0, 0);
    let totals = [0, 2_499, 2_500, 2_999, 3_000, 3_499, 3_500, 4_499, 4_500];
    assert_eq!(
        totals.map(|s_ms| host.total_at(s_ms)),
        [1_000, 1_000, 1_300, 1_300, 300, 300, 900, 900, 0]
    );
    let new = JobCurve::held(400, 1_000);
    assert_eq!(host.fit(&new, 0, 1_500), Ok(()));
    assert_eq!(host.fit(&new, 1_000, 1_500), Ok(()));
    let refused = host
        .fit(&new, 2_000, 1_500)
        .expect_err("1300 + 400 is over");
    assert_eq!((refused.at_ms, refused.total), (2_500, 1_300));
    assert_eq!(host.earliest_start_from(&new, 1_500, 0), Some(0));
    assert_eq!(host.earliest_start_from(&new, 1_500, 1_600), Some(3_000));
    let by_trial = (1_600..10_000).find(|start| host.fit(&new, *start, 1_500).is_ok());
    assert_eq!(by_trial, Some(3_000));
}
