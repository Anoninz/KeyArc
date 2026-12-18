//! Fixed-layout C interface. See keyarc_core.h for ownership and threading rules.

use crate::{
    config::{self, Config},
    discovery::Endpoint,
    identity::{Identity, TrustStore},
    input::CAPTURE_LIMIT,
    session::{Command, Engine, Event, Outcome, PlatformAction, PlatformResult, Ticket},
    wire::{HID_KEYBOARD, Input, KeyAction},
};
use crossbeam_queue::ArrayQueue;
use serde::Deserialize;
use std::{
    cell::UnsafeCell,
    io,
    path::PathBuf,
    ptr, slice,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering},
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};
use uuid::Uuid;

const OK: i32 = 0;
const EMPTY: i32 = 1;
const STALE: i32 = 2;
const FULL: i32 = 3;
const STOPPED: i32 = 4;
const SMALL: i32 = 5;
const INVALID: i32 = -1;
const STORAGE: i32 = -2;
const PLATFORM: i32 = -3;
const MAX_COMMAND: usize = 64 * 1024;

#[derive(Clone, Copy, Debug, Default)]
#[repr(C)]
pub struct KvmInput {
    pub generation: u64,
    pub epoch: u32,
    pub tag: u16,
    pub flags: u16,
    pub a: i32,
    pub b: i32,
}

#[derive(Clone, Copy, Debug, Default)]
#[repr(C)]
pub struct KvmPlatformResult {
    pub generation: u64,
    pub action_id: u64,
    pub epoch: u32,
    pub screen_gen: u32,
    pub flags: u16,
    pub tag: u16,
    pub reserved: u32,
}

#[derive(Clone, Copy, Debug, Default)]
#[repr(C)]
pub struct KvmAction {
    pub generation: u64,
    pub action_id: u64,
    pub request_id: u64,
    pub epoch: u32,
    pub tag: u16,
    pub flags: u16,
    pub a: i32,
    pub b: i32,
    pub c: i32,
    pub reserved: u32,
}

const _: () = {
    assert!(size_of::<KvmInput>() == 24 && align_of::<KvmInput>() == 8);
    assert!(size_of::<KvmPlatformResult>() == 32 && align_of::<KvmPlatformResult>() == 8);
    assert!(size_of::<KvmAction>() == 48 && align_of::<KvmAction>() == 8);
    assert!(std::mem::offset_of!(KvmInput, a) == 16);
    assert!(std::mem::offset_of!(KvmPlatformResult, flags) == 24);
    assert!(std::mem::offset_of!(KvmAction, tag) == 28);
};

impl KvmInput {
    fn decode(&self) -> Option<Input> {
        match self.tag {
            1 => {
                let page = u16::try_from(self.a).ok()?;
                let usage = u16::try_from(self.b).ok()?;
                let action = KeyAction::try_from(u8::try_from(self.flags).ok()?).ok()?;
                (page == HID_KEYBOARD && usage != 0).then_some(Input::Key {
                    page,
                    usage,
                    action,
                })
            }
            2 if (1..=5).contains(&self.a) && self.b == 0 && self.flags <= 1 => {
                Some(Input::Button {
                    button: self.a as u8,
                    down: self.flags == 1,
                })
            }
            3 if self.flags == 0 => Some(Input::Move {
                dx: self.a,
                dy: self.b,
            }),
            4 if self.flags == 0 => Some(Input::Wheel {
                x: self.a,
                y: self.b,
            }),
            4 if self.flags == 1 => Some(Input::MouseWheel {
                x: self.a,
                y: self.b,
            }),
            _ => None,
        }
    }
}

struct Envelope {
    capture_deadline: Option<Instant>,
    action: KvmAction,
    bytes: Vec<u8>,
}

impl Envelope {
    fn json(action: KvmAction, value: &impl serde::Serialize) -> Self {
        Self {
            action,
            capture_deadline: None,
            bytes: serde_json::to_vec(value).unwrap_or_default(),
        }
    }
}

