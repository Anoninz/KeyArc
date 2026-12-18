//! KeyArc wire v1. C ABI structs and host byte order never cross the network.

use std::{fmt, io};
use uuid::Uuid;

pub const MAJOR: u16 = 1;
pub const MINOR: u16 = 0;
pub const HEADER_LEN: usize = 16;
pub const MAX_FRAME: usize = 4096;
pub const MIN_ADVERTISED_FRAME: u16 = 256;
pub const MAX_NAME: usize = 64;
pub const HID_KEYBOARD: u16 = 0x07;

pub const PHYSICAL_KEYS: u64 = 1 << 0;
pub const RELATIVE_POINTER: u64 = 1 << 1;
pub const LEASE_V1: u64 = 1 << 2;
pub const CAN_CONTROL: u64 = 1 << 3;
pub const CAN_RECEIVE: u64 = 1 << 4;
pub const NON_DIALER_EPOCH: u64 = 1 << 8;
pub const EDGE_REPORT: u64 = 1 << 9;
pub const SCREEN_INFO: u64 = 1 << 10;
pub const SCREEN_NAME: u64 = 1 << 11;
pub const RECEIVER_LEAVE: u64 = 1 << 12;
// Informational Hello flags, never required or negotiated as features.
pub const HOST_WINDOWS: u64 = 1 << 13;
pub const HOST_MACOS: u64 = 1 << 14;
pub const MOUSE_WHEEL: u64 = 1 << 15;
pub const CLIPBOARD_RESERVED: u64 = 1 << 32;
pub const REQUIRED: u64 = PHYSICAL_KEYS | RELATIVE_POINTER | LEASE_V1;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Hello {
    pub major: u16,
    pub minor: u16,
    pub device_id: Uuid,
    pub nonce: [u8; 16],
    pub caps: u64,
    pub max_frame: u16,
    pub name: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Negotiated {
    pub minor: u16,
    pub shared: u64,
    pub max_frame: u16,
}

impl Hello {
    pub fn platform(&self) -> Option<&'static str> {
        match self.caps & (HOST_WINDOWS | HOST_MACOS) {
            HOST_WINDOWS => Some("windows"),
            HOST_MACOS => Some("macos"),
            _ => None,
        }
    }

    pub fn negotiate(&self, peer: &Self) -> Result<Negotiated, Error> {
        if self.major != MAJOR || peer.major != MAJOR {
            return Err(Error::Version);
        }
        let max_frame = self.max_frame.min(peer.max_frame);
        if !(MIN_ADVERTISED_FRAME..=MAX_FRAME as u16).contains(&max_frame) {
            return Err(Error::Value);
        }
        Ok(Negotiated {
            minor: self.minor.min(peer.minor),
            shared: self.caps
                & peer.caps
                & (REQUIRED
                    | NON_DIALER_EPOCH
                    | EDGE_REPORT
                    | SCREEN_INFO
                    | SCREEN_NAME
                    | RECEIVER_LEAVE
                    | MOUSE_WHEEL),
            max_frame,
        })
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum KeyAction {
    Up = 0,
    Down = 1,
    Repeat = 2,
}

impl TryFrom<u8> for KeyAction {
    type Error = Error;

    fn try_from(value: u8) -> Result<Self, Error> {
        match value {
            0 => Ok(Self::Up),
            1 => Ok(Self::Down),
            2 => Ok(Self::Repeat),
            _ => Err(Error::Value),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum PairResult {
    Allowed = 0,
    Denied = 1,
    TimedOut = 2,
    Busy = 3,
    Storage = 4,
}

impl TryFrom<u8> for PairResult {
    type Error = Error;

    fn try_from(value: u8) -> Result<Self, Error> {
        match value {
            0 => Ok(Self::Allowed),
            1 => Ok(Self::Denied),
            2 => Ok(Self::TimedOut),
            3 => Ok(Self::Busy),
            4 => Ok(Self::Storage),
            _ => Err(Error::Value),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum Reason {
    Normal = 0,
    User = 1,
    Sleep = 2,
    Desktop = 3,
    Permission = 4,
    Display = 5,
    Timeout = 6,
    Io = 7,
    Injection = 8,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Input {
    Key {
        page: u16,
        usage: u16,
        action: KeyAction,
    },
    Button {
        button: u8,
        down: bool,
    },
    Move {
        dx: i32,
        dy: i32,
    },
    Wheel {
        x: i32,
        y: i32,
    },
    /// Confirmed mouse wheel, in the same signed units as Wheel.
    MouseWheel {
        x: i32,
        y: i32,
    },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(try_from = "String", into = "String")]
pub struct ScreenName([u8; MAX_NAME]);

impl TryFrom<String> for ScreenName {
    type Error = &'static str;
    fn try_from(value: String) -> Result<Self, Self::Error> {
        if !valid_name(&value) {
            return Err("invalid display name");
        }
        let mut bytes = [0; MAX_NAME];
        bytes[..value.len()].copy_from_slice(value.as_bytes());
        Ok(Self(bytes))
    }
}

impl From<ScreenName> for String {
    fn from(name: ScreenName) -> Self {
        String::from_utf8_lossy(&name.0)
            .trim_end_matches('\0')
            .into()
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ScreenInfo {
    pub screen_gen: u32,
    pub logical_width: u32,
    pub logical_height: u32,
    pub scale_percent: u16,
    pub physical_width: u32,
    pub physical_height: u32,
    pub display_count: u16,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<ScreenName>,
}

impl ScreenInfo {
    pub fn for_peer(mut self, named: bool) -> Self {
        if !named {
            self.display_name = None;
        }
        self
    }

    pub fn valid(self) -> bool {
        self.screen_gen != 0
            && (1..=256).contains(&self.display_count)
            && (25..=800).contains(&self.scale_percent)
            && [
                self.logical_width,
                self.logical_height,
                self.physical_width,
                self.physical_height,
            ]
            .into_iter()
            .all(|value| (1..=65_536).contains(&value))
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Message {
    Hello(Hello),
    PairRequest(Uuid),
    PairResult {
        id: Uuid,
        result: PairResult,
    },
    ReadyState {
        state: u8,
        reason: u8,
        screen_gen: u32,
    },
    ScreenInfo(ScreenInfo),
    Ping(u64),
    Pong(u64),
    Suspend(u8),
    EpochRequest(u64),
    EpochGrant {
        request_id: u64,
        granted_epoch: u32,
    },
    Enter {
        edge: u8,
        position: u16,
        screen_gen: u32,
    },
    EnterReady(u8),
    Activate,
    ActiveAck,
    Leave(u8),
    ReleaseAll(u8),
    Released(u8),
    EdgeReturn {
        edge: u8,
        position: u16,
    },
    // Sent before ACTIVATE only with negotiated EDGE_REPORT. The receiver
    // samples these intervals against its selected display’s full edge.
    EdgeSetup(Vec<crate::topology::EdgeBand>),
    Input(Input),
    Error(u16),
}

impl Message {
    pub fn lease_scoped(&self) -> bool {
        matches!(
            self,
            Self::Enter { .. }
                | Self::EnterReady(_)
                | Self::Activate
                | Self::ActiveAck
                | Self::Leave(_)
                | Self::ReleaseAll(_)
                | Self::Released(_)
                | Self::EdgeReturn { .. }
                | Self::EdgeSetup(_)
                | Self::Input(_)
        )
    }

    fn put(&self, out: &mut Vec<u8>) -> Result<u8, Error> {
        macro_rules! be {
            ($($n:expr),+ $(,)?) => { $(out.extend_from_slice(&$n.to_be_bytes());)+ };
        }
        Ok(match self {
            Self::Hello(h) => {
                if h.device_id.is_nil()
                    || h.max_frame < MIN_ADVERTISED_FRAME
                    || usize::from(h.max_frame) > MAX_FRAME
                    || !valid_name(&h.name)
                {
                    return Err(Error::Value);
                }
                be!(h.major, h.minor);
                out.extend_from_slice(h.device_id.as_bytes());
                out.extend_from_slice(&h.nonce);
                be!(h.caps, h.max_frame);
                out.push(h.name.len() as u8);
                out.extend_from_slice(h.name.as_bytes());
                0x01
            }
            Self::PairRequest(id) => {
                out.extend_from_slice(id.as_bytes());
                0x02
            }
            Self::PairResult { id, result } => {
                out.extend_from_slice(id.as_bytes());
                out.push(*result as u8);
                0x03
            }
            Self::ReadyState {
                state,
                reason,
                screen_gen,
            } if *state <= 2 => {
                out.extend([*state, *reason]);
                be!(screen_gen);
                0x04
            }
            Self::ScreenInfo(info) if info.valid() => {
                be!(
                    info.screen_gen,
                    info.logical_width,
                    info.logical_height,
                    info.scale_percent,
                    info.physical_width,
                    info.physical_height,
                    info.display_count
                );
                if let Some(name) = info.display_name {
                    let name = String::from(name);
                    out.push(name.len() as u8);
                    out.extend_from_slice(name.as_bytes());
                }
                0x0a
            }
            Self::Ping(n) => {
                be!(n);
                0x05
            }
            Self::Pong(n) => {
                be!(n);
                0x06
            }
            Self::Suspend(reason) => {
                out.push(*reason);
                0x07
            }
            Self::EpochRequest(request_id) => {
                be!(request_id);
                0x08
            }
            Self::EpochGrant {
                request_id,
                granted_epoch,
            } => {
                be!(request_id, granted_epoch);
                0x09
            }
            Self::Enter {
                edge,
                position,
                screen_gen,
            } if *edge <= 4 => {
                out.push(*edge);
                be!(position, screen_gen);
                0x10
            }
            Self::EnterReady(result) if *result <= 4 => {
                out.push(*result);
                0x11
            }
            Self::Activate => 0x12,
            Self::ActiveAck => 0x13,
            Self::Leave(reason) => {
                out.push(*reason);
                0x14
            }
            Self::ReleaseAll(reason) => {
                out.push(*reason);
                0x15
            }
            Self::Released(result) if *result <= 1 => {
                out.push(*result);
                0x16
            }
            Self::EdgeReturn { edge, position } if *edge <= 3 => {
                out.push(*edge);
                be!(position);
                0x17
            }
            Self::EdgeSetup(bands) if valid_edge_bands(bands) => {
                out.push(bands.len() as u8);
                for band in bands {
                    out.push(band.edge);
                    be!(band.span[0], band.span[1]);
                }
                0x18
            }
            Self::Input(Input::Key {
                page,
                usage,
                action,
            }) if *page != 0 && *usage != 0 => {
                be!(page, usage);
                out.push(*action as u8);
                0x20
            }
            Self::Input(Input::Button { button, down }) if (1..=5).contains(button) => {
                out.extend([*button, u8::from(*down)]);
                0x21
            }
            Self::Input(Input::Move { dx, dy }) => {
                be!(dx, dy);
                0x22
            }
            Self::Input(Input::Wheel { x, y }) => {
                be!(x, y);
                0x23
            }
            Self::Input(Input::MouseWheel { x, y }) => {
                be!(x, y);
                0x24
            }
            Self::Error(code) if (1..=4).contains(code) => {
                be!(code);
                0x7f
            }
            _ => return Err(Error::Value),
        })
    }

    fn get(kind: u8, r: &mut Reader<'_>) -> Result<Self, Error> {
        let message = match kind {
            0x01 => {
                let major = r.u16()?;
                let minor = r.u16()?;
                let device_id = r.uuid()?;
                let nonce = r.array()?;
                let caps = r.u64()?;
                let max_frame = r.u16()?;
                let len = usize::from(r.u8()?);
                let name = std::str::from_utf8(r.take(len)?).map_err(|_| Error::Value)?;
                if !valid_name(name)
                    || !(MIN_ADVERTISED_FRAME..=MAX_FRAME as u16).contains(&max_frame)
                {
                    return Err(Error::Value);
                }
                Self::Hello(Hello {
                    major,
                    minor,
                    device_id,
                    nonce,
                    caps,
                    max_frame,
                    name: name.into(),
                })
            }
            0x02 => Self::PairRequest(r.uuid()?),
            0x03 => Self::PairResult {
                id: r.uuid()?,
                result: r.u8()?.try_into()?,
            },
            0x04 => Self::ReadyState {
                state: r.u8_max(2)?,
                reason: r.u8()?,
                screen_gen: r.u32()?,
            },
            0x05 => Self::Ping(r.u64()?),
            0x06 => Self::Pong(r.u64()?),
            0x07 => Self::Suspend(r.u8()?),
            0x08 => Self::EpochRequest(r.u64()?),
            0x09 => Self::EpochGrant {
                request_id: r.u64()?,
                granted_epoch: r.u32()?,
            },
            0x0a => {
                let info = ScreenInfo {
                    screen_gen: r.u32()?,
                    logical_width: r.u32()?,
                    logical_height: r.u32()?,
                    scale_percent: r.u16()?,
                    physical_width: r.u32()?,
                    physical_height: r.u32()?,
                    display_count: r.u16()?,
                    display_name: if r.0.is_empty() {
                        None
                    } else {
                        let len = r.u8_max(MAX_NAME as u8)?;
                        let name =
                            std::str::from_utf8(r.take(len as usize)?).map_err(|_| Error::Value)?;
                        Some(name.to_owned().try_into().map_err(|_| Error::Value)?)
                    },
                };
                if !info.valid() {
                    return Err(Error::Value);
                }
                Self::ScreenInfo(info)
            }
            0x10 => Self::Enter {
                edge: r.u8_max(4)?,
                position: r.u16()?,
                screen_gen: r.u32()?,
            },
            0x11 => Self::EnterReady(r.u8_max(4)?),
            0x12 => Self::Activate,
            0x13 => Self::ActiveAck,
            0x14 => Self::Leave(r.u8()?),
            0x15 => Self::ReleaseAll(r.u8()?),
            0x16 => Self::Released(r.u8_max(1)?),
            0x17 => Self::EdgeReturn {
                edge: r.u8_max(3)?,
                position: r.u16()?,
            },
            0x18 => {
                let count = usize::from(r.u8_max(crate::topology::MAX_LINKS as u8)?);
                let mut bands = Vec::with_capacity(count);
                for _ in 0..count {
                    bands.push(crate::topology::EdgeBand {
                        edge: r.u8_max(3)?,
                        span: [r.u16()?, r.u16()?],
                    });
                }
                if !valid_edge_bands(&bands) {
                    return Err(Error::Value);
                }
                Self::EdgeSetup(bands)
            }
            0x20 => {
                let page = r.u16()?;
                let usage = r.u16()?;
                if page == 0 || usage == 0 {
                    return Err(Error::Value);
                }
                Self::Input(Input::Key {
                    page,
                    usage,
                    action: r.u8()?.try_into()?,
                })
            }
            0x21 => {
                let button = r.u8_max(5)?;
                if button == 0 {
                    return Err(Error::Value);
                }
                Self::Input(Input::Button {
                    button,
                    down: r.u8_max(1)? == 1,
                })
            }
            0x22 => Self::Input(Input::Move {
                dx: r.i32()?,
                dy: r.i32()?,
            }),
            0x23 => Self::Input(Input::Wheel {
                x: r.i32()?,
                y: r.i32()?,
            }),
            0x24 => Self::Input(Input::MouseWheel {
                x: r.i32()?,
                y: r.i32()?,
            }),
            0x7f => {
                let code = r.u16()?;
                if !(1..=4).contains(&code) {
                    return Err(Error::Value);
                }
                Self::Error(code)
            }
            _ => return Err(Error::MessageType),
        };
        Ok(message)
    }
}

fn valid_edge_bands(bands: &[crate::topology::EdgeBand]) -> bool {
    !bands.is_empty()
        && bands.len() <= crate::topology::MAX_LINKS
        && bands.iter().enumerate().all(|(index, band)| {
            band.edge < 4
                && band.span[0] < band.span[1]
                && bands[..index].iter().all(|other| {
                    other.edge != band.edge
                        || other.span[1] < band.span[0]
                        || band.span[1] < other.span[0]
                })
        })
}

pub(crate) fn valid_name(name: &str) -> bool {
    !name.trim().is_empty() && name.len() <= MAX_NAME && !name.chars().any(char::is_control)
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Frame {
    pub seq: u64,
    pub epoch: u32,
    pub message: Message,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    Length,
    Truncated,
    Reserved,
    MessageType,
    Value,
    Sequence,
    Epoch,
    Version,
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{self:?}")
    }
}

impl std::error::Error for Error {}

impl Frame {
    pub fn encode(&self) -> Result<Vec<u8>, Error> {
        self.check_header()?;
        if matches!(&self.message, Message::PairRequest(id) | Message::PairResult { id, .. } if id.is_nil())
        {
            return Err(Error::Value);
        }
        let mut output = Vec::with_capacity(128);
        output.extend_from_slice(&[0; 8]);
        output.extend_from_slice(&self.seq.to_be_bytes());
        output.extend_from_slice(&self.epoch.to_be_bytes());
        output[4] = self.message.put(&mut output)?;
        let len = output.len() - 4;
        output[..4].copy_from_slice(&(len as u32).to_be_bytes());
        Ok(output)
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, Error> {
        let mut reader = Reader(bytes);
        let len = frame_len(reader.u32()?)?;
        if reader.0.len() != len {
            return Err(if reader.0.len() < len {
                Error::Truncated
            } else {
                Error::Length
            });
        }
        let kind = reader.u8()?;
        if reader.u8()? != 0 || reader.u16()? != 0 {
            return Err(Error::Reserved);
        }
        let seq = reader.u64()?;
        let epoch = reader.u32()?;
        let message = Message::get(kind, &mut reader)?;
        if !reader.0.is_empty() {
            return Err(Error::Length);
        }
        let frame = Self {
            seq,
            epoch,
            message,
        };
        frame.check_header()?;
        Ok(frame)
    }

    fn check_header(&self) -> Result<(), Error> {
        if self.seq == 0 || self.seq == u64::MAX {
            return Err(Error::Sequence);
        }
        if self.message.lease_scoped() != (self.epoch != 0) {
            return Err(Error::Epoch);
        }
        Ok(())
    }
}

fn frame_len(len: u32) -> Result<usize, Error> {
    let len = usize::try_from(len).map_err(|_| Error::Length)?;
    if (HEADER_LEN..=MAX_FRAME).contains(&len) {
        Ok(len)
    } else {
        Err(Error::Length)
    }
}

struct Reader<'a>(&'a [u8]);

impl<'a> Reader<'a> {
    fn take(&mut self, len: usize) -> Result<&'a [u8], Error> {
        let (head, tail) = self.0.split_at_checked(len).ok_or(Error::Truncated)?;
        self.0 = tail;
        Ok(head)
    }
    fn array<const N: usize>(&mut self) -> Result<[u8; N], Error> {
        self.take(N)?.try_into().map_err(|_| Error::Truncated)
    }
    fn u8(&mut self) -> Result<u8, Error> {
        Ok(u8::from_be_bytes(self.array()?))
    }
    fn u8_max(&mut self, max: u8) -> Result<u8, Error> {
        let value = self.u8()?;
        if value <= max {
            Ok(value)
        } else {
            Err(Error::Value)
        }
    }
    fn u16(&mut self) -> Result<u16, Error> {
        Ok(u16::from_be_bytes(self.array()?))
    }
    fn u32(&mut self) -> Result<u32, Error> {
        Ok(u32::from_be_bytes(self.array()?))
    }
    fn u64(&mut self) -> Result<u64, Error> {
        Ok(u64::from_be_bytes(self.array()?))
    }
    fn i32(&mut self) -> Result<i32, Error> {
        Ok(i32::from_be_bytes(self.array()?))
    }
    fn uuid(&mut self) -> Result<Uuid, Error> {
        let id = Uuid::from_bytes(self.array()?);
        if id.is_nil() {
            Err(Error::Value)
        } else {
            Ok(id)
        }
    }
}

/// Bounded incremental decoder. The connection imposes the partial-frame deadline.
pub(crate) struct FrameReader {
    bytes: [u8; MAX_FRAME + 4],
    filled: usize,
    wanted: usize,
}

impl Default for FrameReader {
    fn default() -> Self {
        Self {
            bytes: [0; MAX_FRAME + 4],
            filled: 0,
            wanted: 4,
        }
    }
}

impl FrameReader {
    pub fn partial(&self) -> bool {
        self.filled != 0
    }

    pub fn read(&mut self, source: &mut impl io::Read, max: u16) -> io::Result<Option<Frame>> {
        loop {
            match source.read(&mut self.bytes[self.filled..self.wanted]) {
                Ok(0) => return Err(io::ErrorKind::UnexpectedEof.into()),
                Ok(n) => self.filled += n,
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => return Ok(None),
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(e),
            }
            if self.filled != self.wanted {
                continue;
            }
            if self.wanted == 4 {
                let len = frame_len(u32::from_be_bytes(
                    self.bytes[..4].try_into().map_err(bad_frame)?,
                ))
                .map_err(bad_frame)?;
                if len > usize::from(max) {
                    return Err(bad_frame(Error::Length));
                }
                self.wanted += len;
                continue;
            }
            let frame = Frame::decode(&self.bytes[..self.wanted]).map_err(bad_frame)?;
            self.filled = 0;
            self.wanted = 4;
            return Ok(Some(frame));
        }
    }
}

fn bad_frame(error: impl fmt::Debug) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, format!("{error:?}"))
}

#[derive(Default)]
pub struct Sequence(u64);

impl Sequence {
    pub fn accept(&mut self, seq: u64) -> Result<(), Error> {
        if seq == u64::MAX || self.0.checked_add(1) != Some(seq) {
            return Err(Error::Sequence);
        }
        self.0 = seq;
        Ok(())
    }

    pub fn next_frame(&mut self, epoch: u32, message: Message) -> Result<Vec<u8>, Error> {
        let seq = self.0.checked_add(1).ok_or(Error::Sequence)?;
        let bytes = Frame {
            seq,
            epoch,
            message,
        }
        .encode()?;
        self.0 = seq;
        Ok(bytes)
    }
}
