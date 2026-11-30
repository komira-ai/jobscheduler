//! The timeline a start is logged with (`Event::Started`): the steps of the lifecycle, each in
//! milliseconds after the reply arrived on the test's clock, and the runtime's own steps as
//! the runtime gives them. The clock moves only when a test moves it (and while the fake's
//! create takes its scripted time), so every number here is the test's.

use js_agent::lifecycle::{Clock, Event, FsPrepared, JobBooking, LookupStamps, StartTimeline};
use js_agent::{Machine, System};

use super::fake::{NoUnixClock, UNIX_ORIGIN_MS};
use super::per_job::{job_start, start};
use super::rootfs::{harness, layered};
use super::{Harness, job, names, reply};

const COLD: &str = "registry.example/cold:1@sha256:fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";

/// The one `Started` event of `run_id` with `timeline`, booked `cpu_millis` and the GiB every
/// start here books, with no sizing (none of these starts says one).
fn started_booking(run_id: &str, timeline: StartTimeline, cpu_millis: u64) -> Vec<Event> {
    vec![Event::Started {
        run_id: run_id.to_owned(),
        timeline,
        booked: JobBooking {
            cpu_millis,
            memory_bytes: 1 << 30,
            sizing: None,
        },
    }]
}

/// [`started_booking`] of the one CPU most starts here book.
fn started(run_id: &str, timeline: StartTimeline) -> Vec<Event> {
    started_booking(run_id, timeline, 1000)
}

/// Asserts the timeline of a start that waits for nothing: it arrived at 4, the worker took
/// it at 10, it was admitted, ready and given its directories then, and its create (which
/// takes 7) returned at 17; the runtime's own steps come as the runtime gave them. Catches a
/// step measured from the wrong origin (the clock's, not the arrival), a create not counted,
/// and the runtime's steps lost.
#[test]
fn a_start_is_logged_with_each_step_from_its_arrival_to_its_create() {
    let mut h = Harness::new("timeline-plain");
    h.clock.advance(10);
    h.fake.create_takes(7);
    h.fake
        .steps_of("r1", &[("begin", 1_000), ("bundle", 1_003)]);
    let start = reply(vec![job_start(start("r1"))]);
    let events = h.life.apply_at(&start, 4);
    let timeline = StartTimeline {
        received_ms: 4,
        placed_at_ms: None,
        received_at_ms: Some(UNIX_ORIGIN_MS + 4),
        steps: vec![
            ("taken", 6),
            ("admitted", 6),
            ("ready", 6),
            ("dirs", 6),
            ("created", 13),
        ],
        runtime: vec![("begin", 1_000), ("bundle", 1_003)],
        lookup: None,
    };
    assert_eq!(events, started("r1", timeline));
}

/// Asserts that a start whose image is being pulled shows the wait: admitted at once, ready
/// only at the step after the image arrived, 250 later. Catches a wait for the image that
/// the timeline hides (`ready` marked at the admission).
#[test]
fn a_start_that_waits_for_its_image_shows_the_wait() {
    let mut h = Harness::new("timeline-image");
    h.fake.pull_pending(COLD);
    let mut spec = job("r1");
    spec.image = COLD.to_owned();
    assert!(h.start(spec).is_empty());
    h.clock.advance(100);
    assert!(h.life.step().is_empty());
    h.fake.pull_done(COLD);
    h.clock.advance(150);
    let timeline = StartTimeline {
        received_ms: 0,
        placed_at_ms: None,
        received_at_ms: Some(UNIX_ORIGIN_MS),
        steps: vec![
            ("taken", 0),
            ("admitted", 0),
            ("ready", 250),
            ("dirs", 250),
            ("created", 250),
        ],
        runtime: Vec::new(),
        lookup: None,
    };
    assert_eq!(h.life.step(), started("r1", timeline));
}

