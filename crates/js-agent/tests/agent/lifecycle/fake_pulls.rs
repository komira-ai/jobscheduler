//! The pulls a test scripts on the fake runtime: an image that is being pulled, one whose pull
//! failed, and the tickets a scripted image was asked about.

use js_agent::lifecycle::Ticket;

use super::{FakeRuntime, Pull};

impl FakeRuntime {
    /// The image is being pulled: `prepare` answers `Pending` (with a new ticket, which is
    /// returned) until [`FakeRuntime::pull_done`]. Calling it again for the image starts a
    /// new pull, with a new ticket.
    pub fn pull_pending(&self, image: &str) -> Ticket {
        let mut state = self.state.borrow_mut();
        state.generation += 1;
        let ticket = Ticket(state.generation);
        state.pulls.insert(image.to_owned(), Pull::Pending(ticket));
        ticket
    }

    /// The pull of the image ended: it is here.
    pub fn pull_done(&self, image: &str) {
        self.state.borrow_mut().pulls.remove(image);
    }

    /// The pull of the image failed: `prepare` answers `Failed(why)` (every time).
    pub fn pull_fails(&self, image: &str, why: &str) {
        self.state
            .borrow_mut()
            .pulls
            .insert(image.to_owned(), Pull::Failed(why.to_owned()));
    }

    /// The tickets the runtime was asked about a scripted image with, in order (none for the
    /// ask of a start).
    pub fn asks(&self, image: &str) -> Vec<Option<Ticket>> {
        self.state
            .borrow()
            .asks
            .get(image)
            .cloned()
            .unwrap_or_default()
    }
}
