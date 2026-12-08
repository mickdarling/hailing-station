// Loaded only by the callback measurement test's child process.
#include <os/lock.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdatomic.h>
#include <stdint.h>

// libmalloc reports successful allocations through this process-local logger.
typedef void (*MallocLogger)(uint32_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uint32_t);
extern MallocLogger malloc_logger;

// The hooks can execute before a thread has allocated its local storage.
static _Atomic(pthread_t) measured_thread;
static uint32_t allocations;
static uint32_t acquisitions;
static MallocLogger previous_logger;

static bool measuring(void) {
    pthread_t thread = atomic_load_explicit(&measured_thread, memory_order_relaxed);
    return thread && thread == pthread_self();
}

static void log_malloc(uint32_t type, uintptr_t a, uintptr_t b, uintptr_t c,
                       uintptr_t result, uint32_t skip) {
    const uint32_t allocation = 2;
    if (measuring() && (type & allocation) && result != 0) ++allocations;
    if (previous_logger) previous_logger(type, a, b, c, result, skip);
}

void pathb_install_malloc_counter(void) {
    previous_logger = malloc_logger;
    malloc_logger = log_malloc;
}

void pathb_start_tap_measurement(void) {
    allocations = acquisitions = 0;
    atomic_store_explicit(&measured_thread, pthread_self(), memory_order_relaxed);
}

uint64_t pathb_end_tap_measurement(void) {
    atomic_store_explicit(&measured_thread, NULL, memory_order_relaxed);
    return (uint64_t)allocations << 32 | acquisitions;
}

static void count_unfair_lock(os_unfair_lock_t lock) {
    if (measuring()) ++acquisitions;
    os_unfair_lock_lock(lock);
}

static bool count_unfair_trylock(os_unfair_lock_t lock) {
    bool acquired = os_unfair_lock_trylock(lock);
    if (measuring() && acquired) ++acquisitions;
    return acquired;
}

static int count_mutex_lock(pthread_mutex_t *lock) {
    if (measuring()) ++acquisitions;
    return pthread_mutex_lock(lock);
}

static int count_mutex_trylock(pthread_mutex_t *lock) {
    int result = pthread_mutex_trylock(lock);
    if (measuring() && result == 0) ++acquisitions;
    return result;
}

__attribute__((used, section("__DATA,__interpose")))
static const void *lock_hooks[][2] = {
    {count_unfair_lock, os_unfair_lock_lock},
    {count_unfair_trylock, os_unfair_lock_trylock},
    {count_mutex_lock, pthread_mutex_lock},
    {count_mutex_trylock, pthread_mutex_trylock},
};
