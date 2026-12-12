//! The session thread never waits for a UI response. UI and injector queues
//! are drained with try_recv; only the session thread owns the engine.
use keyarc_core::session::{Engine, PlatformResult};
use std::sync::mpsc::{Receiver, RecvTimeoutError};
use std::{
    io, thread,
    time::{Duration, Instant},
};

pub fn spawn<T: Send + 'static>(
    work: impl FnOnce() -> T + Send + 'static,
) -> io::Result<thread::JoinHandle<T>> {
    thread::Builder::new()
        .name("keyarc-session".into())
        .spawn(work)
}

pub fn drive(
    engine: &mut Engine,
    acknowledgements: &Receiver<PlatformResult>,
    mut service: impl FnMut(&mut Engine, Instant) -> io::Result<bool>,
) -> io::Result<()> {
    loop {
        let now = Instant::now();
        // A completed SendInput can already be waiting when the session
        // thread wakes. Consume it before testing the in-flight deadline.
        for result in acknowledgements.try_iter().take(32) {
            engine.platform_result(result, now);
        }
        engine.tick(now);
        if !service(engine, now)? {
            return Ok(());
        }
        // Wake on completion instead of spending two timer intervals per input.
        match acknowledgements.recv_timeout(Duration::from_millis(5)) {
            Ok(result) => engine.platform_result(result, Instant::now()),
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => {
                engine.shut_down(Instant::now());
                return Ok(());
            }
        }
    }
}