#[derive(Deserialize)]
#[serde(untagged)]
enum CreateOptions {
    Hosted(Box<HostedOptions>),
    Standalone(Config),
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct HostedOptions {
    #[serde(default)]
    config: Config,
    config_path: Option<PathBuf>,
    trust_path: PathBuf,
    certificate_der: Vec<u8>,
    private_key_pkcs8: Vec<u8>,
    bind_address: Option<std::net::SocketAddr>,
    default_device_name: Option<String>,
}

#[derive(Clone, Deserialize)]
#[serde(tag = "cmd", rename_all = "snake_case", deny_unknown_fields)]
enum Request {
    Connect {
        peer: Uuid,
        endpoint: Option<String>,
    },
    Pair {
        endpoint: String,
        expected: Option<Uuid>,
    },
    Approve {
        id: Uuid,
        allow: bool,
    },
    SetDeviceEnabled {
        peer: Uuid,
        enabled: bool,
    },
    Forget {
        peer: Uuid,
    },
    Switch {
        target: Uuid,
        edge: u8,
        position: u16,
    },
    Return,
    Cancel {
        request: u64,
    },
    Enable,
    Disable,
    Status,
    Devices,
    Settings,
    SaveSettings {
        revision: u64,
        patch: crate::config::SettingsPatch,
    },
    SaveLayout {
        config_revision: u64,
        topology: crate::topology::Topology,
    },
    PlatformDisplays {
        ids: Vec<String>,
        primary: Option<String>,
    },
    Suspend,
    Resume,
    NetworkChanged,
    PlatformScreen {
        info: crate::wire::ScreenInfo,
    },
    PlatformEdge {
        generation: u64,
        epoch: u32,
        edge: u8,
        position: u16,
    },
}

impl Request {
    fn into_command(self, port: u16) -> io::Result<Command> {
        Ok(match self {
            Self::Connect { peer, endpoint } => Command::Connect {
                peer,
                endpoint: endpoint
                    .map(|endpoint| Endpoint::parse(&endpoint, port))
                    .transpose()?,
            },
            Self::Pair { endpoint, expected } => Command::Pair {
                endpoint: Endpoint::parse(&endpoint, port)?,
                expected,
            },
            Self::Approve { id, allow } => Command::Approve { id, allow },
            Self::SetDeviceEnabled { peer, enabled } => Command::SetDeviceEnabled { peer, enabled },
            Self::Forget { peer } => Command::Forget(peer),
            Self::SaveSettings { revision, patch } => Command::SaveSettings { revision, patch },
            Self::Switch {
                target,
                edge,
                position,
            } => Command::Switch {
                target,
                edge,
                position,
            },
            Self::Return => Command::Return,
            Self::Cancel { request } => Command::Cancel(request),
            Self::Enable => Command::SetEnabled(true),
            Self::Disable => Command::SetEnabled(false),
            Self::SaveLayout {
                config_revision,
                topology,
            } => Command::SaveLayout {
                config_revision,
                topology,
            },
            Self::Suspend => Command::Suspend,
            Self::Resume => Command::Resume,
            Self::NetworkChanged => Command::NetworkChanged,
            Self::Status
            | Self::Devices
            | Self::Settings
            | Self::PlatformDisplays { .. }
            | Self::PlatformScreen { .. }
            | Self::PlatformEdge { .. } => {
                return Err(config::invalid("snapshot is not a session command"));
            }
        })
    }
}

// Extra slot distinguishes full from empty. Unlike the control mailbox, the
// event-tap producer cannot wait for a preempted consumer to free its slot.
struct CaptureRing {
    slots: Box<[UnsafeCell<KvmInput>; CAPTURE_LIMIT + 1]>,
    head: AtomicUsize,
    tail: AtomicUsize,
    pushing: AtomicBool,
}

// SAFETY: the producer publishes a slot before moving tail, and the sole
// coordinator consumer moves head only after reading. A second producer
// fails immediately before it can touch either a slot or tail.
unsafe impl Sync for CaptureRing {}

impl CaptureRing {
    fn new() -> Self {
        Self {
            slots: Box::new(std::array::from_fn(
                |_| UnsafeCell::new(KvmInput::default()),
            )),
            head: AtomicUsize::new(0),
            tail: AtomicUsize::new(0),
            pushing: AtomicBool::new(false),
        }
    }

    fn push(&self, value: KvmInput) -> bool {
        if self
            .pushing
            .compare_exchange(false, true, Ordering::Acquire, Ordering::Relaxed)
            .is_err()
        {
            return false;
        }
        let tail = self.tail.load(Ordering::Relaxed);
        let next = (tail + 1) % self.slots.len();
        let available = next != self.head.load(Ordering::Acquire);
        if available {
            // SAFETY: the consumer cannot read tail before its release store.
            unsafe {
                self.slots[tail].get().write(value);
            }
            self.tail.store(next, Ordering::Release);
        }
        self.pushing.store(false, Ordering::Release);
        available
    }

    fn pop(&self) -> Option<KvmInput> {
        let head = self.head.load(Ordering::Relaxed);
        if head == self.tail.load(Ordering::Acquire) {
            return None;
        }
        // SAFETY: tail has published this slot, and a producer cannot overwrite
        // it until this consumer advances head.
        let value = unsafe { self.slots[head].get().read() };
        self.head
            .store((head + 1) % self.slots.len(), Ordering::Release);
        Some(value)
    }
}

struct Shared {
    capture: CaptureRing,
    commands: ArrayQueue<(u64, Request, u64)>,
    results: ArrayQueue<KvmPlatformResult>,
    actions: ArrayQueue<Envelope>,
    urgent_actions: ArrayQueue<Envelope>,
    cached: Mutex<Option<Envelope>>,
    running: AtomicBool,
    stopping: AtomicBool,
    capture_lost: AtomicBool,
    emergency: AtomicU64,
    switch_generation: AtomicU64,
    capture_generation: AtomicU64,
    platform_generation: AtomicU64,
    receiving: AtomicU64,
    observed_receiving: AtomicU64,
    local_yield: AtomicU64,
}

impl Shared {
    fn new() -> Self {
        Self {
            capture: CaptureRing::new(),
            commands: ArrayQueue::new(32),
            results: ArrayQueue::new(512),
            actions: ArrayQueue::new(256),
            urgent_actions: ArrayQueue::new(32),
            cached: Mutex::new(None),
            running: AtomicBool::new(false),
            stopping: AtomicBool::new(false),
            capture_lost: AtomicBool::new(false),
            emergency: AtomicU64::new(0),
            switch_generation: AtomicU64::new(0),
            capture_generation: AtomicU64::new(0),
            platform_generation: AtomicU64::new(0),
            receiving: AtomicU64::new(0),
            observed_receiving: AtomicU64::new(0),
            local_yield: AtomicU64::new(0),
        }
    }

