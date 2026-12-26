use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{Ipv4Addr, Shutdown, SocketAddr, TcpStream};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const SOCKET_TIMEOUT: Duration = Duration::from_secs(5);
const MAXIMUM_MESSAGE_BYTES: u64 = 256 * 1024 * 1024;
const MAXIMUM_HEADER_BYTES: u64 = 16 * 1024;
const ENDPOINT_PREFIX: &str = "DevTools listening on ws://127.0.0.1:";

const FINAL_FRAGMENT: u8 = 0x80;
const RESERVED_BITS: u8 = 0x70;
const MASKED: u8 = 0x80;
const OPCODE_CONTINUATION: u8 = 0x0;
const OPCODE_TEXT: u8 = 0x1;
const OPCODE_BINARY: u8 = 0x2;
const OPCODE_CLOSE: u8 = 0x8;
const OPCODE_PING: u8 = 0x9;
const OPCODE_PONG: u8 = 0xA;
const MAXIMUM_CONTROL_PAYLOAD_BYTES: u64 = 125;

#[derive(Debug, PartialEq, Eq)]
pub struct Endpoint {
    pub port: u16,
    pub path: String,
}

impl Endpoint {
    pub fn parse(line: &str) -> Option<Self> {
        let (_, address) = line.split_once(ENDPOINT_PREFIX)?;
        let (port, path) = address.trim_end().split_once('/')?;
        if port.is_empty() || !port.bytes().all(|byte| byte.is_ascii_digit()) {
            return None;
        }
        let port: u16 = port.parse().ok()?;
        if port == 0 || !path.bytes().all(|byte| (0x21..=0x7E).contains(&byte)) {
            return None;
        }
        Some(Self {
            port,
            path: format!("/{path}"),
        })
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum Incoming {
    Text(Vec<u8>),
    Ping(Vec<u8>),
    Closed,
}

fn invalid(reason: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, reason)
}

fn read_array<const LENGTH: usize>(source: &mut impl Read) -> io::Result<[u8; LENGTH]> {
    let mut bytes = [0; LENGTH];
    source.read_exact(&mut bytes)?;
    Ok(bytes)
}

pub struct MessageReader<Source> {
    source: Source,
    partial: Option<Vec<u8>>,
}

impl<Source: Read> MessageReader<Source> {
    pub fn new(source: Source) -> Self {
        Self {
            source,
            partial: None,
        }
    }

    pub fn next_message(&mut self) -> io::Result<Incoming> {
        loop {
            let [first, second] = read_array(&mut self.source)?;
            if first & RESERVED_BITS != 0 {
                return Err(invalid("reserved frame bits must not be set"));
            }
            if second & MASKED != 0 {
                return Err(invalid("server frames must not be masked"));
            }
            let opcode = first & 0x0F;
            let is_final = first & FINAL_FRAGMENT != 0;
            if !matches!(
                opcode,
                OPCODE_CONTINUATION
                    | OPCODE_TEXT
                    | OPCODE_BINARY
                    | OPCODE_CLOSE
                    | OPCODE_PING
                    | OPCODE_PONG
            ) {
                return Err(invalid("unknown opcode"));
            }
            let length = match second & 0x7F {
                126 => u64::from(u16::from_be_bytes(read_array(&mut self.source)?)),
                127 => u64::from_be_bytes(read_array(&mut self.source)?),
                short => u64::from(short),
            };
            if matches!(opcode, OPCODE_CLOSE..=OPCODE_PONG)
                && !(is_final && length <= MAXIMUM_CONTROL_PAYLOAD_BYTES)
            {
                return Err(invalid("control frames must be short and unfragmented"));
            }
            match opcode {
                OPCODE_CONTINUATION if self.partial.is_none() => {
                    return Err(invalid("continuation without a message"));
                }
                OPCODE_TEXT | OPCODE_BINARY if self.partial.is_some() => {
                    return Err(invalid("new message inside a fragmented message"));
                }
                _ => {}
            }
            let buffered = self.partial.as_ref().map_or(0, Vec::len) as u64;
            if length.saturating_add(buffered) > MAXIMUM_MESSAGE_BYTES {
                return Err(invalid("message is too large"));
            }
            let mut payload = Vec::new();
            payload
                .try_reserve_exact(length as usize)
                .map_err(|_| io::Error::from(io::ErrorKind::OutOfMemory))?;
            (&mut self.source).take(length).read_to_end(&mut payload)?;
            if payload.len() as u64 != length {
                return Err(io::ErrorKind::UnexpectedEof.into());
            }
            let message = match opcode {
                OPCODE_CLOSE => return Ok(Incoming::Closed),
                OPCODE_PING => return Ok(Incoming::Ping(payload)),
                OPCODE_PONG => continue,
                OPCODE_TEXT | OPCODE_BINARY => payload,
                OPCODE_CONTINUATION => {
                    let mut message = self.partial.take().unwrap_or_default();
                    message
                        .try_reserve(payload.len())
                        .map_err(|_| io::Error::from(io::ErrorKind::OutOfMemory))?;
                    message.append(&mut payload);
                    message
                }
                _ => return Err(invalid("unknown opcode")),
            };
            if is_final {
                return Ok(Incoming::Text(message));
            }
            self.partial = Some(message);
        }
    }
}

pub fn client_frame(opcode: u8, payload: &[u8], mask: [u8; 4]) -> Vec<u8> {
    let mut frame = vec![FINAL_FRAGMENT | opcode];
    match payload.len() {
        short @ 0..=125 => frame.push(MASKED | short as u8),
        medium @ 126..=0xFFFF => {
            frame.push(MASKED | 126);
            frame.extend((medium as u16).to_be_bytes());
        }
        long => {
            frame.push(MASKED | 127);
            frame.extend((long as u64).to_be_bytes());
        }
    }
    frame.extend(mask);
    frame.extend(
        payload
            .iter()
            .zip(mask.iter().cycle())
            .map(|(byte, key)| byte ^ key),
    );
    frame
}

pub struct MessageWriter {
    stream: TcpStream,
    mask_state: u32,
}

impl MessageWriter {
    fn next_mask(&mut self) -> [u8; 4] {
        self.mask_state ^= self.mask_state << 13;
        self.mask_state ^= self.mask_state >> 17;
        self.mask_state ^= self.mask_state << 5;
        self.mask_state.to_be_bytes()
    }

