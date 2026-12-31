"""A key file that is not JSON is refused naming the variable, a failure text that is neither a timeout nor a status answer is a transport
failure, a key the reader refuses is written with the reader's words, and a client that cannot be set up is written as the sentence of its
cause."""

from std.testing import assert_equal, assert_true

from gcp_core import MapEnv, MapFiles

from js_provider_gce.credential import KEY_FILE_VARIABLE, CredentialError, Credentials
from js_provider_gce.error import ApiError
from js_provider_gce.http_call import SetupError
from js_provider_gce.http_error import classify


def _refusal(content: String) -> Optional[CredentialError]:
    var env = MapEnv()
    env.set(KEY_FILE_VARIABLE, "key-dir/key.json")
    var files = MapFiles()
    files.put("key-dir/key.json", content)
    try:
        _ = Credentials.from_sources(env, files)
    except e:
        return Optional[CredentialError](e^)
    return Optional[CredentialError]()


def test_a_key_file_that_is_not_json_is_named_not_json() raises:
    var refused = _refusal("this is not a key")
    assert_true(Bool(refused))
    var text = String(refused.value())
    assert_equal(text, "GOOGLE_APPLICATION_CREDENTIALS: the key file is not JSON")


def test_a_status_text_with_no_code_is_a_transport_failure() raises:
    var got = classify("GET Foo: HTTP 500, NOT_A_CODE")
    assert_equal(String(got), String(ApiError.Transport("GET Foo: HTTP 500, NOT_A_CODE")))


def test_a_key_the_reader_refuses_is_written_with_the_readers_words() raises:
    var refused = CredentialError.Refused("the key is not valid")
    assert_equal(
        String(refused),
        "GOOGLE_APPLICATION_CREDENTIALS: the service-account key is refused: the key is not valid",
    )
    assert_true(refused == CredentialError.Refused("the key is not valid"))
    assert_true(refused != CredentialError.Refused("another reason"))
    assert_true(refused != CredentialError.BadPrivateKey())


def test_a_client_that_cannot_be_set_up_is_written_as_its_cause() raises:
    var setup = SetupError("no TLS roots")
    assert_equal(String(setup), "cannot set up the client: no TLS roots")
    assert_true(setup == SetupError("no TLS roots"))
    assert_true(setup != SetupError("no transport"))


def main() raises:
    test_a_key_file_that_is_not_json_is_named_not_json()
    test_a_status_text_with_no_code_is_a_transport_failure()
    test_a_key_the_reader_refuses_is_written_with_the_readers_words()
    test_a_client_that_cannot_be_set_up_is_written_as_its_cause()
    print("test_edges: PASS")
