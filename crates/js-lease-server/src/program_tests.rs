//! The server's log subscriber at the level `--log-level` or `server.log_level` gives.

use std::io;
use std::sync::{Arc, Mutex, PoisonError};

use super::logger;
use crate::config::log_level::LogLevel;

/// Every byte the subscriber writes, kept for the test.
#[derive(Clone, Default)]
struct Lines(Arc<Mutex<Vec<u8>>>);

impl io::Write for Lines {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        let mut held = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        held.extend_from_slice(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

impl<'a> tracing_subscriber::fmt::MakeWriter<'a> for Lines {
    type Writer = Lines;

    fn make_writer(&'a self) -> Lines {
        self.clone()
    }
}

/// Installs once per process a global subscriber that wants every line and writes it
/// nowhere, so no thread settles a line as never wanted before the capturing test reaches it.
fn process_sink() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        let _ = tracing_subscriber::fmt()
            .with_max_level(tracing::Level::TRACE)
            .with_writer(io::sink)
            .try_init();
    });
}

/// What the server's subscriber at `level` writes of one line at each of the five levels,
/// without times or targets.
fn written(level: LogLevel) -> String {
    process_sink();
    let lines = Lines::default();
    let subscriber = logger(level)
        .with_writer(lines.clone())
        .with_ansi(false)
        .without_time()
        .with_target(false)
        .finish();
    tracing::subscriber::with_default(subscriber, || {
        tracing::error!("an error");
        tracing::warn!("a warning");
        tracing::info!("what the server did");
        tracing::debug!("a call that answered");
        tracing::trace!("every step");
    });
    let held = lines.0.lock().unwrap_or_else(PoisonError::into_inner);
    String::from_utf8(held.clone()).expect("the lines are text")
}

/// Asserts that the subscriber at each level writes exactly the lines of that level and of
/// every more severe one, in full: `info` (the default) drops the debug and trace lines,
/// `warn` the info line too, `error` all but the error, and `debug` and `trace` keep one and
/// two more. Catches a level that is parsed and never applied (every level would write the
/// same lines), and one applied off by one level.
#[test]
fn the_subscriber_writes_its_level_and_every_more_severe_one() {
    let error = "ERROR an error\n";
    let warn = format!("{error} WARN a warning\n");
    let info = format!("{warn} INFO what the server did\n");
    let debug = format!("{info}DEBUG a call that answered\n");
    let trace = format!("{debug}TRACE every step\n");
    let cases = [
        (LogLevel::Error, error.to_owned()),
        (LogLevel::Warn, warn),
        (LogLevel::Info, info),
        (LogLevel::Debug, debug),
        (LogLevel::Trace, trace),
    ];
    for (level, wants) in cases {
        assert_eq!(written(level), wants, "{level:?}");
    }
}