    fn send(&mut self, opcode: u8, payload: &[u8]) -> io::Result<()> {
        let mask = self.next_mask();
        self.stream.write_all(&client_frame(opcode, payload, mask))
    }

    pub fn send_text(&mut self, text: &str) -> io::Result<()> {
        self.send(OPCODE_TEXT, text.as_bytes())
    }

    pub fn send_pong(&mut self, payload: &[u8]) -> io::Result<()> {
        self.send(OPCODE_PONG, payload)
    }

    pub fn disconnector(&self) -> io::Result<Disconnector> {
        self.stream.try_clone().map(Disconnector)
    }
}

pub struct Disconnector(TcpStream);

impl Disconnector {
    pub fn disconnect(&self) {
        let _already_closed = self.0.shutdown(Shutdown::Both);
    }
}

pub type SocketReader = MessageReader<BufReader<TcpStream>>;

pub fn connect(endpoint: &Endpoint) -> io::Result<(MessageWriter, SocketReader)> {
    let address = SocketAddr::from((Ipv4Addr::LOCALHOST, endpoint.port));
    let mut stream = TcpStream::connect_timeout(&address, SOCKET_TIMEOUT)?;
    stream.set_nodelay(true)?;
    stream.set_read_timeout(Some(SOCKET_TIMEOUT))?;
    stream.set_write_timeout(Some(SOCKET_TIMEOUT))?;
    write!(
        stream,
        "GET {} HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: Ym9icy1jaHJvbWUtY2RwIQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
        endpoint.path, endpoint.port
    )?;
    let mut source = BufReader::new(stream.try_clone()?);
    read_upgrade_response(&mut source)?;
    stream.set_read_timeout(None)?;
    let seed = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |elapsed| elapsed.subsec_nanos());
    let writer = MessageWriter {
        stream,
        mask_state: seed | 1,
    };
    Ok((writer, MessageReader::new(source)))
}

fn read_upgrade_response(source: &mut impl BufRead) -> io::Result<()> {
    let mut header = source.take(MAXIMUM_HEADER_BYTES);
    let mut status = String::new();
    header.read_line(&mut status)?;
    if status.split_whitespace().nth(1) != Some("101") {
        return Err(invalid("websocket upgrade was refused"));
    }
    let mut line = String::new();
    while line != "\r\n" {
        line.clear();
        if header.read_line(&mut line)? == 0 {
            return Err(io::ErrorKind::UnexpectedEof.into());
        }
    }
    Ok(())
}