    /// The previous worker has joined and submissions are still disabled.
    fn reset_for_start(&self) -> bool {
        let Ok(mut cached) = self.cached.lock() else {
            return false;
        };
        *cached = None;
        while self.actions.pop().is_some() {}
        while self.urgent_actions.pop().is_some() {}
        while self.results.pop().is_some() {}
        while self.commands.pop().is_some() {}
        while self.capture.pop().is_some() {}
        self.receiving.store(0, Ordering::Release);
        self.observed_receiving.store(0, Ordering::Release);
        self.local_yield.store(0, Ordering::Release);
        self.emergency.store(0, Ordering::Release);
        self.capture_lost.store(false, Ordering::Release);
        self.capture_generation.store(0, Ordering::Release);
        self.platform_generation.store(0, Ordering::Release);
        true
    }

    fn action_is_live(&self, action: &KvmAction) -> bool {
        if action.tag == 4 && action.generation == self.local_yield.load(Ordering::Acquire) {
            return false;
        }
        !matches!(action.tag, 1 | 2 | 4 | 6)
            || self.platform_generation.load(Ordering::Acquire) == action.generation
    }
}

/// Opaque Rust-owned session handle. The C declaration exposes no layout.
pub struct Handle {
    shared: Arc<Shared>,
    worker: Mutex<Option<JoinHandle<bool>>>,
    options: HostedOptions,
    identity: Arc<Identity>,
    unreleased: AtomicBool,
    _scratch: Option<tempfile::TempDir>,
}

impl Handle {
    fn new(options: CreateOptions) -> io::Result<Self> {
        let (identity, options, scratch) = match options {
            CreateOptions::Hosted(options) => {
                let mut options = *options;
                let identity = Identity::from_der(
                    std::mem::take(&mut options.certificate_der),
                    std::mem::take(&mut options.private_key_pkcs8),
                )?;
                (identity, options, None)
            }
            CreateOptions::Standalone(config) => {
                let scratch = tempfile::tempdir()?;
                let options = HostedOptions {
                    config,
                    trust_path: scratch.path().join("trust.json"),
                    config_path: None,
                    certificate_der: Vec::new(),
                    private_key_pkcs8: Vec::new(),
                    bind_address: None,
                    default_device_name: None,
                };
                (Identity::generate()?, options, Some(scratch))
            }
        };
        options.config.validate()?;
        Ok(Self {
            shared: Arc::new(Shared::new()),
            worker: Mutex::new(None),
            options,
            identity: Arc::new(identity),
            unreleased: AtomicBool::new(false),
            _scratch: scratch,
        })
    }

    fn start(&self) -> i32 {
        let Ok(mut worker) = self.worker.lock() else {
            return PLATFORM;
        };
        if worker.is_some() {
            return OK;
        }
        if self.unreleased.load(Ordering::Acquire) {
            return PLATFORM;
        }
        let mut config = self.options.config.clone();
        if let Some(path) = &self.options.config_path {
            match Config::load_for_host(
                path,
                TrustStore::new(self.options.trust_path.clone()).only_outbound_peer(),
                self.options.default_device_name.as_deref(),
            ) {
                Ok(loaded) => config = loaded,
                Err(error) if error.kind() == io::ErrorKind::NotFound => {
                    if let Some(name) = self.options.default_device_name.as_deref() {
                        config.initialize_device_name(Some(name), false);
                        if config.save(path).is_err() {
                            return STORAGE;
                        }
                    }
                }
                Err(_) => return STORAGE,
            }
        }
        let port = config.listen_port;
        let Ok(engine) = Engine::new(
            config,
            Arc::clone(&self.identity),
            TrustStore::new(self.options.trust_path.clone()),
            self.options.config_path.clone(),
            self.options.bind_address,
        ) else {
            return STORAGE;
        };
        if !self.shared.reset_for_start() {
            return PLATFORM;
        }
        self.shared.stopping.store(false, Ordering::Release);
        self.shared.running.store(true, Ordering::Release);
        let shared = Arc::clone(&self.shared);
        match thread::Builder::new()
            .name("keyarc-session".into())
            .spawn(move || run(engine, shared, port))
        {
            Ok(thread) => {
                *worker = Some(thread);
                OK
            }
            Err(_) => {
                self.shared.running.store(false, Ordering::Release);
                PLATFORM
            }
        }
    }

