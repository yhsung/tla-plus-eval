use std::cell::UnsafeCell;
use std::sync::atomic::{AtomicU64, Ordering};

pub const CAPACITY: u64 = 2;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Record {
    pub a: u64,
    pub b: u64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WriteError {
    Retry,
    Exhausted,
}

struct Slot {
    seq: AtomicU64,
    record: UnsafeCell<Record>,
}

// SAFETY: Only the CAS winner writes record between seq=t and seq=t+1; a
// reader copies record only after acquiring seq=t+1; the next writer loads
// seq=t+Capacity with acquire after the reader's release. No reference to
// record escapes, and the slot is never borrowed as shared for the duration
// of a write.
unsafe impl Sync for Slot {}

pub struct Shared {
    tail: AtomicU64,
    slots: [Slot; 2],
}

impl Shared {
    fn new() -> Self {
        Self {
            tail: AtomicU64::new(0),
            slots: std::array::from_fn(|i| Slot {
                seq: AtomicU64::new(i as u64),
                record: UnsafeCell::new(Record { a: 0, b: 0 }),
            }),
        }
    }
}

pub struct Sender<'a> {
    shared: &'a Shared,
}

impl Clone for Sender<'_> {
    fn clone(&self) -> Self {
        Self { shared: self.shared }
    }
}
impl Copy for Sender<'_> {}

impl Sender<'_> {
    fn reserve(&self) -> Result<u64, WriteError> {
        let t = self.shared.tail.load(Ordering::Relaxed);
        if t >= u64::MAX - CAPACITY + 1 {
            return Err(WriteError::Exhausted);
        }
        if self.shared.slots[(t % CAPACITY) as usize]
            .seq
            .load(Ordering::Acquire)
            != t
        {
            return Err(WriteError::Retry);
        }
        self.shared
            .tail
            .compare_exchange(t, t + 1, Ordering::Relaxed, Ordering::Relaxed)
            .map_err(|_| WriteError::Retry)?;
        Ok(t)
    }

    fn publish(&self, ticket: u64, record: Record) {
        let slot = &self.shared.slots[(ticket % CAPACITY) as usize];
        // SAFETY: the successful CAS above uniquely owns this ticket's slot
        // until the release store publishes record.
        unsafe { *slot.record.get() = record };
        slot.seq.store(ticket + 1, Ordering::Release);
    }

    pub fn try_write(&self, record: Record) -> Result<(), WriteError> {
        let ticket = self.reserve()?;
        self.publish(ticket, record);
        Ok(())
    }
}

pub struct Receiver<'a> {
    shared: &'a Shared,
    head: &'a mut u64,
}

impl Receiver<'_> {
    pub fn try_read(&mut self) -> Option<Record> {
        let head = *self.head;
        if head > u64::MAX - CAPACITY {
            return None;
        }
        let slot = &self.shared.slots[(head % CAPACITY) as usize];
        if slot.seq.load(Ordering::Acquire) != head + 1 {
            return None;
        }
        // SAFETY: acquire above synchronizes with the producer's release of
        // the complete record; no writer owns this ticket until our release.
        let record = unsafe { *slot.record.get() };
        slot.seq.store(head + CAPACITY, Ordering::Release);
        *self.head = head + 1;
        Some(record)
    }
}

pub struct LogBuffer {
    shared: Shared,
    head: u64,
}

impl LogBuffer {
    pub fn new() -> Self {
        Self {
            shared: Shared::new(),
            head: 0,
        }
    }

    pub fn split(&mut self) -> (Sender<'_>, Receiver<'_>) {
        (
            Sender {
                shared: &self.shared,
            },
            Receiver {
                shared: &self.shared,
                head: &mut self.head,
            },
        )
    }
}

