#include "mpsc_log.h"

#include <assert.h>
#include <inttypes.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <sched.h>

#define N 256

struct producer_arg {
    mpsc_log *log;
    uint64_t id;
};

static void *producer_main(void *raw)
{
    struct producer_arg *arg = raw;
    for (uint64_t i = 1; i <= N; i++) {
        uint64_t a = (arg->id << 32) | i;
        mpsc_record record = {a, ~a};
        while (mpsc_try_write(arg->log, record) == MPSC_RETRY) {
            sched_yield();
        }
    }
    return NULL;
}

static void expect_full_then_retry(void)
{
    mpsc_log log;
    mpsc_record out;
    assert(mpsc_init(&log));
    assert(!mpsc_try_read(&log, &out));
    assert(mpsc_try_write(&log, (mpsc_record){7, 8}) == MPSC_OK);
    assert(mpsc_try_write(&log, (mpsc_record){9, 10}) == MPSC_OK);
    assert(mpsc_try_write(&log, (mpsc_record){11, 12}) == MPSC_RETRY);
    assert(mpsc_try_read(&log, &out) && out.a == 7 && out.b == 8);
    assert(mpsc_try_write(&log, (mpsc_record){11, 12}) == MPSC_OK);
    assert(mpsc_try_read(&log, &out) && out.a == 9 && out.b == 10);
    assert(mpsc_try_read(&log, &out) && out.a == 11 && out.b == 12);
    assert(!mpsc_try_read(&log, &out));
}

#define PRINT_SNAP(n) do { \
        mpsc_test_snapshot(&log, last, snap); \
        printf("<<" #n ",%" PRIu64 ",%" PRIu64 ",%" PRIu64 ",%" PRIu64 ",%" PRIu64 ",%" PRIu64 ">>\n", \
               snap[0], snap[1], snap[2], snap[3], snap[4], snap[5]); \
    } while (0)
static void expect_paused_producer_replay(void)
{
    mpsc_log log;
    mpsc_record out, last = {0, 0};
    uint64_t ticket, snap[6];
    assert(mpsc_init(&log));
    assert(mpsc_test_reserve(&log, (mpsc_record){1, 1}, &ticket));
    assert(ticket == 0);
    assert(mpsc_try_write(&log, (mpsc_record){3, 3}) == MPSC_OK);
    PRINT_SNAP(9);
    assert(!mpsc_try_read(&log, &out));
    PRINT_SNAP(10);
    mpsc_test_publish(&log, ticket, (mpsc_record){1, 1});
    PRINT_SNAP(13);
    assert(mpsc_try_read(&log, &out) && out.a == 1 && out.b == 1);
    last = out;
    PRINT_SNAP(17);
    assert(mpsc_try_write(&log, (mpsc_record){2, 2}) == MPSC_OK);
    PRINT_SNAP(23);
    assert(mpsc_try_read(&log, &out) && out.a == 3 && out.b == 3);
    last = out;
    PRINT_SNAP(27);
    assert(mpsc_try_write(&log, (mpsc_record){4, 4}) == MPSC_OK);
    PRINT_SNAP(33);
    assert(mpsc_try_read(&log, &out) && out.a == 2 && out.b == 2);
    last = out;
    PRINT_SNAP(37);
    assert(mpsc_try_read(&log, &out) && out.a == 4 && out.b == 4);
    last = out;
    PRINT_SNAP(41);
}

static void expect_distinct_fields(void)
{
    mpsc_log log;
    mpsc_record out;
    assert(mpsc_init(&log));
    assert(mpsc_try_write(&log, (mpsc_record){0, 42}) == MPSC_OK);
    assert(mpsc_try_read(&log, &out) && out.a == 0 && out.b == 42);
}

static void expect_u64_boundary(void)
{
    mpsc_log log;
    mpsc_record out;
    const uint64_t last = UINT64_MAX - 2;
    assert(mpsc_init(&log));
    log.head = last;
    atomic_init(&log.tail, last);
    atomic_init(&log.slots[0].seq, last + 1);
    atomic_init(&log.slots[1].seq, last);
    assert(mpsc_try_write(&log, (mpsc_record){5, 6}) == MPSC_OK);
    assert(mpsc_try_write(&log, (mpsc_record){7, 8}) == MPSC_EXHAUSTED);
    assert(mpsc_try_read(&log, &out) && out.a == 5 && out.b == 6);
    assert(!mpsc_try_read(&log, &out));
}

static void expect_concurrent_round_trip(void)
{
    mpsc_log log;
    assert(mpsc_init(&log));
    struct producer_arg args[2] = {{&log, 1}, {&log, 2}};
    pthread_t threads[2];
    for (int i = 0; i < 2; i++) {
        assert(pthread_create(&threads[i], NULL, producer_main, &args[i]) == 0);
    }
    uint64_t next[3] = {0, 1, 1};
    mpsc_record out;
    uint64_t seen = 0;
    while (seen < 2 * N) {
        if (!mpsc_try_read(&log, &out)) {
            sched_yield();
            continue;
        }
        uint64_t id = out.a >> 32;
        uint64_t ordinal = out.a & 0xffffffffu;
        assert(id == 1 || id == 2);
        assert(ordinal == next[id]);
        assert(out.b == ~out.a);
        next[id]++;
        seen++;
    }
    for (int i = 0; i < 2; i++) {
        assert(pthread_join(threads[i], NULL) == 0);
    }
    assert(next[1] == N + 1 && next[2] == N + 1);
    assert(!mpsc_try_read(&log, &out));
}

int main(void)
{
    expect_full_then_retry();
    expect_distinct_fields();
    expect_paused_producer_replay();
    expect_u64_boundary();
    expect_concurrent_round_trip();
    puts("c-ok");
    return 0;
}
