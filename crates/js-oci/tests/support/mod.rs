//! A registry in this process: HTTP/1.1 over TLS on a loopback socket, serving the
//! manifests and blobs a test publishes, with the behaviours the client must survive: a
//! token challenge, redirects, tampered bytes, stalls. It also takes pushes: a monolithic
//! blob upload (`POST .../blobs/uploads/`, then `PUT` with `digest=`) and a manifest `PUT`
//! under a tag, which it then serves under the tag and under its digest.
//!
//! A [`Network`] serves the same registries with no socket at all: a client given its
//! connector reaches each fixture started on it at its port over an in-memory stream, and
//! the client's resolution, address policy, TLS and redirects run as they do over TCP.

#![allow(dead_code)]

use std::collections::{BTreeMap, HashMap};
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use js_oci::{Allow, Client, Connect, Digest, Io, Location, Policy};
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::TcpListener;
use tokio_rustls::TlsAcceptor;

pub const REPO: &str = "team/bundle";
pub const LOOPBACK: IpAddr = IpAddr::V4(Ipv4Addr::new(127, 0, 0, 1));

/// The names the fixture's certificate is good for.
pub const REGISTRY: &str = "registry.test";
pub const OTHER: &str = "other.test";

/// A published artifact: manifest bytes and every blob it names.
pub struct Artifact {
    pub manifest: Vec<u8>,
    pub digest: Digest,
    pub config: Vec<u8>,
    pub layers: Vec<Vec<u8>>,
}

pub const BUNDLE_CONFIG: &str = r#"{"os":"darwin","architecture":"arm64","name":"toolchain"}"#;

impl Artifact {
    /// A darwin/arm64 bundle of `layers`.
    pub fn bundle(layers: Vec<Vec<u8>>) -> Self {
        Self::bundle_with_config(layers, BUNDLE_CONFIG)
    }

    pub fn bundle_with_config(layers: Vec<Vec<u8>>, config: &str) -> Self {
        Self::build(
            "application/vnd.oci.image.manifest.v1+json",
            Some("application/vnd.komira.js.bundle.v1"),
            "application/vnd.komira.js.bundle.config.v1+json",
            config.as_bytes().to_vec(),
            "application/vnd.komira.js.bundle.layer.v1.tar+zstd",
            layers,
        )
    }

    /// A container image of `layers` with `config`.
    pub fn image(layers: Vec<Vec<u8>>, config: &str) -> Self {
        Self::build(
            "application/vnd.oci.image.manifest.v1+json",
            None,
            "application/vnd.oci.image.config.v1+json",
            config.as_bytes().to_vec(),
            "application/vnd.oci.image.layer.v1.tar+gzip",
            layers,
        )
    }