    fn stop(&self) -> i32 {
        let Ok(mut worker) = self.worker.lock() else {
            return PLATFORM;
        };
        if let Some(thread) = worker.take() {
            self.shared.capture_generation.store(0, Ordering::Release);
            self.shared.stopping.store(true, Ordering::Release);
            thread.thread().unpark();
            if thread.join().ok() != Some(true) {
                self.unreleased.store(true, Ordering::Release);
            }
        }
        if self.unreleased.load(Ordering::Acquire) {
            PLATFORM
        } else {
            OK
        }
    }
}

fn run(mut engine: Engine, shared: Arc<Shared>, port: u16) -> bool {
    let mut shutdown_deadline = None;
    let mut last_yield = 0;
    let clear = loop {
        let now = Instant::now();
        if shared.stopping.load(Ordering::Acquire) && shutdown_deadline.is_none() {
            engine.shut_down(now);
            shutdown_deadline = Some(now + Duration::from_millis(750));
        }
        let emergency = shared.emergency.swap(0, Ordering::AcqRel);
        if emergency != 0 {
            engine.command(emergency, Command::Return, now);
        }
        let yielded = shared.local_yield.load(Ordering::Acquire);
        if yielded != last_yield {
            last_yield = yielded;
            engine.local_yield(yielded, now);
        }
        if shared.capture_lost.swap(false, Ordering::AcqRel) {
            engine.fail_input(now);
        }
        for _ in 0..64 {
            let Some(result) = shared.results.pop() else {
                break;
            };
            if result.tag == 1 {
                engine.platform_changed(
                    result.flags & 1 != 0,
                    result.flags & 2 != 0,
                    result.screen_gen,
                    now,
                );
            } else {
                engine.platform_result(
                    PlatformResult {
                        ticket: Ticket {
                            generation: result.generation,
                            action_id: result.action_id,
                            epoch: result.epoch,
                        },
                        ok: result.flags & 1 != 0,
                    },
                    now,
                );
            }
        }
        for _ in 0..8 {
            let Some((id, request, generation)) = shared.commands.pop() else {
                break;
            };
            if shutdown_deadline.is_some()
                || (matches!(request, Request::Switch { .. })
                    && generation != shared.switch_generation.load(Ordering::Acquire))
            {
                engine.complete(id, Outcome::Cancelled);
            } else {
                execute(&mut engine, &shared.actions, id, request, port, now);
            }
        }
        for _ in 0..512 {
            let Some(record) = shared.capture.pop() else {
                break;
            };
            if shutdown_deadline.is_none()
                && let Some(event) = record.decode()
            {
                engine.accept_input(record.generation, record.epoch, event, now);
            }
        }
        engine.tick(now);
        shared
            .receiving
            .store(engine.receiving_generation(), Ordering::Release);
        shared
            .capture_generation
            .store(engine.capture_generation(), Ordering::Release);
        shared
            .platform_generation
            .store(engine.input_generation(), Ordering::Release);
        for _ in 0..64 {
            let Some(event) = engine.pop_event() else {
                break;
            };
            let mut envelope = pack(&event);
            if envelope.action.tag == 2
                && let Event::Platform { ticket, .. } = &event
            {
                envelope.capture_deadline = engine.capture_deadline(*ticket);
            }
            let urgent = matches!(envelope.action.tag, 3 | 5);
            let queue = if urgent {
                &shared.urgent_actions
            } else {
                &shared.actions
            };
            if queue.push(envelope).is_err() {
                engine.push_front_event(event);
                break;
            }
        }
        if let Some(deadline) = shutdown_deadline
            && (!engine.release_pending() || now >= deadline)
        {
            break !engine.release_pending();
        }
        thread::park_timeout(Duration::from_millis(2));
    };
    shared.capture_generation.store(0, Ordering::Release);
    shared.platform_generation.store(0, Ordering::Release);
    shared.receiving.store(0, Ordering::Release);
    shared.running.store(false, Ordering::Release);
    clear
}

fn execute(
    engine: &mut Engine,
    output: &ArrayQueue<Envelope>,
    id: u64,
    request: Request,
    port: u16,
    now: Instant,
) {
    match request {
        Request::PlatformScreen { info } => engine.screen_changed(info),
        Request::PlatformDisplays { ids, primary } => engine.platform_displays(ids, primary),
        Request::PlatformEdge {
            generation,
            epoch,
            edge,
            position,
        } => {
            engine.edge_return_for(generation, epoch, edge, position, now);
        }
        Request::Status | Request::Devices | Request::Settings => {
            let action = KvmAction {
                request_id: id,
                tag: 103,
                ..KvmAction::default()
            };
            let envelope = if matches!(request, Request::Status) {
                Envelope::json(action, &engine.snapshot())
            } else if matches!(request, Request::Settings) {
                Envelope::json(
                    action,
                    &serde_json::json!({
                        "config": engine.configuration(), "pendingPair": engine.pending_pair()
                    }),
                )
            } else {
                Envelope::json(
                    action,
                    &serde_json::json!({"discovered": engine.candidates(), "trusted": engine.peers(), "devices": engine.device_states()}),
                )
            };
            if output.push(envelope).is_err() {
                engine.complete(id, Outcome::Busy);
            }
        }
        other => match other.into_command(port) {
            Ok(command) => engine.command(id, command, now),
            Err(_) => engine.complete(id, Outcome::Invalid),
        },
    }
}

fn pack(event: &Event) -> Envelope {
    match event {
        Event::Platform { ticket, action } => {
            let mut record = KvmAction {
                generation: ticket.generation,
                action_id: ticket.action_id,
                epoch: ticket.epoch,
                ..KvmAction::default()
            };
            match action.clone() {
                PlatformAction::PrepareReceiver {
                    edge,
                    position,
                    screen_gen,
                } => {
                    record.tag = 1;
                    record.a = i32::from(edge);
                    record.b = i32::from(position);
                    record.c = screen_gen as i32;
                }
                PlatformAction::AcquireCapture => record.tag = 2,
                PlatformAction::AcquireAdjacent { peer } => {
                    record.tag = 2;
                    return Envelope::json(record, &peer);
                }
                PlatformAction::ReceiveEdges(bands) => {
                    record.tag = 6;
                    return Envelope::json(record, &bands);
                }
                PlatformAction::RestoreDisplay(target) => {
                    record.tag = 3;
                    record.a = -1;
                    return Envelope::json(record, &target);
                }
                PlatformAction::RestoreCapture { position } => {
                    record.tag = 3;
                    record.a = position.map_or(-1, i32::from);
                }
                PlatformAction::Inject(input) | PlatformAction::Release(input) => {
                    record.tag = if matches!(*action, PlatformAction::Inject(_)) {
                        4
                    } else {
                        5
                    };
                    let (tag, flags, a, b) = match input {
                        Input::Key {
                            page,
                            usage,
                            action,
                        } => (1, action as u16, i32::from(page), i32::from(usage)),
                        Input::Button { button, down } => {
                            (2, u16::from(down), i32::from(button), 0)
                        }
                        Input::Move { dx, dy } => (3, 0, dx, dy),
                        Input::Wheel { x, y } => (4, 0, x, y),
                        Input::MouseWheel { x, y } => (4, 1, x, y),
                    };
                    record.flags = flags;
                    record.a = a;
                    record.b = b;
                    record.c = tag;
                }
            }
            Envelope {
                action: record,
                capture_deadline: None,
                bytes: Vec::new(),
            }
        }
        Event::PairPrompt(prompt) => Envelope::json(
            KvmAction {
                tag: 100,
                ..KvmAction::default()
            },
            prompt,
        ),
        Event::PairClosed(id) => Envelope::json(
            KvmAction {
                tag: 101,
                ..KvmAction::default()
            },
            id,
        ),
        Event::Complete { request, outcome } => Envelope::json(
            KvmAction {
                tag: 102,
                request_id: *request,
                ..KvmAction::default()
            },
            outcome,
        ),
    }
}

/// The output is a bounded, in-memory JSON envelope for the platform credential store.
/// # Safety
/// The caller owns a writable buffer of at least capacity bytes and a separate
/// writable length field. It must clear the buffer after storing the key.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keyarc_core_generate_identity(
    buffer: *mut u8,
    capacity: usize,
    length: *mut usize,
) -> i32 {
    if buffer.is_null() || length.is_null() {
        return INVALID;
    }
    let Ok(identity) = Identity::generate() else {
        return STORAGE;
    };
    // Serialize borrowed key bytes directly into the caller's buffer.
    #[derive(serde::Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Credentials<'a> {
        certificate_der: &'a [u8],
        private_key_pkcs8: &'a [u8],
    }
    let output = unsafe { slice::from_raw_parts_mut(buffer, capacity) };
    let mut writer = io::Cursor::new(output);
    if serde_json::to_writer(
        &mut writer,
        &Credentials {
            certificate_der: identity.certificate_der(),
            private_key_pkcs8: identity.pkcs8_der(),
        },
    )
    .is_err()
    {
        return SMALL;
    }
    unsafe {
        length.write(writer.position() as usize);
    }
    OK
}

