//! Lets git operations use a SOCKS5 proxy (e.g. one opened by `ssh -D`).
//!
//! libgit2 only speaks to HTTP proxies, so [`SocksBridge`] is a tiny HTTP
//! proxy on a random localhost port that passes every connection on to the
//! SOCKS5 proxy. It only lives as long as one git operation.
//!
//! Host names are resolved by the SOCKS proxy, for `socks5://` as well as
//! `socks5h://`, so names that only resolve on its side work.

use std::io::{self, Read, Write};
use std::net::{IpAddr, Ipv4Addr, Shutdown, SocketAddr, TcpListener, TcpStream, ToSocketAddrs};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(30);
const MAX_HEADER: usize = 64 * 1024;

/// A SOCKS5 proxy address.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SocksProxy {
    host: String,
    port: u16,
    /// User name and password.
    login: Option<(String, String)>,
}

impl SocksProxy {
    /// Parses `socks5://[user:password@]host[:port]` (or `socks5h://`).
    /// `None` for anything else.
    pub fn parse(url: &str) -> Option<Self> {
        let (scheme, rest) = url.trim().split_once("://")?;
        if !is_socks_scheme(scheme) {
            return None;
        }
        let authority = rest.split('/').next()?;
        let (login, address) = match authority.rsplit_once('@') {
            Some((login, address)) => {
                let (user, password) = login.split_once(':').unwrap_or((login, ""));
                (Some((decode(user)?, decode(password)?)), address)
            }
            None => (None, authority),
        };
        let (host, port) = split_host_port(address, 1080)?;
        Some(Self { host, port, login })
    }

    /// Connects to `host:port` through the proxy.
    fn connect(&self, host: &str, port: u16) -> io::Result<TcpStream> {
        let mut stream = self.dial().map_err(|e| {
            io::Error::new(
                e.kind(),
                format!("cannot reach {}:{}: {e}", self.host, self.port),
            )
        })?;
        stream.set_nodelay(true)?;
        stream.set_read_timeout(Some(HANDSHAKE_TIMEOUT))?;
        self.handshake(&mut stream, host, port)?;
        stream.set_read_timeout(None)?;
        Ok(stream)
    }

    fn dial(&self) -> io::Result<TcpStream> {
        let mut error = io::Error::new(io::ErrorKind::NotFound, "unknown host");
        // `localhost` can resolve to ::1 first, while ssh listens on both
        // or only on 127.0.0.1.
        for address in (self.host.as_str(), self.port).to_socket_addrs()? {
            match TcpStream::connect_timeout(&address, CONNECT_TIMEOUT) {
                Ok(stream) => return Ok(stream),
                Err(e) => error = e,
            }
        }
        Err(error)
    }

    /// The SOCKS5 greeting, login (RFC 1929) and connect request (RFC 1928).
    fn handshake(&self, stream: &mut TcpStream, host: &str, port: u16) -> io::Result<()> {
        let methods: &[u8] = match self.login {
            Some(_) => &[5, 2, 0, 2],
            None => &[5, 1, 0],
        };
        stream.write_all(methods)?;
        let mut reply = [0; 2];
        stream
            .read_exact(&mut reply)
            .map_err(|_| io::Error::other("it is not a SOCKS5 proxy"))?;
        match (reply, &self.login) {
            ([5, 0], _) => {}
            ([5, 2], Some((user, password))) => {
                let mut request = vec![1];
                push_short(&mut request, user)?;
                push_short(&mut request, password)?;
                stream.write_all(&request)?;
                stream.read_exact(&mut reply)?;
                if reply[1] != 0 {
                    return Err(io::Error::other("wrong user name or password"));
                }
            }
            ([5, _], None) => {
                return Err(io::Error::other("it needs a user name and password"));
            }
            ([5, _], Some(_)) => {
                return Err(io::Error::other("it supports no known login method"));
            }
            _ => return Err(io::Error::other("it is not a SOCKS5 proxy")),
        }

        let mut request = vec![5, 1, 0];
        match host.parse::<IpAddr>() {
            Ok(IpAddr::V4(ip)) => {
                request.push(1);
                request.extend(ip.octets());
            }
            Ok(IpAddr::V6(ip)) => {
                request.push(4);
                request.extend(ip.octets());
            }
            Err(_) => {
                request.push(3);
                push_short(&mut request, host)?;
            }
        }
        request.extend(port.to_be_bytes());
        stream.write_all(&request)?;

        let mut reply = [0; 4];
        stream.read_exact(&mut reply)?;
        if reply[1] != 0 {
            let reason = match reply[1] {
                1 => "general failure",
                2 => "not allowed by its rules",
                3 => "network unreachable",
                4 => "host unreachable",
                5 => "connection refused",
                6 => "connection timed out",
                _ => "unknown error",
            };
            return Err(io::Error::other(format!(
                "it could not connect to {host}:{port}: {reason}"
            )));
        }
        // The address the proxy connected from, which isn't needed.
        let address_len = match reply[3] {
            1 => 4,
            4 => 16,
            3 => {
                let mut len = [0; 1];
                stream.read_exact(&mut len)?;
                len[0] as usize
            }
            _ => return Err(io::Error::other("it sent an invalid reply")),
        };
        stream.read_exact(&mut vec![0; address_len + 2])
    }
}

