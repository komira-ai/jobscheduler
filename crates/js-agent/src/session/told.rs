//! The mount providers down as the heartbeats carry them (`providers_down`): [`Told`]. A list
//! that names a provider rides every heartbeat, so a server that did not take an earlier one
//! (another instance, or one that took the host up from its row) learns it from the next; the
//! empty list, once every provider serves again, rides each heartbeat until one that carried it
//! is answered with a success, and then none does.

/// The providers down the server last took, and what the heartbeat in flight says of them.
#[derive(Debug, Default)]
pub(super) struct Told {
    /// What the server last took: none at a welcome, then the list of the last heartbeat that
    /// carried one and was answered with a success.
    took: Vec<String>,
    /// What the heartbeat in flight carries; `None` when it carries nothing of the providers.
    saying: Option<Vec<String>>,
}

impl Told {
    /// What a heartbeat about to be sent carries of the providers down, which are `now`: `now`
    /// when it names any, or when it differs from what the server last took; else nothing.
    pub(super) fn say(&mut self, now: Vec<String>) -> Option<Vec<String>> {
        let carried = (now != self.took) | !now.is_empty();
        self.saying = carried.then_some(now);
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

    /// Asserts the round of the list: a new session (the default) says nothing while no
    /// provider is down; a list that names one is said at every beat, answered or not; once
    /// every provider serves again the empty list is said until a beat that carried it is
    /// answered, and then nothing. Catches a list said only once (a server that did not take
    /// it would place jobs over a dead mount), an empty list said at every beat, and one never
    /// said after the providers came back (the server would hold them down for ever).
    #[test]
    fn a_list_naming_a_provider_rides_every_beat_and_the_empty_one_until_answered() {
        let mut told = Told::default();
        assert_eq!(told.say(Vec::new()), None);
        told.taken();
        let down = vec!["tierstore".to_owned()];
        assert_eq!(told.say(down.clone()), Some(down.clone()));
        assert_eq!(told.say(down.clone()), Some(down.clone()), "not answered");
        told.taken();
        assert_eq!(
            told.say(down.clone()),
            Some(down),
            "answered, and said again"
        );
        told.taken();
        assert_eq!(told.say(Vec::new()), Some(Vec::new()));
        assert_eq!(told.say(Vec::new()), Some(Vec::new()), "not answered");
        told.taken();
        assert_eq!(told.say(Vec::new()), None);
    }
}
