//! One page of the prune ([`EndedHistory::prune_page`]): the oldest rows past the window, no
//! more than the page's limit, each with its index entry.

use std::num::NonZeroUsize;

use super::tests::{all, bare, ends, on_both, put_all};
use super::*;

const DAY: u64 = 86_400_000;

/// Asserts that a page deletes the oldest rows past the window and no more than its limit, says
/// whether its page was full, and deletes each row's index entry with it; that the pages that
/// follow delete the rest and then nothing; and that the row that ended exactly at the window,
/// and the rows inside it, are kept. Catches a page that deletes past its limit (all of the
/// prune in one call), one that deletes the newest rows first, an index entry left behind, a
/// page that says there is more when its scan was not full (or none when it was), and the
/// window's edge moved by a millisecond.
#[test]
fn a_page_of_the_prune_deletes_the_oldest_rows_up_to_its_limit() {
    on_both("ended-prune-page", |store| {
        let now = 100 * DAY;
        let window = 90 * DAY;
        let history = EndedHistory::new(store);
        for n in 0..5 {
            assert_eq!(history.put(&bare(n, &format!("old-{n}"))), Ok(true));
        }
        put_all(
            store,
            &[bare(now - window, "edge"), bare(now - 1, "recent")],
        );
        let two = NonZeroUsize::new(2).unwrap();
        let first = history.prune_page(now, window, two);
        assert_eq!(
            first,
            Ok(Pruned {
                deleted: 2,
                more: true
            })
        );
        assert_eq!(ends(&all(store)), [2, 3, 4, now - window, now - 1]);
        let index: Vec<String> = store
            .scan_prefix(ENDED_ID_PREFIX)
            .unwrap()
            .into_iter()
            .map(|(key, _)| key)
            .collect();
        assert_eq!(
            index,
            [
                "usage/ended-id/old-2",
                "usage/ended-id/old-3",
                "usage/ended-id/old-4"
            ]
        );
        let second = history.prune_page(now, window, two);
        assert_eq!(
            second,
            Ok(Pruned {
                deleted: 2,
                more: true
            })
        );
        let last = history.prune_page(now, window, two);
        assert_eq!(
            last,
            Ok(Pruned {
                deleted: 1,
                more: false
            })
        );
        assert_eq!(
            history.prune_page(now, window, two),
            Ok(Pruned::default()),
            "nothing past the window is left"
        );
        assert_eq!(ends(&all(store)), [now - window, now - 1]);
        assert!(store.scan_prefix(ENDED_ID_PREFIX).unwrap().is_empty());
    });
}