/// Whether `scheme` is one that [`SocksProxy::parse`] understands.
pub fn is_socks_scheme(scheme: &str) -> bool {
    scheme.eq_ignore_ascii_case("socks5") || scheme.eq_ignore_ascii_case("socks5h")
}

/// Appends `text` with its length in one byte in front.
fn push_short(buffer: &mut Vec<u8>, text: &str) -> io::Result<()> {
    let len = u8::try_from(text.len())
        .map_err(|_| io::Error::other("host name, user name or password is too long"))?;
    buffer.push(len);
    buffer.extend(text.as_bytes());
    Ok(())
}

/// Undoes percent-encoding, which special characters in a password need.
fn decode(text: &str) -> Option<String> {
    let mut bytes = Vec::with_capacity(text.len());
    let mut rest = text.as_bytes();
    while let [first, tail @ ..] = rest {
        rest = tail;
        if *first == b'%' {
            let hex = std::str::from_utf8(tail.get(..2)?).ok()?;
            bytes.push(u8::from_str_radix(hex, 16).ok()?);
            rest = &tail[2..];
        } else {
            bytes.push(*first);
        }
    }
    String::from_utf8(bytes).ok()
}

/// Splits `host[:port]`, with IPv6 addresses in brackets.
fn split_host_port(address: &str, default_port: u16) -> Option<(String, u16)> {
    let (host, port) = if let Some(rest) = address.strip_prefix('[') {
        let (host, port) = rest.split_once(']')?;
        (host, port.strip_prefix(':'))
    } else {
        match address.split_once(':') {
            Some((host, port)) => (host, Some(port)),
            None => (address, None),
        }
    };
    if host.is_empty() {
        return None;
    }
    let port = match port {
        Some(port) => port.parse().ok()?,
        None => default_port,
    };
    Some((host.to_string(), port))
}

/// An HTTP proxy on localhost in front of a [`SocksProxy`], until dropped.
pub struct SocksBridge {
    address: SocketAddr,
    stopped: Arc<AtomicBool>,
    error: Arc<Mutex<Option<String>>>,
}

impl SocksBridge {
    pub fn start(proxy: SocksProxy) -> io::Result<Self> {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0))?;
        let bridge = Self {
            address: listener.local_addr()?,
            stopped: Arc::default(),
            error: Arc::default(),
        };
        let (stopped, error) = (bridge.stopped.clone(), bridge.error.clone());
        thread::spawn(move || {
            for client in listener.incoming() {
                if stopped.load(Ordering::SeqCst) {
                    return;
                }
                let Ok(client) = client else { continue };
                let (proxy, error) = (proxy.clone(), error.clone());
                thread::spawn(move || {
                    let _ = serve(client, &proxy, &error);
                });
            }
        });
        Ok(bridge)
    }

    /// The address to give to libgit2.
    pub fn url(&self) -> String {
        format!("http://{}", self.address)
    }

    /// Why the last connection failed; libgit2 only sees a "502".
    pub fn error(&self) -> Option<String> {
        self.error.lock().ok()?.clone()
    }
}

impl Drop for SocksBridge {
    fn drop(&mut self) {
        self.stopped.store(true, Ordering::SeqCst);
        // Wakes the listener up, so it notices. Open connections end when
        // libgit2 closes its side.
        let _ = TcpStream::connect_timeout(&self.address, Duration::from_secs(1));
    }
}

