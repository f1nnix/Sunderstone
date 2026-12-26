//! Remote access: Sunderstone's MCP tools over HTTP for agents elsewhere (on
//! another machine, through Tailscale or an SSH tunnel; in a container),
//! beside the agents' socket ([`crate::bridge`]). Off until the user turns
//! it on (Settings ▸ Agents; `remote_mcp` in settings.json): the core says
//! where to listen (`BridgeOp::Remote`) and the runtime answers with
//! `BridgeEvent::Remote` (where it listens, why it can't, the token).
//!
//! The transport is MCP's Streamable HTTP without streams: `POST /mcp`
//! with one JSON-RPC message; a request is answered `200` with
//! `application/json` (its answer), a notification or a response `202
//! Accepted` with no body; `GET` (and anything else) is `405` with
//! `Allow: POST`; there are no sessions. Each message goes through
//! `sunderstone_api`'s [`McpServer`] offering only the remote operations
//! ([`mcp::remote`]), and each call reaches the core as the socket's
//! requests do (an `Event::Bridge` request, on a connection id of its own
//! from [`CONN_BASE`] up), marked `remote`: the core refuses `app.run` of
//! commands that start agents. A call the core doesn't answer within
//! [`CALL_TIMEOUT`] is a JSON-RPC error. HTTP/1.1 keep-alive and chunked
//! bodies work; there is no TLS.
//!
//! What a request must be, checked in this order (an error closes the
//! connection):
//! * no `Origin` header (`403`): MCP's guard against DNS rebinding — a
//!   web page's requests carry one, MCP clients' don't;
//! * `Authorization: Bearer <token>` (`401` with `WWW-Authenticate:
//!   Bearer`), compared in constant time;
//! * the path `/mcp` (`404`), the method `POST` (`405`);
//! * JSON (`Content-Type`, if given: `415`), a protocol version Sunderstone
//!   speaks (`MCP-Protocol-Version`, if given: `400`);
//! * a length (`411`), at most [`MAX_BODY`] (`413`).
//!
//! The token is [`TOKEN_FILE`] in the support folder, mode 0600, as the
//! socket is: 32 random bytes in hex, made when remote access is first
//! turned on, replaced by Regenerate (`BridgeOp::NewToken`; the old one
//! stops working at once). Not in the Keychain: a build signed another
//! way (Apple Development, Developer ID) would make macOS ask for it.
//!
//! Requests count as the bridge's activity (`Runtime::bridge_activity`)
//! while they are handled, so an Sunderstone started in the background stays
//! for them.
//!
//! Threads: `sunderstone-remote` accepts; each connection (at most
//! [`MAX_CONNECTIONS`]) has an `sunderstone-remote-conn` thread, and each tool
//! call an `sunderstone-mcp-call` thread of the MCP server's.

use std::collections::HashMap;
use std::fs::OpenOptions;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, Shutdown, SocketAddr, TcpListener, TcpStream};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, mpsc};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use sunderstone_api::mcp::{self, Cancel, Caller, McpServer, PROTOCOL_VERSIONS};
use sunderstone_api::{ApiError, FAILED, INVALID_REQUEST, METHOD_NOT_FOUND, PARSE_ERROR};
use sunderstone_app::RemoteListen;
use sunderstone_app::bridge::{BridgeEvent, BridgeRequest};
use parking_lot::Mutex;
use serde_json::{Value, json};

use crate::CoreApp;
use crate::bridge::BridgeActivity;
use crate::exec::{Inbox, Msg};

/// The token's file in the support folder.
pub const TOKEN_FILE: &str = "remote-mcp-token";
/// The one path served.
pub const PATH: &str = "/mcp";
/// The largest request body taken.
pub const MAX_BODY: usize = 4 << 20;
/// The longest request line and headers, together.
const MAX_HEAD: usize = 64 << 10;
const MAX_HEADERS: usize = 100;
/// How long a call may take before its answer is an error.
pub const CALL_TIMEOUT: Duration = Duration::from_secs(120);
/// How long a connection may wait between requests (and a request
/// between its parts).
const IDLE: Duration = Duration::from_secs(60);
const WRITE_TIMEOUT: Duration = Duration::from_secs(30);
/// Connections open at once; more are answered `503`.
pub const MAX_CONNECTIONS: usize = 32;
/// The connection ids remote calls have in the core: one each, from here
/// up (the socket's count from 1).
pub const CONN_BASE: u64 = 1 << 40;
/// How often a call waiting for the core looks whether it was cancelled.
const POLL: Duration = Duration::from_millis(100);

// ----- the token -------------------------------------------------------------------------

/// Only its owner may read `path`.
fn keep_private(path: &Path) {
    if let Ok(meta) = std::fs::metadata(path)
        && meta.permissions().mode() & 0o077 != 0
    {
        let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600));
    }
}

