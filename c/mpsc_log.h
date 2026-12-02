#ifndef MPSC_LOG_H
#define MPSC_LOG_H

#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>

#define MPSC_CAPACITY 2

typedef struct {
    uint64_t a;
    uint64_t b;
} mpsc_record;

typedef enum {
    MPSC_OK,
    MPSC_RETRY,
    MPSC_EXHAUSTED
} mpsc_write_result;

typedef struct {
    _Atomic uint64_t seq;
    mpsc_record record;
} mpsc_slot;

typedef struct {
    _Atomic uint64_t tail;
    uint64_t head;
    mpsc_slot slots[MPSC_CAPACITY];
} mpsc_log;

bool mpsc_init(mpsc_log *log);
mpsc_write_result mpsc_try_write(mpsc_log *log, mpsc_record value);
bool mpsc_try_read(mpsc_log *log, mpsc_record *out);

/* Test-only: reserve a ticket without publishing the record. */
bool mpsc_test_reserve(mpsc_log *log, mpsc_record value, uint64_t *ticket);
void mpsc_test_publish(mpsc_log *log, uint64_t ticket, mpsc_record value);
void mpsc_test_snapshot(mpsc_log *log, mpsc_record last, uint64_t *out);

#endif
