#include "mpsc_log.h"

#include <limits.h>

static uint64_t slot_of(uint64_t ticket)
{
    return ticket % MPSC_CAPACITY;
}

bool mpsc_init(mpsc_log *log)
{
    atomic_init(&log->tail, 0);
    log->head = 0;
    for (uint64_t i = 0; i < MPSC_CAPACITY; i++) {
        atomic_init(&log->slots[i].seq, i);
        log->slots[i].record = (mpsc_record){0, 0};
    }
    if (!atomic_is_lock_free(&log->tail)) {
        return false;
    }
    for (uint64_t i = 0; i < MPSC_CAPACITY; i++) {
        if (!atomic_is_lock_free(&log->slots[i].seq)) {
            return false;
        }
    }
    return true;
}

/* Reserves a ticket only after observing this slot is at the matching
   generation.  The successful CAS, not the generation observation, owns the
   slot. */
static bool reserve(mpsc_log *log, uint64_t *ticket)
{
    uint64_t t = atomic_load_explicit(&log->tail, memory_order_relaxed);
    if (t > UINT64_MAX - MPSC_CAPACITY) {
        return false;
    }
    if (atomic_load_explicit(&log->slots[slot_of(t)].seq,
                             memory_order_acquire) != t) {
        return false;
    }
    uint64_t expected = t;
    if (!atomic_compare_exchange_strong_explicit(&log->tail, &expected, t + 1,
                                                  memory_order_relaxed,
                                                  memory_order_relaxed)) {
        return false;
    }
    *ticket = t;
    return true;
}

static void publish(mpsc_log *log, uint64_t ticket, mpsc_record value)
{
    mpsc_slot *slot = &log->slots[slot_of(ticket)];
    slot->record = value;
    atomic_store_explicit(&slot->seq, ticket + 1, memory_order_release);
}

mpsc_write_result mpsc_try_write(mpsc_log *log, mpsc_record value)
{
    uint64_t ticket;
    if (!reserve(log, &ticket)) {
        uint64_t t = atomic_load_explicit(&log->tail, memory_order_relaxed);
        return t >= UINT64_MAX - MPSC_CAPACITY + 1 ? MPSC_EXHAUSTED : MPSC_RETRY;
    }
    publish(log, ticket, value);
    return MPSC_OK;
}

bool mpsc_try_read(mpsc_log *log, mpsc_record *out)
{
    uint64_t head = log->head;
    if (head > UINT64_MAX - MPSC_CAPACITY) {
        return false;
    }
    mpsc_slot *slot = &log->slots[slot_of(head)];
    if (atomic_load_explicit(&slot->seq, memory_order_acquire) != head + 1) {
        return false;
    }
    mpsc_record value = slot->record;
    atomic_store_explicit(&slot->seq, head + MPSC_CAPACITY,
                          memory_order_release);
    log->head = head + 1;
    *out = value;
    return true;
}

bool mpsc_test_reserve(mpsc_log *log, mpsc_record value, uint64_t *ticket)
{
    (void)value;
    return reserve(log, ticket);
}

void mpsc_test_publish(mpsc_log *log, uint64_t ticket, mpsc_record value)
{
    publish(log, ticket, value);
}

void mpsc_test_snapshot(mpsc_log *log, mpsc_record last, uint64_t *out)
{
    out[0] = log->head;
    out[1] = atomic_load_explicit(&log->tail, memory_order_relaxed);
    out[2] = atomic_load_explicit(&log->slots[0].seq, memory_order_relaxed);
    out[3] = atomic_load_explicit(&log->slots[1].seq, memory_order_relaxed);
    out[4] = last.a;
    out[5] = last.b;
}