impl LogBuffer {
    fn test_set_head(&mut self, head: u64) {
        self.head = head;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::thread;

    fn snapshot(shared: &Shared, receiver: &Receiver<'_>, last: Record, n: u64) -> String {
        format!(
            "<<{},{},{},{},{},{},{}>>",
            n,
            *receiver.head,
            shared.tail.load(Ordering::Relaxed),
            shared.slots[0].seq.load(Ordering::Relaxed),
            shared.slots[1].seq.load(Ordering::Relaxed),
            last.a,
            last.b
        )
    }

    fn send(sender: &Sender<'_>, a: u64, b: u64) {
        assert_eq!(sender.try_write(Record { a, b }), Ok(()));
    }

    fn read(receiver: &mut Receiver<'_>, a: u64, b: u64) {
        assert_eq!(receiver.try_read(), Some(Record { a, b }));
    }

    #[test]
    fn empty_full_and_retry() {
        let mut log = LogBuffer::new();
        let (sender, mut receiver) = log.split();
        assert_eq!(receiver.try_read(), None);
        send(&sender, 7, 8);
        send(&sender, 9, 10);
        assert_eq!(sender.try_write(Record { a: 11, b: 12 }), Err(WriteError::Retry));
        read(&mut receiver, 7, 8);
        send(&sender, 11, 12);
        read(&mut receiver, 9, 10);
        read(&mut receiver, 11, 12);
        assert_eq!(receiver.try_read(), None);
    }

    #[test]
    fn distinct_fields_round_trip() {
        let mut log = LogBuffer::new();
        let (sender, mut receiver) = log.split();
        send(&sender, 0, 42);
        read(&mut receiver, 0, 42);
    }

    #[test]
    fn replay_paused_producer() {
        let mut log = LogBuffer::new();
        let ticket = {
            let sender = Sender {
                shared: &log.shared,
            };
            sender.reserve().unwrap()
        };
        assert_eq!(ticket, 0);
        let (sender, mut receiver) = log.split();
        let shared = sender.shared;
        send(&sender, 3, 3);
        println!("{}", snapshot(shared, &receiver, Record { a: 0, b: 0 }, 9));
        assert_eq!(receiver.try_read(), None);
        println!("{}", snapshot(shared, &receiver, Record { a: 0, b: 0 }, 10));
        sender.publish(ticket, Record { a: 1, b: 1 });
        println!("{}", snapshot(shared, &receiver, Record { a: 0, b: 0 }, 13));
        read(&mut receiver, 1, 1);
        println!("{}", snapshot(shared, &receiver, Record { a: 1, b: 1 }, 17));
        send(&sender, 2, 2);
        println!("{}", snapshot(shared, &receiver, Record { a: 1, b: 1 }, 23));
        read(&mut receiver, 3, 3);
        println!("{}", snapshot(shared, &receiver, Record { a: 3, b: 3 }, 27));
        send(&sender, 4, 4);
        println!("{}", snapshot(shared, &receiver, Record { a: 3, b: 3 }, 33));
        read(&mut receiver, 2, 2);
        println!("{}", snapshot(shared, &receiver, Record { a: 2, b: 2 }, 37));
        read(&mut receiver, 4, 4);
        println!("{}", snapshot(shared, &receiver, Record { a: 4, b: 4 }, 41));
    }

    #[test]
    fn boundary() {
        let mut log = LogBuffer::new();
        log.test_set_head(u64::MAX - 2);
        log.shared.tail.store(u64::MAX - 2, Ordering::Relaxed);
        log.shared.slots[0].seq.store(u64::MAX - 1, Ordering::Relaxed);
        log.shared.slots[1].seq.store(u64::MAX - 2, Ordering::Relaxed);
        let (sender, mut receiver) = log.split();
        send(&sender, 5, 6);
        assert_eq!(sender.try_write(Record { a: 7, b: 8 }), Err(WriteError::Exhausted));
        read(&mut receiver, 5, 6);
        assert_eq!(receiver.try_read(), None);
    }

    #[test]
    fn split_keeps_state() {
        let mut log = LogBuffer::new();
        {
            let (sender, mut receiver) = log.split();
            send(&sender, 1, 2);
            read(&mut receiver, 1, 2);
        }
        let (_, mut receiver) = log.split();
        assert_eq!(receiver.try_read(), None);
    }

    #[test]
    fn split_keeps_unread_record() {
        let mut log = LogBuffer::new();
        {
            let (sender, mut receiver) = log.split();
            send(&sender, 1, 2);
            send(&sender, 3, 4);
            read(&mut receiver, 1, 2);
        }
        {
            let (_, mut receiver) = log.split();
            read(&mut receiver, 3, 4);
        }
        let (_, mut receiver) = log.split();
        assert_eq!(receiver.try_read(), None);
    }

    #[test]
    fn concurrent_round_trip() {
        let mut log = LogBuffer::new();
        thread::scope(|scope| {
            let (sender, mut receiver) = log.split();
            for id in 1..=2u64 {
                let sender = sender;
                scope.spawn(move || {
                    for i in 1..=256u64 {
                        let a = (id << 32) | i;
                        while sender.try_write(Record { a, b: !a }) == Err(WriteError::Retry) {
                            thread::yield_now();
                        }
                    }
                });
            }
            let mut next = [0u64, 1, 1];
            let mut seen = 0;
            while seen < 512 {
                if let Some(record) = receiver.try_read() {
                    let id = record.a >> 32;
                    assert!(id == 1 || id == 2);
                    assert_eq!(record.a & 0xffff_ffff, next[id as usize]);
                    assert_eq!(record.b, !record.a);
                    next[id as usize] += 1;
                    seen += 1;
                } else {
                    thread::yield_now();
                }
            }
            assert_eq!(next, [0, 257, 257]);
        });
    }
}
