/* Negative control: release/acquire is replaced by a relaxed flag store. */
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>

static _Atomic unsigned ready = 0;
static uint64_t payload = 0;

static void *writer(void *unused)
{
    (void)unused;
    payload = 42;
    atomic_store_explicit(&ready, 1, memory_order_relaxed);
    return NULL;
}

static void *reader(void *unused)
{
    (void)unused;
    if (atomic_load_explicit(&ready, memory_order_acquire) == 1) {
        assert(payload == 42);
    }
    return NULL;
}

int main(void)
{
    pthread_t w, r;
    assert(pthread_create(&w, NULL, writer, NULL) == 0);
    assert(pthread_create(&r, NULL, reader, NULL) == 0);
    assert(pthread_join(w, NULL) == 0);
    assert(pthread_join(r, NULL) == 0);
    return 0;
}
