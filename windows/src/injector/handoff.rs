//! Low-level hooks must never wait for the injector (SendInput can itself call
//! hooks). Only the injector arms/clears a watch, for exactly one journal debt.
//! The next local down inherits that output until its own matching up. Keep the
//! transfer latched even after local up, so delayed retries cannot release it again.
use super::Press;
use std::sync::atomic::{AtomicU32, Ordering::AcqRel, Ordering::Acquire};

const WATCHED: u32 = 1;
const TRANSFERRED: u32 = 2;
// Only the right button uses these two bits. Keep its failed up in the
// same atomic slot as ownership so a new physical down can supersede it.
const RIGHT_UP_DUE: u32 = 4;
const RIGHT_BUSY: u32 = 8;
const PENDING: u32 = 16;
const RIGHT: Press = Press::Button(2);

pub struct Handoffs {
    slots: [AtomicU32; 512],
    watched: AtomicU32,
}

/// Recheck immediately before SendInput. A transferred key settles a final
/// release, but it must abort a temporary mask, restore, repeat or new down.
pub enum SendGuard {
    Untracked,
    Held(Press),
    Release(Press),
}

impl SendGuard {
    pub fn submit(self, handoffs: &Handoffs, send: impl FnOnce() -> bool) -> bool {
        match self {
            Self::Untracked => send(),
            Self::Held(key) => handoffs.needs_up(key) == Some(true) && send(),
            Self::Release(key) => match handoffs.needs_up(key) {
                Some(true) => send(),
                Some(false) => true,
                None => false,
            },
        }
    }
}

impl Handoffs {
    pub const fn new() -> Self {
        Self {
            slots: [const { AtomicU32::new(0) }; 512],
            watched: AtomicU32::new(0),
        }
    }

    fn slot(&self, key: Press) -> &AtomicU32 {
        &self.slots[usize::from(key.code())]
    }

    pub(super) fn watch(&self, key: Press) {
        if self.slot(key).fetch_or(WATCHED, AcqRel) & WATCHED == 0 {
            self.watched.fetch_add(1, AcqRel);
        }
    }

    pub(super) fn retire(&self, key: Press) {
        if self.slot(key).fetch_and(!(WATCHED | TRANSFERRED), AcqRel) & WATCHED != 0 {
            self.watched.fetch_sub(1, AcqRel);
        }
    }

    pub fn watching(&self) -> bool {
        self.watched.load(Acquire) != 0
    }

    // Journal persistence failed after the old up. This says nothing about
    // a later local click, whose separate release must still run.
    pub(super) fn balanced(&self, key: Press) {
        self.slot(key).fetch_or(TRANSFERRED, AcqRel);
    }

    // Raw pass-through, or an output actually delivered by the local router.
    pub fn delivered(&self, key: Press) {
        let _ = self.slot(key).try_update(AcqRel, Acquire, |v| {
            let next = if v & WATCHED != 0 { v | TRANSFERRED } else { v };
            (v & (WATCHED | RIGHT_UP_DUE) != 0).then_some(next & !RIGHT_UP_DUE)
        });
    }

    // The router queues effects in the hook and performs SendInput outside it.
    // While queued, defer release. Failed sends do not transfer ownership.
    pub fn queue(&self, key: Press) {
        self.slot(key).fetch_add(PENDING, AcqRel);
    }

    pub fn complete(&self, key: Press, success: bool) {
        if success {
            self.delivered(key);
        }
        self.slot(key).fetch_sub(PENDING, AcqRel);
    }

    // Called for exactly one queued click. Never settle the remote debt on
    // down alone. A failed up stays pending across router/desktop changes.
    pub fn replay_right_click(&self, mut send: impl FnMut(bool) -> bool) {
        let slot = self.slot(RIGHT);
        if slot
            .try_update(AcqRel, Acquire, |v| {
                (v & (RIGHT_UP_DUE | RIGHT_BUSY) == 0).then_some(v | RIGHT_BUSY | RIGHT_UP_DUE)
            })
            .is_err()
        {
            // Do not stack clicks on an outstanding release.
            self.complete(RIGHT, false);
            return;
        }
        if slot.load(Acquire) & RIGHT_UP_DUE == 0 || !send(true) {
            slot.fetch_and(!RIGHT_UP_DUE, AcqRel);
        } else if slot.load(Acquire) & RIGHT_UP_DUE != 0 && send(false) {
            self.delivered(RIGHT);
        }
        slot.fetch_and(!RIGHT_BUSY, AcqRel);
        slot.fetch_sub(PENDING, AcqRel);
    }

    // Only the up may be retried, and only while a newer local owner hasn't
    // taken over. No lock is held across a reentrant SendInput call.
    pub fn retry_right_up(&self, send_up: impl FnOnce() -> bool) {
        let slot = self.slot(RIGHT);
        if slot
            .try_update(AcqRel, Acquire, |v| {
                (v < PENDING && v & (RIGHT_UP_DUE | RIGHT_BUSY) == RIGHT_UP_DUE)
                    .then_some(v | RIGHT_BUSY)
            })
            .is_err()
        {
            return;
        }
        let state = slot.load(Acquire);
        if state < PENDING && state & RIGHT_UP_DUE != 0 && send_up() {
            self.delivered(RIGHT);
        }
        slot.fetch_and(!RIGHT_BUSY, AcqRel);
    }

    pub(super) fn needs_up(&self, key: Press) -> Option<bool> {
        let state = self.slot(key).load(Acquire);
        if state & (RIGHT_UP_DUE | RIGHT_BUSY) != 0 {
            None
        } else if state & TRANSFERRED != 0 {
            Some(false)
        } else if state >= PENDING {
            None
        } else {
            Some(true)
        }
    }
}

impl Default for Handoffs {
    fn default() -> Self {
        Self::new()
    }
}