/// Asserts the timeline of a start with layers and mounts and no provider whose assembly
/// answers at once: its directories are made at its admission, its host paths found at the
/// step 20 after it arrived, and at that same step its assembly answers ready and its
/// container is created, so the step returns the `Started` event with `resolved`, `ready` and
/// `created` all at 20; it has no `provided` step; the stamps of the lookup it waited on are
/// the runtime's, under the job's id. Catches an assembly answered at once that waits for the
/// next step to create the container, the steps of a start that waits for its file system
/// dropped or put out of order, a `provided` mark on a start with no provider, and the
/// runtime's lookup stamps lost.
#[test]
fn a_start_whose_assembly_answers_at_once_is_created_in_the_step_it_was_asked() {
    let mut h = harness("timeline-layers");
    let spec = layered(&h, "j1");
    let lookup = LookupStamps {
        queued_at_ms: UNIX_ORIGIN_MS + 1,
        started_at_ms: UNIX_ORIGIN_MS + 6,
        ended_at_ms: UNIX_ORIGIN_MS + 18,
    };
    h.fake.lookup_of("j1", lookup);
    assert!(h.apply(vec![job_start(spec)]).is_empty());
    h.clock.advance(20);
    let timeline = StartTimeline {
        received_ms: 0,
        placed_at_ms: None,
        received_at_ms: Some(UNIX_ORIGIN_MS),
        steps: vec![
            ("taken", 0),
            ("admitted", 0),
            ("dirs", 0),
            ("resolved", 20),
            ("ready", 20),
            ("created", 20),
        ],
        runtime: Vec::new(),
        lookup: Some(lookup),
    };
    assert_eq!(h.life.step(), started_booking("j1", timeline, 100));
}

/// Asserts the timeline of a start with layers and mounts whose assembly is under way: its
/// host paths are found at the step 20 and the assembly, asked then, is still pending, so the
/// step returns nothing; at 50 the assembly answers ready and the container is created, so
/// `resolved` is 20 and `ready` and `created` are 50; the stamps of the lookup are the
/// runtime's. Catches a start created before its assembly answered, an assembly under way that
/// is not asked again at the next step, and a wait for the assembly that the timeline hides.
#[test]
fn a_start_whose_assembly_is_under_way_shows_the_wait() {
    let mut h = harness("timeline-assembling");
    let spec = layered(&h, "j1");
    let lookup = LookupStamps {
        queued_at_ms: UNIX_ORIGIN_MS + 1,
        started_at_ms: UNIX_ORIGIN_MS + 6,
        ended_at_ms: UNIX_ORIGIN_MS + 18,
    };
    h.fake.lookup_of("j1", lookup);
    h.fake.assembly_answers("j1", FsPrepared::Pending);
    assert!(h.apply(vec![job_start(spec)]).is_empty());
    h.clock.advance(20);
    assert!(h.life.step().is_empty());
    h.fake.assembly_answers("j1", FsPrepared::Ready);
    h.clock.advance(30);
    let timeline = StartTimeline {
        received_ms: 0,
        placed_at_ms: None,
        received_at_ms: Some(UNIX_ORIGIN_MS),
        steps: vec![
            ("taken", 0),
            ("admitted", 0),
            ("dirs", 0),
            ("resolved", 20),
            ("ready", 50),
            ("created", 50),
        ],
        runtime: Vec::new(),
        lookup: Some(lookup),
    };
    assert_eq!(h.life.step(), started_booking("j1", timeline, 100));
}

/// Asserts that a start whose create failed is logged with no `Started` line (so with no
/// timeline), and that the start after it is logged from its own arrival with its own steps.
/// Catches a failed create logged as a start.
#[test]
fn a_failed_start_leaves_no_timeline_behind() {
    let mut h = Harness::new("timeline-failed");
    h.fake.fail("create", 1);
    let events = names(&h.start(job("r1")));
    assert!(events.contains(&"result r1".to_owned()), "{events:?}");
    assert!(!events.iter().any(|event| event.starts_with("started")));
    h.clock.advance(5);
    let timeline = StartTimeline {
        received_ms: 5,
        placed_at_ms: None,
        received_at_ms: Some(UNIX_ORIGIN_MS + 5),
        steps: vec![
            ("taken", 0),
            ("admitted", 0),
            ("ready", 0),
            ("dirs", 0),
            ("created", 0),
        ],
        runtime: Vec::new(),
        lookup: None,
    };
    let start = reply(vec![job_start(start("r2"))]);
    assert_eq!(h.life.apply_at(&start, 5), started("r2", timeline));
}