    pub fn build(
        manifest_type: &str,
        artifact_type: Option<&str>,
        config_type: &str,
        config: Vec<u8>,
        layer_type: &str,
        layers: Vec<Vec<u8>>,
    ) -> Self {
        let descriptors: Vec<String> = layers
            .iter()
            .map(|l| {
                format!(
                    r#"{{"mediaType":"{layer_type}","digest":"{}","size":{}}}"#,
                    Digest::of(l),
                    l.len()
                )
            })
            .collect();
        let artifact_type = artifact_type
            .map(|t| format!(r#""artifactType":"{t}","#))
            .unwrap_or_default();
        let manifest = format!(
            r#"{{"schemaVersion":2,"mediaType":"{manifest_type}",{artifact_type}"config":{{"mediaType":"{config_type}","digest":"{}","size":{}}},"layers":[{}]}}"#,
            Digest::of(&config),
            config.len(),
            descriptors.join(",")
        )
        .into_bytes();
        Self {
            digest: Digest::of(&manifest),
            manifest,
            config,
            layers,
        }
    }
}

/// How the registry behaves; a test changes it while the registry runs.
#[derive(Default)]
pub struct Behaviour {
    /// Answer 401 with a challenge until a request carries this token.
    pub token: Option<String>,
    /// The token endpoint's answer body.
    pub token_answer: Option<String>,
    /// The token endpoint's status.
    pub token_status: Option<u16>,
    /// The token endpoint answers 401 unless the request's `Authorization` is exactly
    /// this (`Basic <base64>`): a realm that issues tokens to known users only.
    pub token_basic: Option<String>,
    /// Redirects, in order: a request whose path begins with the first of a pair is
    /// answered 307 to the second. `/issued` serves tokens as `/token` does (under the
    /// same `token_basic` rule), so a token realm can be sent there.
    pub redirects: Vec<(String, String)>,
    /// The realm the challenge names; the registry's own `/token` if `None`.
    pub realm: Option<String>,
    /// A challenge with this scheme instead of Bearer.
    pub challenge_scheme: Option<String>,
    /// Always 401.
    pub refuse_token: bool,
    /// 401 with no challenge header.
    pub no_challenge: bool,
    /// The challenge names no scope.
    pub challenge_no_scope: bool,
    /// The challenge names no service.
    pub challenge_no_service: bool,
    /// The default realm has a query already.
    pub realm_query: bool,
    /// Answer blob requests with a redirect to this (`{digest}` is the blob's).
    pub redirect_blobs: Option<String>,
    /// Redirect every path to itself.
    pub redirect_loop: bool,
    /// A redirect with no Location.
    pub redirect_without_location: bool,
    /// Send the headers of a blob and then nothing.
    pub stall_body: bool,
    /// Read the request and never answer.
    pub stall_head: bool,
    /// Status for every request.
    pub status: Option<u16>,
    /// Read the request and close the connection without answering.
    pub hang_up: bool,
    /// Promise a blob's bytes and a hundred more, send the blob, and close.
    pub short_body: bool,
    /// Send manifests and blobs chunked, with a trailer after the last chunk.
    pub trailers: bool,
    /// Read a request for a redirect target (`/cdn/...`) and close without answering.
    pub hang_up_cdn: bool,
    /// The `Location` of an upload's start: the registry's own upload path if `None`, no
    /// `Location` at all if empty.
    pub upload_location: Option<String>,
    /// Status for every `POST` and `PUT` that passed the token check.
    pub write_status: Option<u16>,
    /// The `Docker-Content-Digest` of a stored manifest: the digest of its bytes if `None`,
    /// no header at all if empty.
    pub stored_digest: Option<String>,
}

#[derive(Default)]
struct State {
    blobs: HashMap<String, Vec<u8>>,
    manifests: HashMap<String, (String, Vec<u8>)>,
    log: Vec<String>,
    /// The `Accept` header of each manifest request, by request path.
    accepts: Vec<(String, Option<String>)>,
    behaviour: Behaviour,
    /// Served over plain http: the default token realm says so.
    plain: bool,
}

pub struct Fixture {
    pub port: u16,
    pub cert: CertificateDer<'static>,
    state: Arc<Mutex<State>>,
    /// The accept loop of a fixture on a socket; none in memory.
    task: Option<tokio::task::JoinHandle<()>>,
    /// The network of a fixture served in memory; none on a socket.
    network: Option<Network>,
}

impl Drop for Fixture {
    fn drop(&mut self) {
        if let Some(task) = &self.task {
            task.abort();
        }
    }
}

/// A certificate for exactly `names` and an acceptor that presents it.
fn tls_for(names: Vec<String>) -> (CertificateDer<'static>, TlsAcceptor) {
    let made = rcgen::generate_simple_self_signed(names).expect("certificate");
    let cert = made.cert.der().clone();
    let key = PrivateKeyDer::from(PrivatePkcs8KeyDer::from(made.signing_key.serialize_der()));
    let config = rustls::ServerConfig::builder_with_provider(Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .expect("versions")
    .with_no_client_auth()
    .with_single_cert(vec![cert.clone()], key)
    .expect("server config");
    (cert, TlsAcceptor::from(Arc::new(config)))
}

/// The names a default fixture's certificate is good for.
fn default_names() -> Vec<String> {
    [REGISTRY, OTHER, "127.0.0.1"].map(str::to_owned).to_vec()
}

/// What a fixture served in memory answers with.
#[derive(Clone)]
struct Endpoint {
    acceptor: Option<TlsAcceptor>,
    state: Arc<Mutex<State>>,
}

/// Registries served in memory, by port: no socket is bound or connected. A client made
/// by [`Fixture::client_with`] for a fixture of the network, or given
/// [`Network::connector`], reaches every fixture of the network at its loopback address
/// and port, after the client's own resolution and address checks; an address of no
/// fixture is refused as a closed port is.
#[derive(Clone, Default)]
pub struct Network {
    endpoints: Arc<Mutex<BTreeMap<u16, Endpoint>>>,
}

impl Network {
    /// A registry over TLS, its certificate good for the test names.
    pub fn start(&self) -> Fixture {
        let (cert, acceptor) = tls_for(default_names());
        self.add(cert, Some(acceptor))
    }

    /// A registry over plain http.
    pub fn start_plain(&self) -> Fixture {
        let (cert, _) = tls_for(vec![REGISTRY.to_owned()]);
        self.add(cert, None)
    }

    fn add(&self, cert: CertificateDer<'static>, acceptor: Option<TlsAcceptor>) -> Fixture {
        let state = Arc::new(Mutex::new(State {
            plain: acceptor.is_none(),
            ..State::default()
        }));
        let mut endpoints = self.endpoints.lock().expect("lock");
        let port = 40_000 + u16::try_from(endpoints.len()).expect("ports");
        let endpoint = Endpoint {
            acceptor,
            state: Arc::clone(&state),
        };
        endpoints.insert(port, endpoint);
        Fixture {
            port,
            cert,
            state,
            task: None,
            network: Some(self.clone()),
        }
    }

    /// What a client connects with to reach the network's fixtures.
    pub fn connector(&self) -> Arc<dyn Connect> {
        Arc::new(self.clone())
    }
}

#[async_trait::async_trait]
impl Connect for Network {
    async fn connect(&self, addrs: &[SocketAddr]) -> std::io::Result<Box<dyn Io>> {
        let found = {
            let endpoints = self.endpoints.lock().expect("lock");
            addrs
                .iter()
                .find_map(|addr| endpoints.get(&addr.port()).cloned())
        };
        let Some(endpoint) = found else {
            return Err(std::io::ErrorKind::ConnectionRefused.into());
        };
        let (client, server) = tokio::io::duplex(1 << 16);
        tokio::spawn(async move {
            match endpoint.acceptor {
                Some(acceptor) => {
                    if let Ok(stream) = acceptor.accept(server).await {
                        serve(stream, endpoint.state).await;
                    }
                }
                None => serve(server, endpoint.state).await,
            }
        });
        Ok(Box::new(client))
    }
}

impl Fixture {
    pub async fn start() -> Self {
        Self::start_named(default_names()).await
    }

    /// A registry over TLS served in memory, on a network of its own: no socket.
    pub fn in_memory() -> Self {
        Network::default().start()
    }

    /// The network a fixture served in memory is on.
    pub fn network(&self) -> Network {
        self.network.clone().expect("a fixture served in memory")
    }

    /// A fixture whose certificate is valid for exactly `names`.
    pub async fn start_named(names: Vec<String>) -> Self {
        Self::start_on(Some(names)).await
    }

    /// A registry over plain http on 127.0.0.1: no TLS, so no certificate to trust.
    pub async fn start_plain() -> Self {
        Self::start_on(None).await
    }

    /// A registry over plain http on `[::1]`.
    pub async fn start_plain_v6() -> Self {
        Self::start_at("[::1]:0", None).await
    }

    async fn start_on(tls: Option<Vec<String>>) -> Self {
        Self::start_at("127.0.0.1:0", tls).await
    }

    async fn start_at(bind: &str, tls: Option<Vec<String>>) -> Self {
        let names = tls.clone().unwrap_or_else(|| vec![REGISTRY.to_owned()]);
        let (cert, acceptor) = tls_for(names);
        let acceptor = tls.map(|_| acceptor);
        let listener = TcpListener::bind(bind).await.expect("bind");
        let port = listener.local_addr().expect("addr").port();
        let state = Arc::new(Mutex::new(State {
            plain: acceptor.is_none(),
            ..State::default()
        }));
        let shared = Arc::clone(&state);
        let task = tokio::spawn(async move {
            loop {
                let Ok((stream, _)) = listener.accept().await else {
                    return;
                };
                let state = Arc::clone(&shared);
                let acceptor = acceptor.clone();
                tokio::spawn(async move {
                    match acceptor {
                        Some(acceptor) => {
                            if let Ok(stream) = acceptor.accept(stream).await {
                                serve(stream, state).await;
                            }
                        }
                        None => {
                            // A TLS client hello is not http: hang up at once, so a
                            // client that wrongly speaks TLS here fails and does not wait.
                            let mut first = [0u8; 1];
                            if matches!(stream.peek(&mut first).await, Ok(1)) && first[0] != 0x16 {
                                serve(stream, state).await;
                            }
                        }
                    }
                });
            }
        });
        Self {
            port,
            cert,
            state,
            task: Some(task),
            network: None,
        }
    }

    /// A socket that accepts connections and says nothing: a handshake that never ends.
    pub async fn silent() -> (u16, tokio::task::JoinHandle<()>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let port = listener.local_addr().expect("addr").port();
        let task = tokio::spawn(async move {
            let mut held = Vec::new();
            while let Ok((stream, _)) = listener.accept().await {
                held.push(stream);
            }
        });
        (port, task)
    }

    /// The `host:port` the fixture is reached at under `name`.
    pub fn at(&self, name: &str) -> String {
        format!("{name}:{}", self.port)
    }

    /// The location of `repository` on the fixture as `registry.test`.
    pub fn location(&self, repository: &str) -> Location {
        Location::parse(&format!("{}/{repository}", self.at(REGISTRY))).expect("location")
    }

    /// A client that trusts the fixture, resolves its test names to loopback, and lists
    /// `registry.test` under `team/` as a private registry.
    pub fn client(&self) -> Client {
        self.client_for(&[&format!("{}/team", self.at(REGISTRY))], true)
    }

    /// A client with these allow-list entries, all private or all public.
    pub fn client_for(&self, entries: &[&str], private: bool) -> Client {
        let allow = entries
            .iter()
            .map(|e| {
                let entry = Allow::parse(e).expect("entry");
                if private {
                    entry.private().loopback()
                } else {
                    entry
                }
            })
            .collect();
        self.client_with(allow)
    }

    /// A client with exactly this allow-list.
    pub fn client_with(&self, allow: Vec<Allow>) -> Client {
        let client = Client::with_roots(Policy::new(allow), vec![self.cert.clone()])
            .with_resolved(REGISTRY, LOOPBACK)
            .with_resolved(OTHER, LOOPBACK)
            .with_resolved("rebind.test", LOOPBACK);
        match &self.network {
            Some(network) => client.with_connector(network.connector()),
            None => client,
        }
    }

    /// Publishes `artifact`: its manifest under its digest, and every blob.
    pub fn publish(&self, artifact: &Artifact) {
        let mut state = self.state.lock().expect("lock");
        state.manifests.insert(
            artifact.digest.to_string(),
            (
                "application/vnd.oci.image.manifest.v1+json".to_owned(),
                artifact.manifest.clone(),
            ),
        );
        state.blobs.insert(
            Digest::of(&artifact.config).to_string(),
            artifact.config.clone(),
        );
        for layer in &artifact.layers {
            state
                .blobs
                .insert(Digest::of(layer).to_string(), layer.clone());
        }
    }

    /// Serves `bytes` as the manifest of `digest`, whatever they hash to.
    pub fn publish_manifest_as(&self, digest: &Digest, bytes: &[u8]) {
        let mut state = self.state.lock().expect("lock");
        state.manifests.insert(
            digest.to_string(),
            (
                "application/vnd.oci.image.manifest.v1+json".to_owned(),
                bytes.to_vec(),
            ),
        );
    }

    /// Serves `bytes` as the blob `digest`, whatever they hash to.
    pub fn publish_blob_as(&self, digest: &Digest, bytes: &[u8]) {
        let mut state = self.state.lock().expect("lock");
        state.blobs.insert(digest.to_string(), bytes.to_vec());
    }

    pub fn behave(&self, change: impl FnOnce(&mut Behaviour)) {
        change(&mut self.state.lock().expect("lock").behaviour);
    }

    /// The requests so far, as `<host> GET <path> [<authorization>]`.
    pub fn requests(&self) -> Vec<String> {
        self.state.lock().expect("lock").log.clone()
    }

    /// The manifest the registry holds under `reference` (a tag or a digest), with the media
    /// type it was stored with.
    pub fn manifest(&self, reference: &str) -> Option<(String, Vec<u8>)> {
        self.state
            .lock()
            .expect("lock")
            .manifests
            .get(reference)
            .cloned()
    }

    /// The blob the registry holds as `digest`.
    pub fn blob(&self, digest: &Digest) -> Option<Vec<u8>> {
        self.state
            .lock()
            .expect("lock")
            .blobs
            .get(digest.as_str())
            .cloned()
    }

    /// The `Accept` header (if any) of every request so far, with the path it was sent to.
    pub fn accepts(&self) -> Vec<(String, Option<String>)> {
        self.state.lock().expect("lock").accepts.clone()
    }
}

struct Request {
    method: String,
    path: String,
    authorization: Option<String>,
    accept: Option<String>,
    content_type: Option<String>,
    host: String,
    body: Vec<u8>,
}

async fn read_request<S: tokio::io::AsyncRead + Unpin>(stream: &mut S) -> Option<Request> {
    let mut buf = Vec::new();
    let mut chunk = [0u8; 1024];
    while !buf.windows(4).any(|w| w == b"\r\n\r\n") {
        let n = stream.read(&mut chunk).await.ok()?;
        if n == 0 {
            return None;
        }
        buf.extend_from_slice(&chunk[..n]);
    }
    let end = buf.windows(4).position(|w| w == b"\r\n\r\n")? + 4;
    let text = String::from_utf8_lossy(&buf[..end]).into_owned();
    let mut lines = text.lines();
    let mut first = lines.next()?.split(' ');
    let method = first.next()?.to_owned();
    let path = first.next()?.to_owned();
    let headers: Vec<(&str, &str)> = lines
        .filter_map(|l| l.split_once(':'))
        .map(|(k, v)| (k, v.trim()))
        .collect();
    let header = |name: &str| {
        headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| (*v).to_owned())
    };
    let length: usize = header("content-length")
        .and_then(|v| v.parse().ok())
        .unwrap_or(0);
    let mut body = buf[end..].to_vec();
    while body.len() < length {
        let n = stream.read(&mut chunk).await.ok()?;
        if n == 0 {
            return None;
        }
        body.extend_from_slice(&chunk[..n]);
    }
    Some(Request {
        method,
        path,
        authorization: header("authorization"),
        accept: header("accept"),
        content_type: header("content-type"),
        host: header("host").unwrap_or_default(),
        body,
    })
}

fn response(status: u16, headers: &[(&str, String)], body: &[u8]) -> Vec<u8> {
    let mut out = format!(
        "HTTP/1.1 {status} X\r\nContent-Length: {}\r\nConnection: close\r\n",
        body.len()
    );
    for (k, v) in headers {
        out.push_str(&format!("{k}: {v}\r\n"));
    }
    out.push_str("\r\n");
    let mut out = out.into_bytes();
    out.extend_from_slice(body);
    out
}

async fn serve<S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin>(
    mut stream: S,
    state: Arc<Mutex<State>>,
) {
    let Some(request) = read_request(&mut stream).await else {
        return;
    };
    let answer = {
        let mut s = state.lock().expect("lock");
        let auth = request.authorization.clone().unwrap_or_default();
        s.log.push(format!(
            "{} {} {} [{auth}]",
            request.host, request.method, request.path
        ));
        s.accepts
            .push((request.path.clone(), request.accept.clone()));
        match answer(&s, &request) {
            Answer::Store => store(&mut s, &request),
            other => other,
        }
    };
    match answer {
        Answer::Bytes(bytes) => {
            let _ = stream.write_all(&bytes).await;
            let _ = stream.shutdown().await;
        }
        Answer::StallBody(head) => {
            let _ = stream.write_all(&head).await;
            let _ = stream.flush().await;
            std::future::pending::<()>().await;
        }
        Answer::StallHead => std::future::pending::<()>().await,
        Answer::HangUp | Answer::Store => {}
    }
}

/// `bytes` as a chunked answer with a trailer after the last chunk.
fn chunked(bytes: &[u8]) -> Vec<u8> {
    let mut out = format!(
        "HTTP/1.1 200 X\r\nTransfer-Encoding: chunked\r\nTrailer: X-Sum\r\nConnection: close\r\n\r\n{:x}\r\n",
        bytes.len()
    )
    .into_bytes();
    out.extend_from_slice(bytes);
    out.extend_from_slice(b"\r\n0\r\nX-Sum: 1\r\n\r\n");
    out
}

enum Answer {
    Bytes(Vec<u8>),
    HangUp,
    StallBody(Vec<u8>),
    StallHead,
    /// A `POST` or `PUT` that passed the token check: [`store`] answers it.
    Store,
}

fn answer(s: &State, request: &Request) -> Answer {
    let b = &s.behaviour;
    let path = request.path.as_str();
    if b.stall_head {
        return Answer::StallHead;
    }
    if b.hang_up || (b.hang_up_cdn && path.starts_with("/cdn/")) {
        return Answer::HangUp;
    }
    if let Some(status) = b.status {
        return Answer::Bytes(response(status, &[], b"nope"));
    }
    if b.redirect_loop {
        return Answer::Bytes(response(307, &[("Location", path.to_owned())], b""));
    }
    if b.redirect_without_location {
        return Answer::Bytes(response(307, &[], b""));
    }
    if let Some((_, to)) = b
        .redirects
        .iter()
        .find(|(from, _)| path.starts_with(from.as_str()))
    {
        return Answer::Bytes(response(307, &[("Location", to.clone())], b""));
    }
    if path.starts_with("/token") || path.starts_with("/issued") {
        if b.token_basic.is_some() && request.authorization != b.token_basic {
            return Answer::Bytes(response(
                401,
                &[("WWW-Authenticate", r#"Basic realm="tokens""#.to_owned())],
                b"who are you",
            ));
        }
        if let Some(status) = b.token_status {
            return Answer::Bytes(response(status, &[], b"no token"));
        }
        let body = b
            .token_answer
            .clone()
            .unwrap_or_else(|| format!(r#"{{"token":"{}"}}"#, b.token.clone().unwrap_or_default()));
        return Answer::Bytes(response(200, &[], body.as_bytes()));
    }
    if let Some(target) = path.strip_prefix("/cdn/") {
        let digest = target.split('?').next().unwrap_or_default();
        return Answer::Bytes(match s.blobs.get(digest) {
            Some(bytes) => response(200, &[], bytes),
            None => response(404, &[], b""),
        });
    }
    if b.token.is_some() || b.refuse_token {
        let wanted = b.token.as_ref().map(|t| format!("Bearer {t}"));
        if b.refuse_token || request.authorization != wanted {
            return Answer::Bytes(challenge(b, request, s.plain));
        }
    }
    // The version check a registry client of the distribution API (Podman's) makes before a
    // pull: 200 says this is a registry. js-oci's client never asks it.
    if request.method == "GET" && path == "/v2/" {
        return Answer::Bytes(response(200, &[], b"{}"));
    }
    if request.method == "POST" || request.method == "PUT" {
        return Answer::Store;
    }
    if let Some((_, rest)) = path.split_once("/manifests/") {
        return match s.manifests.get(rest) {
            Some((_, bytes)) if b.trailers => Answer::Bytes(chunked(bytes)),
            Some((media, bytes)) => {
                Answer::Bytes(response(200, &[("Content-Type", media.clone())], bytes))
            }
            None => Answer::Bytes(response(404, &[], b"")),
        };
    }
    if let Some((_, digest)) = path.split_once("/blobs/") {
        if let Some(to) = &b.redirect_blobs {
            let to = to.replace("{digest}", digest);
            return Answer::Bytes(response(307, &[("Location", to)], b""));
        }
        return match s.blobs.get(digest) {
            Some(bytes) if b.trailers => Answer::Bytes(chunked(bytes)),
            Some(bytes) if b.short_body || b.stall_body => {
                let head = format!(
                    "HTTP/1.1 200 X\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    bytes.len() + 100
                );
                if b.stall_body {
                    Answer::StallBody(head.into_bytes())
                } else {
                    Answer::Bytes([head.as_bytes(), bytes].concat())
                }
            }
            Some(bytes) => Answer::Bytes(response(200, &[], bytes)),
            None => Answer::Bytes(response(404, &[], b"")),
        };
    }
    Answer::Bytes(response(404, &[], b""))
}

/// The answer to a write that passed the token check: an upload's start, a blob's `PUT`
/// (stored when its bytes hash to its `digest=`, 400 otherwise) or a manifest's `PUT`
/// (stored under its reference and its digest).
fn store(s: &mut State, request: &Request) -> Answer {
    let b = &s.behaviour;
    if let Some(status) = b.write_status {
        return Answer::Bytes(response(status, &[], b"no writes"));
    }
    let path = request.path.as_str();
    if request.method == "POST" && path.ends_with("/blobs/uploads/") {
        let location = b
            .upload_location
            .clone()
            .unwrap_or_else(|| format!("{path}{}", s.log.len()));
        let headers: Vec<(&str, String)> = if location.is_empty() {
            Vec::new()
        } else {
            vec![("Location", location)]
        };
        return Answer::Bytes(response(202, &headers, b""));
    }
    if request.method == "PUT" && path.contains("/blobs/uploads/") {
        let wanted = path
            .split_once("digest=")
            .map(|(_, d)| d.split('&').next().unwrap_or_default().replace("%3A", ":"))
            .unwrap_or_default();
        let got = Digest::of(&request.body).to_string();
        if wanted != got {
            return Answer::Bytes(response(400, &[], b"digest invalid"));
        }
        s.blobs.insert(got, request.body.clone());
        return Answer::Bytes(response(201, &[], b""));
    }
    if let (Some((_, reference)), "PUT") = (path.split_once("/manifests/"), request.method.as_str())
    {
        let digest = Digest::of(&request.body).to_string();
        let media = request.content_type.clone().unwrap_or_default();
        let stored = b.stored_digest.clone().unwrap_or_else(|| digest.clone());
        let headers: Vec<(&str, String)> = if stored.is_empty() {
            Vec::new()
        } else {
            vec![("Docker-Content-Digest", stored)]
        };
        let entry = (media, request.body.clone());
        s.manifests.insert(reference.to_owned(), entry.clone());
        s.manifests.insert(digest, entry);
        return Answer::Bytes(response(201, &headers, b""));
    }
    Answer::Bytes(response(405, &[], b""))
}

/// The 401 that asks for a token.
fn challenge(b: &Behaviour, request: &Request, plain: bool) -> Vec<u8> {
    let scheme_of_realm = if plain { "http" } else { "https" };
    let scheme = b.challenge_scheme.as_deref().unwrap_or("Bearer");
    let service = if b.challenge_no_service {
        ""
    } else {
        r#",service="fake-registry""#
    };
    let scope = if b.challenge_no_scope {
        ""
    } else {
        r#",scope="repository:team/bundle:pull""#
    };
    let query = if b.realm_query { "?client=js" } else { "" };
    let realm = b
        .realm
        .clone()
        .unwrap_or_else(|| format!("{scheme_of_realm}://{}/token{query}", request.host));
    let mut headers = Vec::new();
    if !b.no_challenge {
        headers.push((
            "WWW-Authenticate",
            format!(r#"{scheme} realm="{realm}"{service}{scope}"#),
        ));
    }
    response(401, &headers, b"")
}

/// Where the layout directory `root` keeps the blob `digest`.
pub fn blob_path(root: &Path, digest: &Digest) -> PathBuf {
    root.join("blobs").join("sha256").join(digest.hex())
}

/// Writes `artifact` as an OCI image-layout directory at `root` (which exists): the
/// `oci-layout` marker, an `index.json` listing its manifest, and every blob under its
/// digest.
pub fn write_layout(root: &Path, artifact: &Artifact) {
    std::fs::create_dir_all(root.join("blobs").join("sha256")).expect("blobs");
    std::fs::write(root.join("oci-layout"), r#"{"imageLayoutVersion":"1.0.0"}"#)
        .expect("oci-layout");
    write_index(root, &[&artifact.digest]);
    let blobs = [&artifact.manifest, &artifact.config]
        .into_iter()
        .chain(&artifact.layers);
    for blob in blobs {
        std::fs::write(blob_path(root, &Digest::of(blob)), blob).expect("blob");
    }
}

/// Writes an `index.json` that lists `manifests`.
pub fn write_index(root: &Path, manifests: &[&Digest]) {
    let entries: Vec<String> = manifests
        .iter()
        .map(|d| {
            format!(
                r#"{{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"{d}","size":1}}"#
            )
        })
        .collect();
    std::fs::write(
        root.join("index.json"),
        format!(
            r#"{{"schemaVersion":2,"manifests":[{}]}}"#,
            entries.join(",")
        ),
    )
    .expect("index.json");
}

/// One entry of [`index_of`]: a media type, a digest, and the platform (`os`,
/// `architecture`) it states, or none.
pub type IndexEntry<'a> = (&'a str, &'a Digest, Option<(&'a str, &'a str)>);

/// An OCI image index that lists `entries` ([`IndexEntry`]).
pub fn index_of(entries: &[IndexEntry<'_>]) -> Vec<u8> {
    let entries: Vec<String> = entries
        .iter()
        .map(|(media, digest, platform)| {
            let platform = platform
                .map(|(os, arch)| format!(r#","platform":{{"architecture":"{arch}","os":"{os}"}}"#))
                .unwrap_or_default();
            format!(r#"{{"mediaType":"{media}","digest":"{digest}","size":1{platform}}}"#)
        })
        .collect();
    format!(
        r#"{{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[{}]}}"#,
        entries.join(",")
    )
    .into_bytes()
}