#[unsafe(no_mangle)]
pub extern "C" fn keyarc_core_mac_hid(keycode: u16, layout: u8) -> u16 {
    use crate::input::{MacKeyboard, mac_to_hid};
    let keyboard = match layout {
        0 => MacKeyboard::Ansi,
        1 => MacKeyboard::Iso,
        2 => MacKeyboard::Jis,
        _ => return 0,
    };
    mac_to_hid(keycode, keyboard).unwrap_or(0)
}

#[unsafe(no_mangle)]
pub extern "C" fn keyarc_core_hid_mac(hid: u16, layout: u8) -> u16 {
    use crate::input::{MacKeyboard, hid_to_mac};
    let keyboard = match layout {
        0 => MacKeyboard::Ansi,
        1 => MacKeyboard::Iso,
        2 => MacKeyboard::Jis,
        _ => return u16::MAX,
    };
    hid_to_mac(hid, keyboard).unwrap_or(u16::MAX)
}

#[unsafe(no_mangle)]
pub extern "C" fn keyarc_core_abi_version() -> u32 {
    1
}

/// # Safety
/// Input is readable for len bytes and out points to writable aligned storage.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keyarc_core_create(
    config: *const u8,
    len: usize,
    out: *mut *mut Handle,
) -> i32 {
    if out.is_null() {
        return INVALID;
    }
    // SAFETY: C caller provides writable handle pointer storage.
    unsafe {
        out.write(ptr::null_mut());
    }
    let options = if len == 0 {
        CreateOptions::Standalone(Config::default())
    } else {
        // SAFETY: pointer and length are borrowed only for this call.
        let Some(bytes) = (unsafe { read_bytes(config, len, config::MAX_JSON) }) else {
            return INVALID;
        };
        match config::decode_json(bytes) {
            Ok(options) => options,
            Err(_) => return INVALID,
        }
    };
    let handle = match Handle::new(options) {
        Ok(handle) => handle,
        Err(e) if e.kind() == io::ErrorKind::InvalidData => return INVALID,
        Err(_) => return STORAGE,
    };
    // SAFETY: the caller owns the opaque handle until destroy.
    unsafe {
        out.write(Box::into_raw(Box::new(handle)));
    }
    OK
}