/// The token in the support folder `dir`, if there is one: the file's
/// text, trimmed, of 32 or more visible ASCII characters.
pub fn read_token(dir: &Path) -> Option<String> {
    let path = dir.join(TOKEN_FILE);
    let text = std::fs::read_to_string(&path).ok()?;
    let token = text.trim();
    if token.len() < 32 || !token.bytes().all(|b| b.is_ascii_graphic()) {
        return None;
    }
    keep_private(&path);
    Some(token.to_string())
}

/// A new token in `dir`, replacing the old: 32 random bytes as hex, in a
/// file only its owner may read.
pub fn new_token(dir: &Path) -> io::Result<String> {
    let mut bytes = [0u8; 32];
    std::fs::File::open("/dev/urandom")?.read_exact(&mut bytes)?;
    let token: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
    std::fs::create_dir_all(dir)?;
    let tmp = dir.join(format!(".{TOKEN_FILE}.{}", std::process::id()));
    let _ = std::fs::remove_file(&tmp);
    let written = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&tmp)
        .and_then(|mut f| f.write_all(format!("{token}\n").as_bytes()).and_then(|()| f.sync_all()))
        .and_then(|()| std::fs::rename(&tmp, dir.join(TOKEN_FILE)));
    if let Err(err) = written {
        let _ = std::fs::remove_file(&tmp);
        return Err(err);
    }
    Ok(token)
}

/// `a == b`, taking as long whatever they hold (their lengths aside).
fn same_bytes(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let diff = a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y));
    std::hint::black_box(diff) == 0
}

// ----- listening -------------------------------------------------------------------------

/// Where `listen` binds: an IP address (IPv6 with or without brackets) or
/// `localhost`, and the port.
pub fn bind_address(listen: &RemoteListen) -> Result<SocketAddr, String> {
    let address = listen.address.trim();
    let ip: IpAddr = if address.eq_ignore_ascii_case("localhost") {
        Ipv4Addr::LOCALHOST.into()
    } else {
        let bare = address.strip_prefix('[').and_then(|a| a.strip_suffix(']')).unwrap_or(address);
        bare.parse().map_err(|_| format!("“{address}” isn’t an IP address (127.0.0.1, this Mac’s Tailscale address or 0.0.0.0)"))?
    };
    Ok(SocketAddr::new(ip, listen.port))
}

fn bind_error(addr: SocketAddr, err: &io::Error) -> String {
    match err.kind() {
        io::ErrorKind::AddrInUse => format!("{addr} is in use (another app listens there)"),
        io::ErrorKind::AddrNotAvailable => format!("{} isn’t an address of this Mac", addr.ip()),
        io::ErrorKind::PermissionDenied => format!("Sunderstone may not listen at {addr}"),
        _ => format!("couldn’t listen at {addr}: {err}"),
    }
}

/// Remote access listening, and its connections.
pub(crate) struct Listener {
    addr: SocketAddr,
    token: Arc<Mutex<String>>,
    stop: Arc<AtomicBool>,
    streams: Arc<Mutex<HashMap<u64, TcpStream>>>,
    thread: Option<JoinHandle<()>>,
}

/// Listens where `listen` says, calls going to the core through `inbox`,
/// counted in `activity`.
pub(crate) fn listen<A: CoreApp>(
    listen: &RemoteListen,
    token: String,
    inbox: Inbox<A>,
    activity: Arc<BridgeActivity>,
) -> Result<Listener, String> {
    let addr = bind_address(listen)?;
    let listener = TcpListener::bind(addr).map_err(|e| bind_error(addr, &e))?;
    let stop = Arc::new(AtomicBool::new(false));
    let caller = Arc::new(CoreCaller { inbox, next: AtomicU64::new(0), stop: stop.clone(), wait: CALL_TIMEOUT + Duration::from_secs(5) });
    serve(listener, caller, token, activity, stop, CALL_TIMEOUT)
}

/// Serves MCP on `listener` with `caller` doing the calls.
fn serve(
    listener: TcpListener,
    caller: Arc<dyn Caller>,
    token: String,
    activity: Arc<BridgeActivity>,
    stop: Arc<AtomicBool>,
    timeout: Duration,
) -> Result<Listener, String> {
    let addr = listener.local_addr().map_err(|e| format!("couldn’t listen: {e}"))?;
    let token = Arc::new(Mutex::new(token));
    let streams: Arc<Mutex<HashMap<u64, TcpStream>>> = Arc::default();
    let http = Arc::new(Http { token: token.clone(), caller, activity, timeout });
    let thread = {
        let (stop, streams) = (stop.clone(), streams.clone());
        std::thread::Builder::new()
            .name("sunderstone-remote".into())
            .spawn(move || accept(&listener, &stop, &streams, &http))
            .map_err(|e| format!("couldn’t start a thread: {e}"))?
    };
    log::info!("remote access listens at http://{addr}{PATH}");
    Ok(Listener { addr, token, stop, streams, thread: Some(thread) })
}

