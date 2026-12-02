/*
 * Bounded C11 harness for GenMC under RC11.
 * The implementation is included directly so GenMC sees one LLVM module.
 * Consumer state is thread-local to shrink the state space.
 */
#include "mpsc_log.c"

#include <assert.h>
#include <genmc.h>

#define RECORDS_PER_PRODUCER 2

#define TOTAL_RECORDS (2 * RECORDS_PER_PRODUCER)

static mpsc_log q;

struct producer_arg {
    uint64_t id;
};

static void *producer(void *raw)
{
    const struct producer_arg *arg = raw;
    for (uint64_t k = 1; k <= RECORDS_PER_PRODUCER; k++) {
        uint64_t value = (arg->id << 32) | k;
        mpsc_record record = {value, ~value};
        for (;;) {
            mpsc_write_result result = mpsc_try_write(&q, record);
            if (result == MPSC_OK) {
                break;
            }
            assert(result == MPSC_RETRY);
        }
    }
    return NULL;
}

static void *consumer(void *unused)
{
    (void)unused;
    uint64_t got[TOTAL_RECORDS];
    int n = 0;
    uint64_t next[3] = {0, 1, 1};

    while (n < TOTAL_RECORDS) {
        mpsc_record record;
        if (!mpsc_try_read(&q, &record)) {
            continue;
        }
        assert(record.b == ~record.a);
        uint64_t id = record.a >> 32;
        uint64_t ordinal = record.a & 0xffffffffu;
        assert(id == 1 || id == 2);
        assert(ordinal >= 1 && ordinal <= RECORDS_PER_PRODUCER);
        assert(ordinal == next[id]);
        next[id]++;
        for (int i = 0; i < n; i++) {
            assert((got[i] >> 32) != id || (got[i] & 0xffffffffu) != ordinal);
        }
        got[n++] = record.a;
    }
    return NULL;
}

int main(void)
{
    struct producer_arg a1 = {1};
    struct producer_arg a2 = {2};
    __VERIFIER_thread_t p1, p2, c;

    /* The lock-free probe is a platform property, not part of the protocol. */
    atomic_init(&q.tail, 0);
    q.head = 0;
    for (uint64_t i = 0; i < MPSC_CAPACITY; i++) {
        atomic_init(&q.slots[i].seq, i);
        q.slots[i].record = (mpsc_record){0, 0};
    }

    p1 = __VERIFIER_spawn(producer, &a1);
    p2 = __VERIFIER_spawn(producer, &a2);
    c = __VERIFIER_spawn(consumer, NULL);
    __VERIFIER_join(p1);
    __VERIFIER_join(p2);
    __VERIFIER_join(c);
    return 0;
}