/// # Safety
/// Handle must be a live handle from create.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keyarc_core_start(handle: *mut Handle) -> i32 {
    unsafe { handle.as_ref() }.map_or(INVALID, Handle::start)
}

/// # Safety
/// Handle must be a live handle from create.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keyarc_core_stop(handle: *mut Handle) -> i32 {
    unsafe { handle.as_ref() }.map_or(INVALID, Handle::stop)
}

/// # Safety
/// Handle and record must be valid and aligned. One capture producer per handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keyarc_core_try_push_input(
    handle: *mut Handle,
    record: *const KvmInput,
) -> i32 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return INVALID;
    };
    let Some(record) = (unsafe { record.as_ref() }).copied() else {
        return INVALID;
    };
    let shared = &handle.shared;
    if !shared.running.load(Ordering::Acquire) || shared.stopping.load(Ordering::Acquire) {
        return STOPPED;
    }
    if record.generation == 0
        || shared.capture_generation.load(Ordering::Acquire) != record.generation
        || shared.emergency.load(Ordering::Acquire) != 0
        || shared.capture_lost.load(Ordering::Acquire)
    {
        return STALE;
    }
    if record.decode().is_none() {
        return INVALID;
    }
    if !shared.capture.push(record) {
        shared.capture_lost.store(true, Ordering::Release);
        shared.capture_generation.store(0, Ordering::Release);
        return FULL;
    }
    OK
}

/// # Safety
/// Handle must be live. Data is readable for len bytes until this call returns.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keyarc_core_command(
    handle: *mut Handle,
    request: u64,
    data: *const u8,
    len: usize,
) -> i32 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return INVALID;
    };
    if request == 0 {
        return INVALID;
    }
    let Some(bytes) = (unsafe { read_bytes(data, len, MAX_COMMAND) }) else {
        return INVALID;
    };
    let Ok(command) = config::decode_json::<Request>(bytes) else {
        return INVALID;
    };
    let shared = &handle.shared;
    if !shared.running.load(Ordering::Acquire) || shared.stopping.load(Ordering::Acquire) {
        return STOPPED;
    }
    if matches!(command, Request::Return) {
        shared.switch_generation.fetch_add(1, Ordering::AcqRel);
        shared.capture_generation.store(0, Ordering::Release);
        return if shared
            .emergency
            .compare_exchange(0, request, Ordering::AcqRel, Ordering::Acquire)
            .is_ok()
        {
            OK
        } else {
            FULL
        };
    }
    let generation = shared.switch_generation.load(Ordering::Acquire);
    if shared.commands.push((request, command, generation)).is_ok() {
        OK
    } else {
        FULL
    }
}

/// # Safety
/// All non-null outputs must be writable, sized, aligned and nonoverlapping.
/// A null buffer is allowed only with capacity zero. The host is the sole poller.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keyarc_core_poll(
    handle: *mut Handle,
    record: *mut KvmAction,
    buf: *mut u8,
    capacity: usize,
    required: *mut usize,
) -> i32 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return INVALID;
    };
    if record.is_null() || required.is_null() || (buf.is_null() && capacity != 0) {
        return INVALID;
    }
    let shared = &handle.shared;
    let Ok(mut cached) = shared.cached.lock() else {
        return PLATFORM;
    };
    // Safety actions bypass ordinary snapshots and stale injection actions even
    // when the previous poll reported a small response buffer.
    let receiving = shared.receiving.load(Ordering::Acquire);
    if shared.observed_receiving.swap(receiving, Ordering::AcqRel) != receiving {
        unsafe {
            record.write(KvmAction {
                tag: 7,
                generation: receiving,
                ..Default::default()
            });
            required.write(0);
        }
        return OK;
    }
    let urgent = shared.urgent_actions.pop();
    if cached
        .as_ref()
        .is_some_and(|event| !shared.action_is_live(&event.action))
    {
        *cached = None;
    }
    while cached.is_none() && urgent.is_none() {
        let Some(event) = shared.actions.pop() else {
            break;
        };
        if shared.action_is_live(&event.action) {
            *cached = Some(event);
        }
    }
    let Some(event) = urgent.as_ref().or(cached.as_ref()) else {
        unsafe {
            required.write(0);
        }
        return if shared.running.load(Ordering::Acquire) {
            EMPTY
        } else {
            STOPPED
        };
    };
    unsafe {
        required.write(event.bytes.len());
    }
    if capacity < event.bytes.len() {
        return SMALL;
    }
    if !event.bytes.is_empty() {
        unsafe {
            ptr::copy_nonoverlapping(event.bytes.as_ptr(), buf, event.bytes.len());
        }
    }
    unsafe {
        let mut action = event.action;
        if let Some(deadline) = event.capture_deadline {
            action.a = deadline
                .saturating_duration_since(Instant::now())
                .as_millis() as i32;
        }
        record.write(action);
    }
    if urgent.is_none() {
        *cached = None;
    }
    OK
}

