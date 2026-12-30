"""A refusal of the kind and a dropped machine type print as the words that
name them."""

from std.testing import assert_equal

from js_provider_gce.kind import Refused
from js_provider_gce.translate import Dropped


def test_a_refusal_prints_its_field_then_its_reason() raises:
    assert_equal(String(Refused("project", "is not a project id")), "project: is not a project id")


def test_a_dropped_machine_type_prints_its_cause() raises:
    assert_equal(String(Dropped.Arch), "Arch")
    assert_equal(String(Dropped.Unnamed), "Unnamed")


def main() raises:
    test_a_refusal_prints_its_field_then_its_reason()
    test_a_dropped_machine_type_prints_its_cause()
    print("test_writes: PASS")