impl Listener {
    /// Where it listens (the port the system chose, for port 0).
    pub fn addr(&self) -> SocketAddr {
        self.addr
    }

    /// From now on requests need `token`.
    pub fn set_token(&self, token: &str) {
        *self.token.lock() = token.to_string();
    }

    /// Stops listening and ends the connections (calls under way give up).
    /// Twice is harmless.
    pub fn stop(&mut self) {
        if self.stop.swap(true, Ordering::SeqCst) {
            return;
        }
        // Wakes the accepting thread, which then sees `stop` and closes the
        // socket (if it can't be reached, that is left to the process's end).
        let wake = match self.addr.ip() {
            IpAddr::V4(ip) if ip.is_unspecified() => IpAddr::V4(Ipv4Addr::LOCALHOST),
            IpAddr::V6(ip) if ip.is_unspecified() => IpAddr::V6(Ipv6Addr::LOCALHOST),
            ip => ip,
        };
        let woken = TcpStream::connect_timeout(&SocketAddr::new(wake, self.addr.port()), Duration::from_secs(1)).is_ok();
        match self.thread.take() {
            Some(thread) if woken => {
                let _ = thread.join();
            }
            Some(_) => log::warn!("remote access at {} couldn’t be woken to stop", self.addr),
            None => {}
        }
        for (_, stream) in self.streams.lock().drain() {
            let _ = stream.shutdown(Shutdown::Both);
        }
        log::info!("remote access at {} stopped", self.addr);
    }
}

impl Drop for Listener {
    fn drop(&mut self) {
        self.stop();
    }
}

fn accept(listener: &TcpListener, stop: &AtomicBool, streams: &Arc<Mutex<HashMap<u64, TcpStream>>>, http: &Arc<Http>) {
    let mut next = 0u64;
    for stream in listener.incoming() {
        if stop.load(Ordering::SeqCst) {
            return;
        }
        let mut stream = match stream {
            Ok(stream) => stream,
            Err(err) => {
                log::warn!("remote access couldn’t take a connection: {err}");
                // Out of descriptors, say: not a busy loop.
                std::thread::sleep(Duration::from_millis(50));
                continue;
            }
        };
        let _ = stream.set_write_timeout(Some(Duration::from_secs(1)));
        if streams.lock().len() >= MAX_CONNECTIONS {
            let _ = write_response(&mut stream, &Response::error(503, "Sunderstone has too many connections open: try again in a moment"));
            continue;
        }
        let Ok(clone) = stream.try_clone() else { continue };
        next += 1;
        let conn = next;
        streams.lock().insert(conn, clone);
        let (http, streams) = (http.clone(), streams.clone());
        let spawned = std::thread::Builder::new().name("sunderstone-remote-conn".into()).spawn(move || {
            http.connection(stream);
            if let Some(stream) = streams.lock().remove(&conn) {
                let _ = stream.shutdown(Shutdown::Both);
            }
        });
        if let Err(err) = spawned {
            log::warn!("remote access couldn’t serve a connection: {err}");
        }
    }
}

// ----- HTTP ------------------------------------------------------------------------------

/// A request's line and headers.
#[derive(Debug, Default)]
struct Head {
    method: String,
    target: String,
    /// Names in lower case.
    headers: Vec<(String, String)>,
    /// The client wants the connection closed after the answer (or is HTTP/1.0).
    close: bool,
}

impl Head {
    fn header(&self, name: &str) -> Option<&str> {
        self.headers.iter().find(|(n, _)| n == name).map(|(_, v)| v.as_str())
    }

    fn all(&self, name: &str) -> impl Iterator<Item = &str> {
        self.headers.iter().filter(move |(n, _)| n == name).map(|(_, v)| v.as_str())
    }
}

/// An answer.
#[derive(Debug)]
struct Response {
    status: u16,
    headers: Vec<(&'static str, String)>,
    body: Option<Vec<u8>>,
    /// Close the connection after it (an error: what's left of the
    /// request isn't read).
    close: bool,
}

impl Response {
    fn json(status: u16, body: &Value) -> Response {
        Response { status, headers: Vec::new(), body: Some(body.to_string().into_bytes()), close: false }
    }

    /// An error: a JSON-RPC error without an id, and the connection closes.
    fn error(status: u16, message: &str) -> Response {
        let code = if status == 400 { INVALID_REQUEST } else { FAILED };
        let body = json!({ "jsonrpc": "2.0", "id": null, "error": { "code": code, "message": message } });
        Response { close: true, ..Response::json(status, &body) }
    }