/// # Safety
/// Handle must be live; result is readable and aligned for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keyarc_core_platform_result(
    handle: *mut Handle,
    result: *const KvmPlatformResult,
) -> i32 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return INVALID;
    };
    let Some(result) = (unsafe { result.as_ref() }).copied() else {
        return INVALID;
    };
    if result.reserved != 0
        || match result.tag {
            0 => {
                result.flags & !1 != 0
                    || result.generation == 0
                    || result.action_id == 0
                    || result.epoch == 0
            }
            1 => {
                result.flags & !3 != 0
                    || result.generation != 0
                    || result.action_id != 0
                    || result.epoch != 0
            }
            2 => {
                result.generation == 0
                    || result.action_id != 0
                    || result.epoch != 0
                    || result.flags != 0
                    || result.screen_gen != 0
            }
            _ => true,
        }
    {
        return INVALID;
    }
    let shared = &handle.shared;
    if !shared.running.load(Ordering::Acquire) {
        return STOPPED;
    }
    if result.tag == 2 {
        if shared.receiving.load(Ordering::Acquire) != result.generation {
            return STALE;
        }
        shared
            .local_yield
            .fetch_max(result.generation, Ordering::Release);
        return OK;
    }
    if shared.results.push(result).is_ok() {
        OK
    } else {
        shared.capture_lost.store(true, Ordering::Release);
        FULL
    }
}

/// # Safety
/// Call stop first. No other caller may use this handle during or after destroy.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn keyarc_core_destroy(handle: *mut Handle) -> i32 {
    let Some(reference) = (unsafe { handle.as_ref() }) else {
        return INVALID;
    };
    if reference.shared.running.load(Ordering::Acquire) {
        return PLATFORM;
    }
    unsafe {
        drop(Box::from_raw(handle));
    }
    OK
}

