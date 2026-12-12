//! The session thread never waits for a UI response. UI and injector queues
//! are drained with try_recv; only the session thread owns the engine.
use keyarc_core::session::Engine;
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
    mut service: impl FnMut(&mut Engine, Instant) -> io::Result<bool>,
) -> io::Result<()> {
    loop {
        let now = Instant::now();
        engine.tick(now);
        if !service(engine, now)? {
            return Ok(());
        }
        thread::sleep(Duration::from_millis(5));
    }
}