    fn with(mut self, name: &'static str, value: &str) -> Response {
        self.headers.push((name, value.to_string()));
        self
    }
}

fn reason(status: u16) -> &'static str {
    match status {
        100 => "Continue",
        200 => "OK",
        202 => "Accepted",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        411 => "Length Required",
        413 => "Content Too Large",
        415 => "Unsupported Media Type",
        431 => "Request Header Fields Too Large",
        501 => "Not Implemented",
        503 => "Service Unavailable",
        505 => "HTTP Version Not Supported",
        _ => "Error",
    }
}

fn write_response(w: &mut impl Write, r: &Response) -> io::Result<()> {
    let mut head = format!("HTTP/1.1 {} {}\r\n", r.status, reason(r.status));
    for (name, value) in &r.headers {
        head.push_str(&format!("{name}: {value}\r\n"));
    }
    if r.body.is_some() {
        head.push_str("Content-Type: application/json\r\n");
    }
    head.push_str(&format!("Content-Length: {}\r\n", r.body.as_ref().map_or(0, Vec::len)));
    head.push_str("Cache-Control: no-store\r\n");
    if r.close {
        head.push_str("Connection: close\r\n");
    }
    head.push_str("\r\n");
    w.write_all(head.as_bytes())?;
    if let Some(body) = &r.body {
        w.write_all(body)?;
    }
    w.flush()
}

/// A line of the head, without its line break, taken from `budget`.
/// `Ok(None)`: the connection ended (or failed, or idled out).
fn read_line(r: &mut impl BufRead, budget: &mut usize) -> Result<Option<String>, u16> {
    let mut line = Vec::new();
    match r.take(*budget as u64 + 1).read_until(b'\n', &mut line) {
        Ok(0) | Err(_) => return Ok(None),
        Ok(_) => {}
    }
    if line.last() != Some(&b'\n') {
        return if line.len() > *budget { Err(431) } else { Ok(None) };
    }
    *budget = budget.saturating_sub(line.len());
    line.pop();
    if line.last() == Some(&b'\r') {
        line.pop();
    }
    String::from_utf8(line).map(Some).map_err(|_| 400)
}

/// The next request's head. `Ok(None)`: the connection ended before one.
fn read_head(r: &mut impl BufRead) -> Result<Option<Head>, u16> {
    let mut budget = MAX_HEAD;
    // Empty lines before a request are allowed (RFC 9112 §2.2).
    let line = loop {
        match read_line(r, &mut budget)? {
            None => return Ok(None),
            Some(line) if line.is_empty() => continue,
            Some(line) => break line,
        }
    };
    let mut parts = line.split(' ');
    let (Some(method), Some(target), Some(version), None) = (parts.next(), parts.next(), parts.next(), parts.next()) else {
        return Err(400);
    };
    if method.is_empty() || !method.bytes().all(|b| b.is_ascii_alphabetic()) || !target.starts_with('/') {
        return Err(400);
    }
    let close = match version {
        "HTTP/1.1" => false,
        "HTTP/1.0" => true,
        v if v.starts_with("HTTP/") => return Err(505),
        _ => return Err(400),
    };
    let mut head = Head { method: method.to_string(), target: target.to_string(), headers: Vec::new(), close };
    loop {
        let Some(line) = read_line(r, &mut budget)? else { return Ok(None) };
        if line.is_empty() {
            break;
        }
        if head.headers.len() >= MAX_HEADERS {
            return Err(431);
        }
        // Folded lines (obsolete) and names with spaces aren't taken.
        let Some((name, value)) = line.split_once(':') else { return Err(400) };
        if name.is_empty() || name.bytes().any(|b| b.is_ascii_whitespace() || b.is_ascii_control()) {
            return Err(400);
        }
        head.headers.push((name.to_ascii_lowercase(), value.trim().to_string()));
    }
    if head.all("connection").any(|v| v.split(',').any(|t| t.trim().eq_ignore_ascii_case("close"))) {
        head.close = true;
    }
    Ok(Some(head))
}

/// How a request's body comes.
enum Body {
    None,
    Length(usize),
    Chunked,
}

fn body_of(head: &Head) -> Result<Body, Response> {
    let lengths: Vec<&str> = head.all("content-length").collect();
    if let Some(coding) = head.header("transfer-encoding") {
        if !lengths.is_empty() {
            return Err(Response::error(400, "a request has a Content-Length or a Transfer-Encoding, not both"));
        }
        return if coding.eq_ignore_ascii_case("chunked") {
            Ok(Body::Chunked)
        } else {
            Err(Response::error(501, &format!("the transfer coding “{coding}” isn’t supported (chunked is)")))
        };
    }
    let Some(first) = lengths.first() else { return Ok(Body::None) };
    let length = first.parse::<usize>().ok().filter(|_| lengths.iter().all(|l| l == first));
    length.map(Body::Length).ok_or_else(|| Response::error(400, "the Content-Length makes no sense"))
}

