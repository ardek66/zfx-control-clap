//! Host-side IPC telemetry (off the audio critical path).
//!
//! ## How to read these stats
//!
//! - **Live** `hits` / `misses`: same-callback `wait_done` on the newest block.
//!   A miss escalates to one `live_block` of PDC spill.
//! - **Spill** samples are *not* live misses. `flag` is a same-callback catch-up
//!   hit while spilled (proven Live-viable). Exit PDC only after a streak of
//!   those hits — slack alone must not clear latency.
//! - Drain / log from the main thread (`on_main_thread` / `request_callback`),
//!   never from the audio thread. Audio only does atomics + a ring store.

use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};

/// Power-of-two sample capacity. Audio overwrites; main drains when dirty.
const RING_CAP: usize = 256;
const RING_MASK: u32 = (RING_CAP as u32) - 1;

/// Ask the host main thread to drain after this many audio-thread samples.
const LOG_EVERY_N: u32 = 256;

const KIND_LIVE: u8 = 0;
const KIND_SPILL: u8 = 1;

/// One observation. Written from the audio thread, read off-RT.
#[derive(Clone, Copy, Default)]
pub struct IpcWaitSample {
    pub live_block: u32,
    pub os_factor: u8,
    /// [`KIND_LIVE`] or [`KIND_SPILL`].
    pub kind: u8,
    /// Live: 1 = newest wait hit. Spill: 1 = catch-up hit (Live-viable probe).
    pub flag: u8,
    /// Live: newest `wait_done` µs. Spill: slot-free wait µs (0 if non-blocking).
    pub wait_us: u32,
    /// Spill: `in_flight` after publish attempt (0 on live).
    pub in_flight: u8,
}

/// Lock-free SPSC ring + aggregate counters for IPC wait latency.
pub struct IpcTimingStats {
    write: AtomicU32,
    read: AtomicU32,
    /// Slots are only touched by the single audio writer or the main-thread
    /// drain after a sample index is claimed; atomics gate ownership.
    slots: [std::cell::UnsafeCell<IpcWaitSample>; RING_CAP],
    pub hits: AtomicU64,
    pub misses: AtomicU64,
    pub sum_wait_us: AtomicU64,
    pub spill_ok: AtomicU64,
    pub spill_bad: AtomicU64,
    pub enter_spill: AtomicU64,
    pub exit_spill: AtomicU64,
    /// Set when new samples are available; cleared by [`Self::drain_log`].
    pub dirty: AtomicBool,
    /// Counts records since last log request (throttle `request_callback`).
    since_log: AtomicU32,
}

// SAFETY: single audio writer, single main-thread reader; indices fence ownership.
unsafe impl Sync for IpcTimingStats {}
// SAFETY: same as Sync — ownership is sequenced by atomics.
unsafe impl Send for IpcTimingStats {}

impl IpcTimingStats {
    #[must_use]
    pub fn new() -> Self {
        Self {
            write: AtomicU32::new(0),
            read: AtomicU32::new(0),
            slots: std::array::from_fn(|_| std::cell::UnsafeCell::new(IpcWaitSample::default())),
            hits: AtomicU64::new(0),
            misses: AtomicU64::new(0),
            sum_wait_us: AtomicU64::new(0),
            spill_ok: AtomicU64::new(0),
            spill_bad: AtomicU64::new(0),
            enter_spill: AtomicU64::new(0),
            exit_spill: AtomicU64::new(0),
            dirty: AtomicBool::new(false),
            since_log: AtomicU32::new(0),
        }
    }

    #[inline]
    fn push_sample(&self, sample: IpcWaitSample) -> bool {
        let idx = self.write.fetch_add(1, Ordering::Relaxed);
        let slot = usize::try_from(idx & RING_MASK).unwrap_or(0);
        // SAFETY: audio thread is the sole writer; each index maps to one slot
        // and main only reads after `dirty` / drained indices.
        unsafe {
            *self.slots[slot].get() = sample;
        }
        let write = idx.wrapping_add(1);
        let read = self.read.load(Ordering::Relaxed);
        if write.wrapping_sub(read) > RING_CAP as u32 {
            self.read
                .store(write.wrapping_sub(RING_CAP as u32), Ordering::Relaxed);
        }
        self.dirty.store(true, Ordering::Release);
        let n = self
            .since_log
            .fetch_add(1, Ordering::Relaxed)
            .wrapping_add(1);
        if n >= LOG_EVERY_N {
            self.since_log.store(0, Ordering::Relaxed);
            true
        } else {
            false
        }
    }

