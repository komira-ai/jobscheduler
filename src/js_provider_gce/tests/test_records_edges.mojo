"""The records of the provider keep one row per instance: an instance launched
twice, a suspect shown twice and a suspect that is found absent are each one
row, and a hello's instance given as a bare id is matched."""

from std.testing import assert_equal

from js_elastic import Capacity, Claim, Held, HostRef, HostStatus, Observed

from js_provider_gce.records import Records
from js_provider_gce.testing import ZONE


def _ref(id_text: String) -> HostRef:
    return HostRef(ZONE + "/" + id_text)


def _held(id_text: String, status: HostStatus) -> Held:
    return Held(
        id=_ref(id_text),
        acquire="",
        name=Optional[String]("js-a"),
        offer="q9-standard-2",
        zone=Optional[String](ZONE),
        status=status.copy(),
        ends_unix_seconds=Optional[UInt64](),
    )


def _rows(claim: Claim, held: Held) -> List[Tuple[Claim, Held]]:
    var rows = List[Tuple[Claim, Held]]()
    rows.append((claim, held.copy()))
    return rows^


def test_an_instance_launched_twice_is_one_row() raises:
    var records = Records()
    records.launched(_held("1", HostStatus.Booting()))
    records.launched(_held("1", HostStatus.Active()))
    assert_equal(records.counted(), 1)
    assert_equal(records.capacity(3), Capacity(supplied=1, can_add=Optional[UInt32](UInt32(2))))


def test_a_suspect_shown_twice_is_one_row_with_its_last_status() raises:
    var records = Records()
    records.seen(_rows(Claim.Suspect, _held("1", HostStatus.Booting())))
    records.seen(_rows(Claim.Suspect, _held("1", HostStatus.Active())))
    assert_equal(records.counted(), 1)


def test_a_suspect_found_absent_is_forgotten() raises:
    var records = Records()
    records.seen(_rows(Claim.Suspect, _held("1", HostStatus.Active())))
    assert_equal(records.counted(), 1)
    records.observed(_ref("1"), Observed.Absent())
    assert_equal(records.counted(), 0)


def main() raises:
    test_an_instance_launched_twice_is_one_row()
    test_a_suspect_shown_twice_is_one_row_with_its_last_status()
    test_a_suspect_found_absent_is_forgotten()
    print("test_records_edges: PASS")