/// Asserts that a job start carries its placement time into the timeline as sent, and that the
/// timeline gives the reply's arrival in Unix time: the start arrived at 4 on the clock, was
/// taken at 10, and the clock's Unix time at 10 is the origin plus 10, so the arrival is the
/// origin plus 4. Catches a placement time dropped or changed on its way to the line, and an
/// arrival read as the Unix time at the admission instead of at the arrival.
#[test]
fn a_job_start_is_logged_with_its_placement_time_and_its_arrival_in_unix_time() {
    let mut h = Harness::new("timeline-placed");
    h.clock.advance(10);
    let mut spec = start("j1");
    spec.placed_at_ms = Some(UNIX_ORIGIN_MS - 250);
    let events = h.life.apply_at(&reply(vec![job_start(spec)]), 4);
    let timeline = StartTimeline {
        received_ms: 4,
        placed_at_ms: Some(UNIX_ORIGIN_MS - 250),
        received_at_ms: Some(UNIX_ORIGIN_MS + 4),
        steps: vec![
            ("taken", 6),
            ("admitted", 6),
            ("ready", 6),
            ("dirs", 6),
            ("created", 6),
        ],
        runtime: Vec::new(),
        lookup: None,
    };
    assert_eq!(events, started("j1", timeline));
}

/// Asserts that a job start from a server that sent no placement time has none in its
/// timeline, while its arrival in Unix time is still given. Catches a placement time made up
/// when the start has none.
#[test]
fn a_job_start_without_a_placement_time_has_none_in_its_timeline() {
    let mut h = Harness::new("timeline-unplaced");
    h.clock.advance(3);
    let events = h.life.apply_at(&reply(vec![job_start(start("j1"))]), 3);
    let timeline = StartTimeline {
        received_ms: 3,
        placed_at_ms: None,
        received_at_ms: Some(UNIX_ORIGIN_MS + 3),
        steps: vec![
            ("taken", 0),
            ("admitted", 0),
            ("ready", 0),
            ("dirs", 0),
            ("created", 0),
        ],
        runtime: Vec::new(),
        lookup: None,
    };
    assert_eq!(events, started("j1", timeline));
}

/// Asserts that on a clock with no Unix time the timeline has no arrival in Unix time,
/// while the placement time as sent and the steps are kept. Catches an arrival made up from
/// a clock that cannot give one.
#[test]
fn a_clock_without_unix_time_leaves_the_arrival_out_of_the_timeline() {
    let mut h = Harness::new("timeline-no-unix");
    h.restart_with_clock(Box::new(NoUnixClock(h.clock.clone())))
        .unwrap();
    let mut spec = start("j1");
    spec.placed_at_ms = Some(1_800_000_000_123);
    let events = h.life.apply_at(&reply(vec![job_start(spec)]), 0);
    let timeline = StartTimeline {
        received_ms: 0,
        placed_at_ms: Some(1_800_000_000_123),
        received_at_ms: None,
        steps: vec![
            ("taken", 0),
            ("admitted", 0),
            ("ready", 0),
            ("dirs", 0),
            ("created", 0),
        ],
        runtime: Vec::new(),
        lookup: None,
    };
    assert_eq!(events, started("j1", timeline));
}

/// Asserts that the agent's own clock has a Unix time, and that it is after a fixed past
/// instant (1 September 2026). Catches a real clock left on the default of none, or one
/// read in seconds.
#[test]
fn the_agents_clock_has_a_unix_time() {
    let clock = System::new().clock();
    assert!(clock.unix_ms() >= Some(1_788_220_800_000));
}