    /// Live-path newest `wait_done` outcome. Does not count spill async.
    #[inline]
    pub fn record_live(
        &self,
        live_block: u32,
        os_factor: u8,
        wait_us: u32,
        hit: bool,
    ) -> bool {
        if hit {
            self.hits.fetch_add(1, Ordering::Relaxed);
        } else {
            self.misses.fetch_add(1, Ordering::Relaxed);
        }
        self.sum_wait_us
            .fetch_add(u64::from(wait_us), Ordering::Relaxed);
        self.push_sample(IpcWaitSample {
            live_block,
            os_factor,
            kind: KIND_LIVE,
            flag: u8::from(hit),
            wait_us,
            in_flight: 0,
        })
    }

    /// Spill-path slack / slot-wait sample (never increments live misses).
    #[inline]
    pub fn record_spill(
        &self,
        live_block: u32,
        os_factor: u8,
        slot_wait_us: u32,
        slack_ok: bool,
        in_flight: u8,
    ) -> bool {
        if slack_ok {
            self.spill_ok.fetch_add(1, Ordering::Relaxed);
        } else {
            self.spill_bad.fetch_add(1, Ordering::Relaxed);
        }
        self.sum_wait_us
            .fetch_add(u64::from(slot_wait_us), Ordering::Relaxed);
        self.push_sample(IpcWaitSample {
            live_block,
            os_factor,
            kind: KIND_SPILL,
            flag: u8::from(slack_ok),
            wait_us: slot_wait_us,
            in_flight,
        })
    }

    #[inline]
    pub fn note_enter_spill(&self) {
        self.enter_spill.fetch_add(1, Ordering::Relaxed);
    }

    #[inline]
    pub fn note_exit_spill(&self) {
        self.exit_spill.fetch_add(1, Ordering::Relaxed);
    }

    /// Off-RT: consume ring samples and log a one-line summary.
    pub fn drain_log(&self) {
        if !self.dirty.swap(false, Ordering::AcqRel) {
            return;
        }
        let hits = self.hits.load(Ordering::Relaxed);
        let misses = self.misses.load(Ordering::Relaxed);
        let spill_ok = self.spill_ok.load(Ordering::Relaxed);
        let spill_bad = self.spill_bad.load(Ordering::Relaxed);
        let enter = self.enter_spill.load(Ordering::Relaxed);
        let exit = self.exit_spill.load(Ordering::Relaxed);
        let sum = self.sum_wait_us.load(Ordering::Relaxed);
        let total = hits
            .saturating_add(misses)
            .saturating_add(spill_ok)
            .saturating_add(spill_bad);
        let mean_us = sum.checked_div(total).unwrap_or(0);

        let mut n = 0u32;
        let mut last = IpcWaitSample::default();
        let write = self.write.load(Ordering::Acquire);
        loop {
            let read = self.read.load(Ordering::Relaxed);
            if read == write {
                break;
            }
            let slot = usize::try_from(read & RING_MASK).unwrap_or(0);
            // SAFETY: this index was published by push and has not been
            // reclaimed; only this drain path advances `read`.
            last = unsafe { *self.slots[slot].get() };
            self.read.store(read.wrapping_add(1), Ordering::Release);
            n = n.saturating_add(1);
        }

        let mode = if last.kind == KIND_SPILL {
            "spill"
        } else {
            "live"
        };
        eprintln!(
            "[zfx ipc] mode={mode} hits={hits} misses={misses} \
             spill_ok={spill_ok} spill_bad={spill_bad} enter={enter} exit={exit} \
             mean_wait_us={mean_us} drained={n} last: live_block={} os={} \
             wait_us={} flag={} in_flight={}",
            last.live_block, last.os_factor, last.wait_us, last.flag, last.in_flight
        );
    }
}

impl Default for IpcTimingStats {
    fn default() -> Self {
        Self::new()
    }
}