unsafe fn read_bytes<'a>(pointer: *const u8, len: usize, limit: usize) -> Option<&'a [u8]> {
    if len == 0 || len > limit || pointer.is_null() {
        return None;
    }
    Some(unsafe { slice::from_raw_parts(pointer, len) })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wheel_flags_round_trip_across_capture_and_injection() {
        let mut handle = Handle::new(CreateOptions::Standalone(Config::default())).unwrap();
        handle.shared.running.store(true, Ordering::Release);
        let ticket = Ticket {
            generation: 9,
            epoch: 4,
            action_id: 3,
        };
        handle
            .shared
            .capture_generation
            .store(ticket.generation, Ordering::Release);
        let (x, y) = (i32::MIN, i32::MAX);
        let mut record = KvmInput {
            generation: ticket.generation,
            epoch: ticket.epoch,
            tag: 4,
            a: x,
            b: y,
            ..Default::default()
        };
        for (flags, expected) in [(0, Input::Wheel { x, y }), (1, Input::MouseWheel { x, y })] {
            record.flags = flags;
            assert_eq!(
                unsafe { keyarc_core_try_push_input(&mut handle, &record) },
                OK
            );
            let captured = handle.shared.capture.pop().unwrap().decode().unwrap();
            assert_eq!(captured, expected);
            let action = pack(&Event::Platform {
                ticket,
                action: PlatformAction::Inject(captured),
            })
            .action;
            assert_eq!((action.tag, action.c, action.flags), (4, 4, flags));
            assert_eq!((action.a, action.b, action.epoch), (x, y, ticket.epoch));
        }
        for flags in [2, 3, u16::MAX] {
            record.flags = flags;
            assert_eq!(
                unsafe { keyarc_core_try_push_input(&mut handle, &record) },
                INVALID
            );
            assert!(handle.shared.capture.pop().is_none());
        }
    }

    #[test]
    fn capture_budget_is_measured_at_poll_and_saturates_at_zero() {
        let mut handle =
            Box::new(Handle::new(CreateOptions::Standalone(Config::default())).unwrap());
        handle
            .shared
            .platform_generation
            .store(9, Ordering::Release);
        for ms in [700, 0] {
            let event = Envelope {
                action: KvmAction {
                    generation: 9,
                    tag: 2,
                    ..Default::default()
                },
                capture_deadline: Some(Instant::now() + Duration::from_millis(ms)),
                bytes: vec![],
            };
            assert!(handle.shared.actions.push(event).is_ok());
            let mut action = KvmAction::default();
            let mut required = 0;
            let code = unsafe {
                keyarc_core_poll(&mut *handle, &mut action, ptr::null_mut(), 0, &mut required)
            };
            assert_eq!(code, OK);
            assert_eq!(action.tag, 2);
            if ms == 0 {
                assert_eq!(action.a, 0)
            } else {
                assert!((1..=700).contains(&action.a))
            }
        }
    }

    #[test]
    fn emergency_return_invalidates_a_switch_already_in_the_ffi_queue() {
        let mut handle =
            Box::new(Handle::new(CreateOptions::Standalone(Config::default())).unwrap());
        let shared = Arc::clone(&handle.shared);
        shared.running.store(true, Ordering::Release);
        let switch = br#"{"cmd":"switch","target":"026e57df-0f03-4eaa-b5fc-850b62244ad7","edge":4,"position":0}"#;
        let emergency = br#"{"cmd":"return"}"#;
        // Queue both commands before giving the worker a chance to consume them.
        unsafe {
            assert_eq!(
                keyarc_core_command(&mut *handle, 10, switch.as_ptr(), switch.len()),
                OK
            );
            assert_eq!(
                keyarc_core_command(&mut *handle, 11, emergency.as_ptr(), emergency.len()),
                OK
            );
        }
        let engine = Engine::new(
            Config::default(),
            Arc::clone(&handle.identity),
            TrustStore::new(handle.options.trust_path.clone()),
            None,
            None,
        )
        .unwrap();
        let worker = Arc::clone(&shared);
        let runner = thread::spawn(move || run(engine, worker, config::DEFAULT_PORT));
        let deadline = Instant::now() + Duration::from_secs(2);
        let mut result = None;
        while Instant::now() < deadline {
            if let Some(envelope) = shared.actions.pop()
                && envelope.action.request_id == 10
            {
                result = serde_json::from_slice::<String>(&envelope.bytes).ok();
                break;
            }
            thread::sleep(Duration::from_millis(2));
        }
        shared.stopping.store(true, Ordering::Release);
        assert!(runner.join().unwrap());
        assert_eq!(result.as_deref(), Some("cancelled"));
    }

    #[test]
    fn receiver_observation_and_local_yield_bypass_full_mailboxes() {
        let mut handle =
            Box::new(Handle::new(CreateOptions::Standalone(Config::default())).unwrap());
        let shared = Arc::clone(&handle.shared);
        shared.running.store(true, Ordering::Release);
        shared.receiving.store(17, Ordering::Release);
        shared.platform_generation.store(17, Ordering::Release);
        while shared.results.push(KvmPlatformResult::default()).is_ok() {}
        let mut action = KvmAction::default();
        let mut size = 0;
        unsafe {
            assert_eq!(
                keyarc_core_poll(&mut *handle, &mut action, ptr::null_mut(), 0, &mut size),
                OK
            );
            assert_eq!((action.tag, action.generation), (7, 17));
            assert_eq!(
                keyarc_core_poll(&mut *handle, &mut action, ptr::null_mut(), 0, &mut size),
                EMPTY
            );
            let mut signal = KvmPlatformResult {
                tag: 2,
                generation: 16,
                ..Default::default()
            };
            assert_eq!(keyarc_core_platform_result(&mut *handle, &signal), STALE);
            signal.generation = 17;
            assert_eq!(keyarc_core_platform_result(&mut *handle, &signal), OK);
            assert_eq!(shared.local_yield.load(Ordering::Acquire), 17);
            assert!(!shared.action_is_live(&KvmAction {
                tag: 4,
                generation: 17,
                ..Default::default()
            }));
            shared.receiving.store(0, Ordering::Release);
            assert_eq!(
                keyarc_core_poll(&mut *handle, &mut action, ptr::null_mut(), 0, &mut size),
                OK
            );
            assert_eq!((action.tag, action.generation), (7, 0));
        }
    }

    #[test]
    fn restarting_discards_unread_safety_actions_and_old_commands() {
        let mut handle =
            Box::new(Handle::new(CreateOptions::Standalone(Config::default())).unwrap());
        assert_eq!(handle.start(), OK);
        assert_eq!(handle.stop(), OK);

        fn old_event(tag: u16) -> Envelope {
            Envelope {
                action: KvmAction {
                    generation: 1,
                    epoch: 1,
                    tag,
                    ..KvmAction::default()
                },
                capture_deadline: None,
                bytes: Vec::new(),
            }
        }

        // Simulate unread outputs and submissions left over at shutdown.
        let shared = &handle.shared;
        assert!(shared.urgent_actions.push(old_event(3)).is_ok());
        assert!(shared.urgent_actions.push(old_event(5)).is_ok());
        assert!(shared.actions.push(old_event(100)).is_ok());
        *shared.cached.lock().unwrap() = Some(old_event(102));
        assert!(
            shared
                .results
                .push(KvmPlatformResult {
                    tag: 1,
                    flags: 3,
                    screen_gen: 99,
                    ..KvmPlatformResult::default()
                })
                .is_ok()
        );
        assert!(shared.commands.push((97, Request::Status, 0)).is_ok());
        assert!(shared.capture.push(KvmInput::default()));
        shared.emergency.store(96, Ordering::Release);
        shared.capture_lost.store(true, Ordering::Release);

        assert_eq!(handle.start(), OK);
        let handle_ptr = &mut *handle;
        let command = br#"{"cmd":"status"}"#;
        let mut buffer = [0; 1024];
        let mut action = KvmAction::default();
        let mut required = 0;
        let deadline = Instant::now() + Duration::from_secs(2);
        // SAFETY: the handle remains alive and the data buffers are disjoint.
        unsafe {
            assert_eq!(
                keyarc_core_command(handle_ptr, 98, command.as_ptr(), command.len()),
                OK
            );
            loop {
                let result = keyarc_core_poll(
                    handle_ptr,
                    &mut action,
                    buffer.as_mut_ptr(),
                    buffer.len(),
                    &mut required,
                );
                if result == OK {
                    break;
                }
                assert_eq!(result, EMPTY);
                assert!(Instant::now() < deadline);
                thread::sleep(Duration::from_millis(2));
            }
            assert_eq!((action.tag, action.request_id), (103, 98));
            let state: serde_json::Value = serde_json::from_slice(&buffer[..required]).unwrap();
            assert_eq!(state["screenGeneration"], 0);
            assert_eq!(state["localReady"], false);
            assert_eq!(
                keyarc_core_poll(
                    handle_ptr,
                    &mut action,
                    buffer.as_mut_ptr(),
                    buffer.len(),
                    &mut required
                ),
                EMPTY
            );
        }
        assert_eq!(handle.stop(), OK);
    }
}