fn too_large() -> Response {
    Response::error(413, &format!("a request may be at most {} MiB", MAX_BODY >> 20))
}

/// A chunked body, at most `max` bytes (its trailers are skipped).
fn read_chunked(r: &mut impl BufRead, max: usize) -> Result<Vec<u8>, Response> {
    let broken = || Response::error(400, "the chunked body is broken");
    let mut body = Vec::new();
    loop {
        let mut budget = 1024;
        let line = read_line(r, &mut budget).map_err(|_| broken())?.ok_or_else(broken)?;
        let size = line.split(';').next().unwrap_or_default().trim();
        let size = usize::from_str_radix(size, 16).map_err(|_| broken())?;
        if size == 0 {
            let mut budget = MAX_HEAD;
            loop {
                match read_line(r, &mut budget).map_err(|_| broken())? {
                    Some(line) if line.is_empty() => return Ok(body),
                    Some(_) => {}
                    None => return Err(broken()),
                }
            }
        }
        if body.len().saturating_add(size) > max {
            return Err(too_large());
        }
        let start = body.len();
        body.resize(start + size, 0);
        r.read_exact(&mut body[start..]).map_err(|_| broken())?;
        let mut end = [0u8; 2];
        r.read_exact(&mut end).map_err(|_| broken())?;
        if &end != b"\r\n" {
            return Err(broken());
        }
    }
}

/// Closes a connection whose request may not have been read to its end:
/// first the answer's side, then what the client still sends is read
/// (a little, for a moment), so the system doesn't reset the connection
/// and lose the answer on its way.
fn linger(reader: &mut impl Read, writer: &TcpStream) {
    let _ = writer.shutdown(Shutdown::Write);
    let _ = writer.set_read_timeout(Some(Duration::from_millis(500)));
    let _ = io::copy(&mut reader.take(1 << 20), &mut io::sink());
}

/// The HTTP side: what checks requests and hands their messages to MCP.
struct Http {
    token: Arc<Mutex<String>>,
    caller: Arc<dyn Caller>,
    activity: Arc<BridgeActivity>,
    timeout: Duration,
}

impl Http {
    /// Requests on `stream` one after another until it closes.
    fn connection(&self, stream: TcpStream) {
        let _ = stream.set_read_timeout(Some(IDLE));
        let _ = stream.set_write_timeout(Some(WRITE_TIMEOUT));
        let _ = stream.set_nodelay(true);
        let Ok(reader) = stream.try_clone() else { return };
        let mut reader = BufReader::new(reader);
        let mut writer = stream;
        loop {
            let response = match read_head(&mut reader) {
                Ok(None) => return,
                Ok(Some(head)) => {
                    let mut response = self.request(&head, &mut reader, &mut writer);
                    response.close |= head.close;
                    response
                }
                Err(status) => Response::error(status, "the request makes no sense as HTTP"),
            };
            if write_response(&mut writer, &response).is_err() {
                return;
            }
            if response.close {
                return linger(&mut reader, &writer);
            }
        }
    }

    fn authorized(&self, header: Option<&str>) -> bool {
        let Some((scheme, token)) = header.map(str::trim).and_then(|h| h.split_once(' ')) else { return false };
        let want = self.token.lock().clone();
        scheme.eq_ignore_ascii_case("bearer") && !want.is_empty() && same_bytes(token.trim().as_bytes(), want.as_bytes())
    }