/// Handles one connection from libgit2: `CONNECT host:port` for HTTPS
/// remotes, or a request with a full URL for plain HTTP ones. Why the proxy
/// couldn't connect goes into `error`.
fn serve(
    mut client: TcpStream,
    proxy: &SocksProxy,
    error: &Mutex<Option<String>>,
) -> io::Result<()> {
    client.set_nodelay(true)?;
    client.set_read_timeout(Some(HANDSHAKE_TIMEOUT))?;
    let mut head = Vec::new();
    let mut buffer = [0; 4096];
    let head_len = loop {
        if let Some(end) = head.windows(4).position(|w| w == b"\r\n\r\n") {
            break end + 4;
        }
        let read = client.read(&mut buffer)?;
        if read == 0 || head.len() > MAX_HEADER {
            return Ok(());
        }
        head.extend(&buffer[..read]);
    };
    client.set_read_timeout(None)?;

    let line = head.split(|b| *b == b'\r').next().unwrap_or_default();
    let line = String::from_utf8_lossy(line);
    let mut words = line.split(' ');
    let method = words.next().unwrap_or_default();
    let target = words.next().unwrap_or_default();
    let is_connect = method == "CONNECT";
    let address = if is_connect {
        split_host_port(target, 443)
    } else {
        target
            .strip_prefix("http://")
            .and_then(|rest| rest.split('/').next())
            .map(|authority| authority.rsplit('@').next().unwrap_or_default())
            .and_then(|address| split_host_port(address, 80))
    };
    let Some((host, port)) = address else {
        return client.write_all(b"HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n");
    };

    let mut server = match proxy.connect(&host, port) {
        Ok(server) => server,
        Err(e) => {
            // Before answering: libgit2 gives up as soon as it has the reply,
            // and the error is read right after.
            if let Ok(mut error) = error.lock() {
                *error = Some(format!("SOCKS proxy: {e}"));
            }
            return client.write_all(
                b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            );
        }
    };
    if is_connect {
        client.write_all(b"HTTP/1.1 200 Connection established\r\n\r\n")?;
        server.write_all(&head[head_len..])?;
    } else {
        // Servers accept requests with a full URL (RFC 9112, 3.2.2).
        server.write_all(&head)?;
    }

    // From here on it's just bytes; errors are for libgit2 to notice.
    let (Ok(mut from_client), Ok(mut to_server)) = (client.try_clone(), server.try_clone()) else {
        return Ok(());
    };
    thread::spawn(move || {
        let _ = io::copy(&mut from_client, &mut to_server);
        let _ = to_server.shutdown(Shutdown::Both);
    });
    let _ = io::copy(&mut server, &mut client);
    let _ = client.shutdown(Shutdown::Both);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_proxy_addresses() {
        let proxy = SocksProxy::parse("socks5://127.0.0.1:1234").unwrap();
        assert_eq!((proxy.host.as_str(), proxy.port), ("127.0.0.1", 1234));
        assert_eq!(proxy.login, None);

        let proxy = SocksProxy::parse("SOCKS5H://me:p%40ss@host/").unwrap();
        assert_eq!((proxy.host.as_str(), proxy.port), ("host", 1080));
        assert_eq!(proxy.login, Some(("me".to_string(), "p@ss".to_string())));

        assert_eq!(SocksProxy::parse("socks5://[::1]:9").unwrap().host, "::1");
        for bad in [
            "http://host:1080",
            "socks5://",
            "socks5://:1080",
            "socks5://host:port",
            "socks5://a%zz@host",
        ] {
            assert_eq!(SocksProxy::parse(bad), None, "{bad}");
        }
    }

    /// A SOCKS5 proxy for one connection: returns what was asked for.
    fn fake_proxy(login: bool) -> (SocketAddr, thread::JoinHandle<(Vec<u8>, String)>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let handle = thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut head = [0; 2];
            stream.read_exact(&mut head).unwrap();
            stream.read_exact(&mut vec![0; head[1] as usize]).unwrap();
            let mut seen = Vec::new();
            if login {
                stream.write_all(&[5, 2]).unwrap();
                seen = vec![0; 1 + 1 + 2 + 1 + 4]; // 1, "me", "pass"
                stream.read_exact(&mut seen).unwrap();
                stream.write_all(&[1, 0]).unwrap();
            } else {
                stream.write_all(&[5, 0]).unwrap();
            }
            let mut request = [0; 5];
            stream.read_exact(&mut request).unwrap();
            assert_eq!(request[..4], [5, 1, 0, 3]);
            let mut host = vec![0; request[4] as usize + 2];
            stream.read_exact(&mut host).unwrap();
            let port = host.split_off(host.len() - 2);
            stream.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
            // Echo one message.
            let mut data = [0; 4];
            stream.read_exact(&mut data).unwrap();
            stream.write_all(&data).unwrap();
            let port = u16::from_be_bytes([port[0], port[1]]);
            (seen, format!("{}:{port}", String::from_utf8(host).unwrap()))
        });
        (address, handle)
    }

    #[test]
    fn tunnels_through_the_proxy() {
        for login in [false, true] {
            let (address, proxy) = fake_proxy(login);
            let user = if login { "me:pass@" } else { "" };
            let url = format!("socks5://{user}{address}");
            let bridge = SocksBridge::start(SocksProxy::parse(&url).unwrap()).unwrap();

            let mut client = TcpStream::connect(bridge.address).unwrap();
            client
                .write_all(b"CONNECT git.invalid:443 HTTP/1.1\r\n\r\n")
                .unwrap();
            let expected = b"HTTP/1.1 200 Connection established\r\n\r\nping";
            client.write_all(b"ping").unwrap();
            let mut reply = vec![0; expected.len()];
            client.read_exact(&mut reply).unwrap();
            assert_eq!(reply, expected);

            let (seen, target) = proxy.join().unwrap();
            assert_eq!(target, "git.invalid:443");
            if login {
                assert_eq!(seen, b"\x01\x02me\x04pass");
            }
            assert_eq!(bridge.error(), None);
        }
    }
}
