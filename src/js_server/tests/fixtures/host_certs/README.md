# Host certificates for the tests

Throwaway certificates for the tests of `js_server` (the shape of a host certificate) and `js_agent_service` (the
agent listener). Nothing here is a secret: the keys sign nothing but these tests, and the CA's key was not kept.

`host_ca.pem` is a test CA (EC P-256, `CA:TRUE`). Every other certificate is a leaf it signed, valid from
2026-12-01 for a hundred years, with its key beside it (`<name>_key.pem`) and its DER (`<name>_cert.der`). Every leaf
verifies as a client certificate against `host_ca.pem` (`openssl verify -CAfile host_ca.pem -purpose sslclient`),
so only its shape tells them apart:

| Name | Shape | `host_of` |
|---|---|---|
| `farm_1` | DNS `farm-1` and a URI SAN, `clientAuth` only, `CA:FALSE` | `farm-1` |
| `farm_2` | DNS `farm-2`, `clientAuth` only, `CA:FALSE` | `farm-2` |
| `authority` | DNS `farm-1`, `clientAuth` only, `CA:TRUE` | `Authority` |
| `server_too` | DNS `farm-1`, `clientAuth` and `serverAuth` | `KeyUsage` |
| `no_usage` | DNS `farm-1`, no extended key usage | `KeyUsage` |
| `two_names` | DNS `farm-1` and `farm-2`, `clientAuth` only | `HostCount` |
| `no_name` | a URI SAN only, `clientAuth` only | `HostCount` |
| `bad_id` | DNS `Not_A_Host`, `clientAuth` only | `HostId` |

Each leaf was made with OpenSSL 3, from an EC P-256 key and an extension file holding the shape above
(`keyUsage=critical,digitalSignature` for every leaf, `authorityKeyIdentifier=keyid`):

```
openssl req -new -key <name>_key.pem -subj "/CN=<cn>" -out <name>.csr
openssl x509 -req -in <name>.csr -CA host_ca.pem -CAkey <the CA's key> -set_serial 0x<random> \
  -not_before 20261201000000Z -not_after 21261201000000Z -extfile <name>.ext -extensions v3 -out <name>_cert.pem
openssl x509 -in <name>_cert.pem -outform DER -out <name>_cert.der
```