    /// One request, its head read.
    fn request(&self, head: &Head, reader: &mut impl BufRead, writer: &mut impl Write) -> Response {
        if head.header("origin").is_some() {
            return Response::error(403, "Sunderstone’s remote access doesn’t take requests from web pages");
        }
        if !self.authorized(head.header("authorization")) {
            return Response::error(401, "remote access needs Sunderstone’s token: Authorization: Bearer <token> (Settings ▸ Agents)")
                .with("WWW-Authenticate", "Bearer realm=\"Sunderstone\"");
        }
        if head.target.split('?').next() != Some(PATH) {
            return Response::error(404, &format!("Sunderstone serves MCP at {PATH} only"));
        }
        if head.method != "POST" {
            return Response::error(405, &format!("{PATH} takes POST only (no event streams)")).with("Allow", "POST");
        }
        if let Some(kind) = head.header("content-type")
            && !kind.split(';').next().is_some_and(|k| k.trim().eq_ignore_ascii_case("application/json"))
        {
            return Response::error(415, "a request is a JSON-RPC message: Content-Type: application/json");
        }
        if let Some(version) = head.header("mcp-protocol-version")
            && !PROTOCOL_VERSIONS.contains(&version)
        {
            return Response::error(400, &format!("Sunderstone doesn’t speak MCP {version} (it does {})", PROTOCOL_VERSIONS.join(", ")));
        }
        let body = match body_of(head) {
            Err(response) => return response,
            Ok(Body::None) => return Response::error(411, "a request needs a Content-Length"),
            Ok(Body::Length(n)) if n > MAX_BODY => return too_large(),
            Ok(body) => body,
        };
        if head.header("expect").is_some_and(|e| e.eq_ignore_ascii_case("100-continue"))
            && writer.write_all(b"HTTP/1.1 100 Continue\r\n\r\n").and_then(|()| writer.flush()).is_err()
        {
            return Response { close: true, ..Response::error(400, "the connection failed") };
        }
        let bytes = match body {
            Body::Length(n) => {
                let mut bytes = vec![0; n];
                if reader.read_exact(&mut bytes).is_err() {
                    return Response::error(400, "the body ended early");
                }
                bytes
            }
            Body::Chunked => match read_chunked(reader, MAX_BODY) {
                Ok(bytes) => bytes,
                Err(response) => return response,
            },
            Body::None => Vec::new(),
        };
        self.activity.begin();
        let response = self.message(&bytes);
        self.activity.done();
        response
    }

    /// A JSON-RPC message: the answer to a request (`200`), else `202`, or
    /// `400` with the error for what isn't a message.
    fn message(&self, bytes: &[u8]) -> Response {
        if bytes.iter().all(u8::is_ascii_whitespace) {
            let body = json!({ "jsonrpc": "2.0", "id": null, "error": { "code": INVALID_REQUEST, "message": "the request has no message" } });
            return Response::json(400, &body);
        }
        let (tx, rx) = mpsc::channel::<Value>();
        let mut server = McpServer::new(self.caller.clone(), move |m| {
            let _ = tx.send(m);
        })
        .with_filter(mcp::remote);
        // A request (a method and an id) is answered; anything else isn't,
        // unless it is wrong (the server says so at once).
        let id = match serde_json::from_slice::<Value>(bytes) {
            Ok(Value::Object(m)) if m.get("method").is_some_and(Value::is_string) => m.get("id").filter(|v| !v.is_null()).cloned(),
            _ => None,
        };
        server.handle_bytes(bytes);
        let Some(id) = id else {
            return match rx.try_recv() {
                Ok(error) => Response::json(400, &error),
                Err(_) => Response { status: 202, headers: Vec::new(), body: None, close: false },
            };
        };
        match rx.recv_timeout(self.timeout) {
            Ok(answer) => Response::json(200, &answer),
            Err(_) => {
                // Gives up the call (its answer, if it comes, goes nowhere).
                server.handle(json!({ "jsonrpc": "2.0", "method": "notifications/cancelled", "params": { "requestId": id, "reason": "timeout" } }));
                let message = format!("Sunderstone didn’t answer within {} s", self.timeout.as_secs());
                Response::json(200, &json!({ "jsonrpc": "2.0", "id": id, "error": { "code": FAILED, "message": message } }))
            }
        }
        // `server` goes without `finish`: nothing of it waits for the user.
    }
}

// ----- calls -------------------------------------------------------------------------------

/// Remote calls to the core: each an `Event::Bridge` request (marked
/// `remote`) on a connection id of its own, answered through the
/// runtime's `bridge_conns` as the socket's are.
struct CoreCaller<A: CoreApp> {
    inbox: Inbox<A>,
    next: AtomicU64,
    /// Remote access stopped: calls give up.
    stop: Arc<AtomicBool>,
    /// The longest a call waits (beyond the HTTP side's timeout, which
    /// cancels it first).
    wait: Duration,
}

/// The core's answer line (`{"id":…,"result":…}` or `{"id":…,"error":…}`).
fn answer_of(line: &str) -> Result<Value, ApiError> {
    let answer: Value = serde_json::from_str(line).map_err(|e| ApiError::new(PARSE_ERROR, format!("Sunderstone’s answer isn’t JSON: {e}")))?;
    if let Some(e) = answer.get("error") {
        let code = e.get("code").and_then(Value::as_i64).unwrap_or(FAILED);
        return Err(ApiError::new(code, e.get("message").and_then(Value::as_str).unwrap_or("it failed")));
    }
    answer.get("result").cloned().ok_or_else(|| ApiError::failed("Sunderstone’s answer has no result"))
}

