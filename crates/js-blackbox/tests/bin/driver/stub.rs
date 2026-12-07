//! The stand-ins that answer in the server's place on the agent's way to it (the router sends the
//! agent's connections to one while a scenario's fault lasts):
//!
//! - [`Answering`]: a TLS server with the server's own certificate, which the agent trusts, that
//!   answers every request with one status and a coded body (`{"error":"<code>"}`), as the
//!   server's error answers are coded: a server answering 503 while its store cannot be
//!   written, or a proxy in front of it answering 404 for a route it does not have;
//! - [`Hanging`]: a port that takes every connection and never answers, not even the TLS
//!   handshake: a server whose every call hangs.
//!
//! Each counts what it took, so a scenario can hold that the fault reached the agent (or the
//! hook) and is not judged by an agent that sent nothing.

use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::thread;

use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use rustls::{ServerConfig, ServerConnection, StreamOwned};

/// The largest request head and body the stand-in reads.
const MAX_REQUEST: usize = 1 << 20;

/// A status and the code of its body.
#[derive(Clone)]
struct Answer {
    status: u16,
    code: String,
}

/// The TLS stand-in that answers every request with one status.
pub struct Answering {
    /// Its loopback address.
    pub addr: SocketAddr,
    answer: Arc<Mutex<Answer>>,
    answered: Arc<AtomicU32>,
}

impl Answering {
    /// Starts it on a free loopback port with the server's certificate `der` and key `key_der`
    /// (PKCS #8), answering 503 `session-unavailable` until [`Answering::answer`] says otherwise.
    ///
    /// # Panics
    ///
    /// When the certificate is refused or no port can be bound.
    pub fn start(der: &[u8], key_der: &[u8]) -> Answering {
        let provider = Arc::new(rustls::crypto::ring::default_provider());
        let config = ServerConfig::builder_with_provider(provider)
            .with_safe_default_protocol_versions()
            .expect("the stand-in's TLS versions")
            .with_no_client_auth()
            .with_single_cert(
                vec![CertificateDer::from(der.to_vec())],
                PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(key_der.to_vec())),
            )
            .expect("the stand-in's certificate");
        let config = Arc::new(config);
        let listener = TcpListener::bind("127.0.0.1:0").expect("the stand-in's port");
        let addr = listener.local_addr().expect("the stand-in's address");
        let answer = Arc::new(Mutex::new(Answer {
            status: 503,
            code: "session-unavailable".to_owned(),
        }));
        let answered = Arc::new(AtomicU32::new(0));
        let (serving, count) = (Arc::clone(&answer), Arc::clone(&answered));
        thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(stream) = stream else { continue };
                let (config, answer, count) = (
                    Arc::clone(&config),
                    Arc::clone(&serving),
                    Arc::clone(&count),
                );
                thread::spawn(move || {
                    let answer = answer
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .clone();
                    if serve(config, stream, &answer).is_ok() {
                        count.fetch_add(1, Ordering::SeqCst);
                    }
                });
            }
        });
        Answering {
            addr,
            answer,
            answered,
        }
    }

    /// Answers every request from now on with `status` and the body `{"error":"<code>"}`.
    pub fn answer(&self, status: u16, code: &str) {
        *self.answer.lock().unwrap_or_else(PoisonError::into_inner) = Answer {
            status,
            code: code.to_owned(),
        };
    }

    /// How many requests it has answered.
    pub fn answered(&self) -> u32 {
        self.answered.load(Ordering::SeqCst)
    }
}

/// Reads one request on `stream` over TLS and answers it with `answer`, then closes.
fn serve(config: Arc<ServerConfig>, stream: TcpStream, answer: &Answer) -> io::Result<()> {
    let connection = ServerConnection::new(config).map_err(io::Error::other)?;
    let mut tls = BufReader::new(StreamOwned::new(connection, stream));
    let mut length = 0usize;
    let mut head = 0usize;
    loop {
        let mut line = String::new();
        let read = tls.read_line(&mut line)?;
        head += read;
        if read == 0 || head > MAX_REQUEST {
            return Err(io::Error::other("the request ended before its head did"));
        }
        if line == "\r\n" {
            break;
        }
        if let Some((name, value)) = line.split_once(':')
            && name.eq_ignore_ascii_case("content-length")
        {
            length = value.trim().parse().unwrap_or(0).min(MAX_REQUEST);
        }
    }
    let mut body = vec![0u8; length];
    tls.read_exact(&mut body)?;
    let text = format!("{{\"error\":\"{}\"}}", answer.code);
    let reason = match answer.status {
        404 => "Not Found",
        503 => "Service Unavailable",
        _ => "Error",
    };
    let mut tls = tls.into_inner();
    write!(
        tls,
        "HTTP/1.1 {} {reason}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{text}",
        answer.status,
        text.len()
    )?;
    tls.conn.send_close_notify();
    tls.flush()
}

/// The port that takes every connection and never answers.
pub struct Hanging {
    /// Its loopback address.
    pub addr: SocketAddr,
    /// How many connections it took.
    taken: Arc<AtomicU32>,
    /// How many of them the other side has not closed yet: a call that hangs on it still.
    open: Arc<AtomicU32>,
}

impl Hanging {
    /// Starts it on a free loopback port.
    ///
    /// # Panics
    ///
    /// When no port can be bound.
    pub fn start() -> Hanging {
        let listener = TcpListener::bind("127.0.0.1:0").expect("the hanging port");
        let addr = listener.local_addr().expect("the hanging port's address");
        let (taken, open) = (Arc::new(AtomicU32::new(0)), Arc::new(AtomicU32::new(0)));
        let (taking, opened) = (Arc::clone(&taken), Arc::clone(&open));
        thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                taking.fetch_add(1, Ordering::SeqCst);
                opened.fetch_add(1, Ordering::SeqCst);
                let closed = Arc::clone(&opened);
                // Reads what the caller sends, answers nothing, and counts the connection closed
                // once the caller has ended it.
                thread::spawn(move || {
                    let mut stream = stream;
                    let _ = io::copy(&mut stream, &mut io::sink());
                    closed.fetch_sub(1, Ordering::SeqCst);
                });
            }
        });
        Hanging { addr, taken, open }
    }

    /// How many of the connections it took the other side has not closed: calls that hang on it
    /// now.
    pub fn hanging(&self) -> u32 {
        self.open.load(Ordering::SeqCst)
    }

    /// How many connections it took.
    pub fn taken(&self) -> u32 {
        self.taken.load(Ordering::SeqCst)
    }
}
