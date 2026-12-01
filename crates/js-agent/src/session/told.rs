//! A value of the host the server keeps from heartbeats (the mount providers down,
//! `providers_down`), which a heartbeat carries only when it differs from what the server last
//! took, and again until a heartbeat that carried it is answered with a success: [`Told`].

/// What the server last took of a value, and what the heartbeat in flight says of it.
#[derive(Debug, Default)]
pub(super) struct Told<T> {
    /// What the server last took: the value a session begins with, until a heartbeat that
    /// carried another was answered.
    took: T,
    /// What the heartbeat in flight carries; `None` when it carries nothing of the value.
    saying: Option<T>,
}

impl<T: Clone + PartialEq> Told<T> {
    /// What a heartbeat about to be sent carries of the value, which is `now`: `now` when it
    /// differs from what the server last took, else nothing.
    pub(super) fn say(&mut self, now: T) -> Option<T> {
        self.saying = (now != self.took).then_some(now);
        self.saying.clone()
    }

    /// The heartbeat in flight was answered with a success: the server took what it carried.
    pub(super) fn taken(&mut self) {
        if let Some(said) = self.saying.take() {
            self.took = said;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::Told;

    /// Asserts the round of a value: a new session (the default) says nothing while the value
    /// is what it began with; a change is said, and said again while no heartbeat that carried
    /// it was answered; once one was, the same value is not said again; going back to the
    /// value the session began with is a change too, and said. Catches a value said at every
    /// beat, one never said again after a lost beat, and a return to the first value that is
    /// never said (a provider that serves again would stay down at the server).
    #[test]
    fn a_value_is_said_until_a_beat_that_carried_it_is_answered() {
        let mut told: Told<Vec<String>> = Told::default();
        assert_eq!(told.say(Vec::new()), None);
        told.taken();
        let down = vec!["tierstore".to_owned()];
        assert_eq!(told.say(down.clone()), Some(down.clone()));
        assert_eq!(
            told.say(down.clone()),
            Some(down.clone()),
            "the beat was not answered"
        );
        told.taken();
        assert_eq!(told.say(down), None);
        told.taken();
        assert_eq!(told.say(Vec::new()), Some(Vec::new()));
        told.taken();
        assert_eq!(told.say(Vec::new()), None);
    }
}