impl<A: CoreApp> Caller for CoreCaller<A> {
    fn call(&self, op: &str, params: Value, cancel: &Cancel) -> Result<Value, ApiError> {
        let Some(spec) = sunderstone_api::find(op).filter(|o| mcp::remote(o)) else {
            return Err(ApiError::new(METHOD_NOT_FOUND, format!("{op} isn’t offered over remote access")));
        };
        let params = sunderstone_api::check(spec, params)?;
        let conn = CONN_BASE + self.next.fetch_add(1, Ordering::SeqCst);
        let request = BridgeRequest { conn, id: 1, method: spec.name.to_string(), params: Value::Object(params), remote: true };
        let Some(event) = A::bridge_event(BridgeEvent::Request(request)) else {
            return Err(ApiError::new(METHOD_NOT_FOUND, "this app has no bridge"));
        };
        let (tx, rx) = mpsc::channel::<String>();
        // Before the request: the runtime thread knows where its answer goes.
        self.inbox.task(move |rt| {
            rt.bridge_conns.insert(conn, tx);
        });
        let answer = if self.inbox.send(Msg::Event(event)) { self.wait_for(&rx, cancel) } else { Err(ApiError::failed("Sunderstone is quitting")) };
        // Done with the connection: the core forgets what it waits for.
        self.inbox.task(move |rt| {
            rt.bridge_conns.remove(&conn);
        });
        if let Some(event) = A::bridge_event(BridgeEvent::Closed(conn)) {
            self.inbox.send(Msg::Event(event));
        }
        answer
    }
}

impl<A: CoreApp> CoreCaller<A> {
    fn wait_for(&self, rx: &mpsc::Receiver<String>, cancel: &Cancel) -> Result<Value, ApiError> {
        let deadline = Instant::now() + self.wait;
        loop {
            if cancel.is_cancelled() {
                return Err(ApiError::failed("cancelled"));
            }
            if self.stop.load(Ordering::SeqCst) {
                return Err(ApiError::failed("remote access stopped"));
            }
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Err(ApiError::failed(format!("Sunderstone didn’t answer within {} s", self.wait.as_secs())));
            }
            match rx.recv_timeout(left.min(POLL)) {
                Ok(line) => return answer_of(&line),
                Err(mpsc::RecvTimeoutError::Timeout) => {}
                Err(mpsc::RecvTimeoutError::Disconnected) => return Err(ApiError::failed("Sunderstone stopped")),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Answers `app.state` at once, `app.notify` never (until cancelled).
    struct Fake {
        cancelled: Arc<AtomicBool>,
    }

    impl Caller for Fake {
        fn call(&self, op: &str, _params: Value, cancel: &Cancel) -> Result<Value, ApiError> {
            if op == "app.notify" {
                while !cancel.is_cancelled() {
                    std::thread::sleep(Duration::from_millis(5));
                }
                self.cancelled.store(true, Ordering::SeqCst);
            }
            Ok(json!({ "op": op }))
        }
    }

    fn server(timeout: Duration) -> (Listener, Arc<AtomicBool>) {
        let cancelled = Arc::new(AtomicBool::new(false));
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let caller = Arc::new(Fake { cancelled: cancelled.clone() });
        let l = serve(listener, caller, "s3cret-token-of-32-characters-at-least".into(), Arc::default(), Arc::default(), timeout).unwrap();
        (l, cancelled)
    }

    /// Sends `raw` and reads the answer to the end (the server closes).
    fn exchange(l: &Listener, raw: &[u8]) -> String {
        let mut s = TcpStream::connect(l.addr()).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        s.write_all(raw).unwrap();
        let mut out = String::new();
        let _ = s.read_to_string(&mut out);
        out
    }

    const AUTH: &str = "Authorization: Bearer s3cret-token-of-32-characters-at-least\r\n";

    #[test]
    fn chunked_bodies_and_keep_alive() {
        let (l, _) = server(CALL_TIMEOUT);
        let msg = r#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#;
        let (a, b) = msg.split_at(10);
        let raw = format!(
            "POST /mcp HTTP/1.1\r\n{AUTH}Transfer-Encoding: chunked\r\n\r\n{:x}\r\n{a}\r\n{:x};ext=1\r\n{b}\r\n0\r\n\r\n\
POST /mcp HTTP/1.1\r\n{AUTH}Content-Length: {}\r\nConnection: close\r\n\r\n{msg}",
            a.len(),
            b.len(),
            msg.len()
        );
        let out = exchange(&l, raw.as_bytes());
        assert_eq!(out.matches("HTTP/1.1 200 OK").count(), 2, "{out}");
        assert_eq!(out.matches(r#"{"jsonrpc":"2.0","id":1,"result":{}}"#).count(), 2, "{out}");
        assert!(out.ends_with(r#""result":{}}"#), "{out}");
    }

    #[test]
    fn a_call_that_takes_too_long_is_an_error_and_is_cancelled() {
        let (l, cancelled) = server(Duration::from_millis(200));
        let msg = r#"{"jsonrpc":"2.0","id":"n","method":"tools/call","params":{"name":"app_notify","arguments":{"text":"x"}}}"#;
        let raw = format!("POST /mcp HTTP/1.1\r\n{AUTH}Content-Length: {}\r\nConnection: close\r\n\r\n{msg}", msg.len());
        let out = exchange(&l, raw.as_bytes());
        assert!(out.starts_with("HTTP/1.1 200 OK"), "{out}");
        assert!(out.contains(r#""id":"n""#) && out.contains("didn’t answer within 0 s"), "{out}");
        let deadline = Instant::now() + Duration::from_secs(5);
        while !cancelled.load(Ordering::SeqCst) {
            assert!(Instant::now() < deadline, "the call was cancelled");
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    #[test]
    fn heads_that_make_no_sense() {
        let (l, _) = server(CALL_TIMEOUT);
        assert!(exchange(&l, b"NONSENSE\r\n\r\n").starts_with("HTTP/1.1 400 "));
        assert!(exchange(&l, b"POST /mcp HTTP/2.0\r\n\r\n").starts_with("HTTP/1.1 505 "));
        let long = format!("POST /mcp HTTP/1.1\r\nX: {}\r\n\r\n", "a".repeat(MAX_HEAD));
        assert!(exchange(&l, long.as_bytes()).starts_with("HTTP/1.1 431 "));
        let raw = format!("POST /mcp HTTP/1.1\r\n{AUTH}\r\n");
        assert!(exchange(&l, raw.as_bytes()).starts_with("HTTP/1.1 411 "), "no length");
        let raw = format!("POST /mcp HTTP/1.1\r\n{AUTH}Content-Length: 2\r\nContent-Length: 3\r\n\r\n{{}}");
        assert!(exchange(&l, raw.as_bytes()).starts_with("HTTP/1.1 400 "), "two lengths");
        let raw = format!("POST /mcp HTTP/1.1\r\n{AUTH}Content-Type: text/plain\r\nContent-Length: 2\r\n\r\n{{}}");
        assert!(exchange(&l, raw.as_bytes()).starts_with("HTTP/1.1 415 "));
        let raw = format!("POST /mcp HTTP/1.1\r\n{AUTH}MCP-Protocol-Version: 1999-01-01\r\nContent-Length: 2\r\n\r\n{{}}");
        assert!(exchange(&l, raw.as_bytes()).starts_with("HTTP/1.1 400 "));
        let raw = format!("POST /other HTTP/1.1\r\n{AUTH}Content-Length: 2\r\n\r\n{{}}");
        assert!(exchange(&l, raw.as_bytes()).starts_with("HTTP/1.1 404 "));
        let raw = format!("POST /mcp HTTP/1.1\r\n{AUTH}Content-Length: 1\r\nConnection: close\r\n\r\n[");
        let out = exchange(&l, raw.as_bytes());
        assert!(out.starts_with("HTTP/1.1 400 ") && out.contains(&PARSE_ERROR.to_string()), "{out}");
    }

    #[test]
    fn tokens() {
        let tmp = tempfile::tempdir().unwrap();
        assert_eq!(read_token(tmp.path()), None);
        let token = new_token(tmp.path()).unwrap();
        assert_eq!(token.len(), 64);
        assert!(token.bytes().all(|b| b.is_ascii_hexdigit()));
        assert_eq!(read_token(tmp.path()).as_deref(), Some(token.as_str()));
        let path = tmp.path().join(TOKEN_FILE);
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
        let again = new_token(tmp.path()).unwrap();
        assert_ne!(again, token);
        assert_eq!(read_token(tmp.path()).as_deref(), Some(again.as_str()));
        // Too short to be one; a wider mode is narrowed.
        std::fs::write(&path, "short\n").unwrap();
        assert_eq!(read_token(tmp.path()), None);
        std::fs::write(&path, format!("{}\n", "x".repeat(40))).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
        assert_eq!(read_token(tmp.path()), Some("x".repeat(40)));
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
        assert!(same_bytes(b"abc", b"abc") && !same_bytes(b"abc", b"abd") && !same_bytes(b"abc", b"ab"));
    }

    #[test]
    fn addresses() {
        let at = |a: &str| bind_address(&RemoteListen { address: a.into(), port: 7337 });
        assert_eq!(at("127.0.0.1").unwrap().to_string(), "127.0.0.1:7337");
        assert_eq!(at(" localhost ").unwrap().to_string(), "127.0.0.1:7337");
        assert_eq!(at("::1").unwrap().to_string(), "[::1]:7337");
        assert_eq!(at("[fd7a:115c::1]").unwrap().to_string(), "[fd7a:115c::1]:7337");
        assert_eq!(at("0.0.0.0").unwrap().to_string(), "0.0.0.0:7337");
        assert!(at("my-mac.tailnet").unwrap_err().contains("isn’t an IP address"));
    }
}
