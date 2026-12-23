#ifndef PRISM_ATOMICS_H
#define PRISM_ATOMICS_H

#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

typedef struct {
    _Atomic(int64_t) value;
} PrismAtomicInt64;

typedef struct {
    _Atomic(uint64_t) value;
} PrismAtomicUInt64;

/* 128-byte cache-line-padded atomic state grouped by contention domain for Apple Silicon.
 * Uses explicit byte padding (instead of `_Alignas`) so Swift imports the struct directly;
 * runtime 128-byte alignment is enforced by `posix_memalign` in `prism_ring_atomics_alloc`. */
typedef struct {
    /* Producer-hot cache line (offset 0) */
    PrismAtomicInt64 writeHead;
    PrismAtomicInt64 writeReserveHead;
    PrismAtomicInt64 trimHead;
    PrismAtomicInt64 lastWriteFrames;
    /* Bit pattern of a double: host time (s) at which frame 0 would have been captured. */
    PrismAtomicUInt64 captureAnchorBits;
    uint8_t _padProducer[88];

    /* Consumer-hot cache line (offset 128) */
    PrismAtomicInt64 readHead;
    PrismAtomicInt64 activeReadFloor;
    PrismAtomicInt64 maxObservedQuantum;
    /* Bit pattern of a double: capture-to-output delay (s) of the latest read. */
    PrismAtomicUInt64 soundLatencyBits;
    uint8_t _padConsumer[96];

    /* Control & diagnostics cache line (offset 256) */
    PrismAtomicInt64 clearFloor;
    PrismAtomicUInt64 clearEpoch;
    PrismAtomicInt64 extraDelay;
    PrismAtomicUInt64 delayIncreaseEpoch;
    PrismAtomicUInt64 underrunTotal;
    PrismAtomicUInt64 driftDropTotal;
    PrismAtomicUInt64 rewindTotal;
    PrismAtomicUInt64 overflowTotal;
    PrismAtomicUInt64 underrunBase;
    PrismAtomicUInt64 driftDropBase;
    PrismAtomicUInt64 rewindBase;
    PrismAtomicUInt64 overflowBase;
    PrismAtomicInt64 targetClampFrames;
    PrismAtomicInt64 maxClampFrames;
    /* 1 at 44.1/48 kHz, 2 at 88.2/96 kHz, 4 at 176.4/192 kHz, ... */
    PrismAtomicInt64 rateScale;
    uint8_t _padControl[8];
} PrismRingAtomics;

_Static_assert(sizeof(PrismAtomicInt64) == 8, "PrismAtomicInt64 must be 8 bytes");
_Static_assert(sizeof(PrismAtomicUInt64) == 8, "PrismAtomicUInt64 must be 8 bytes");
_Static_assert(offsetof(PrismRingAtomics, readHead) == 128, "Consumer line must start at 128");
_Static_assert(offsetof(PrismRingAtomics, clearFloor) == 256, "Control line must start at 256");
_Static_assert(offsetof(PrismRingAtomics, targetClampFrames) == 352, "Adaptive targets must start at 352");
_Static_assert(sizeof(PrismRingAtomics) == 384, "PrismRingAtomics must be 384 bytes");

static inline void prism_atomic_i64_init(PrismAtomicInt64 *a, int64_t v) {
    atomic_init(&a->value, v);
}

static inline int64_t prism_atomic_i64_load_acquire(const PrismAtomicInt64 *a) {
    return atomic_load_explicit(&a->value, memory_order_acquire);
}

static inline int64_t prism_atomic_i64_load_relaxed(const PrismAtomicInt64 *a) {
    return atomic_load_explicit(&a->value, memory_order_relaxed);
}

static inline int64_t prism_atomic_i64_load_seq_cst(const PrismAtomicInt64 *a) {
    return atomic_load_explicit(&a->value, memory_order_seq_cst);
}

static inline void prism_atomic_i64_store_release(PrismAtomicInt64 *a, int64_t v) {
    atomic_store_explicit(&a->value, v, memory_order_release);
}

static inline void prism_atomic_i64_store_seq_cst(PrismAtomicInt64 *a, int64_t v) {
    atomic_store_explicit(&a->value, v, memory_order_seq_cst);
}

static inline int64_t prism_atomic_i64_fetch_max_acq_rel(PrismAtomicInt64 *a, int64_t candidate) {
    int64_t cur = atomic_load_explicit(&a->value, memory_order_acquire);
    while (candidate > cur) {
        if (atomic_compare_exchange_weak_explicit(
                &a->value, &cur, candidate, memory_order_acq_rel, memory_order_acquire)) {
            return cur;
        }
    }
    return cur;
}

static inline void prism_atomic_u64_init(PrismAtomicUInt64 *a, uint64_t v) {
    atomic_init(&a->value, v);
}

static inline uint64_t prism_atomic_u64_load_acquire(const PrismAtomicUInt64 *a) {
    return atomic_load_explicit(&a->value, memory_order_acquire);
}

static inline void prism_atomic_u64_store_release(PrismAtomicUInt64 *a, uint64_t v) {
    atomic_store_explicit(&a->value, v, memory_order_release);
}

static inline uint64_t prism_atomic_u64_fetch_add_acq_rel(PrismAtomicUInt64 *a, uint64_t delta) {
    return atomic_fetch_add_explicit(&a->value, delta, memory_order_acq_rel);
}

static inline int64_t prism_ring_load_target_clamp_acquire(const PrismRingAtomics *s) {
    return atomic_load_explicit(&s->targetClampFrames.value, memory_order_acquire);
}

static inline void prism_ring_store_target_clamp_release(PrismRingAtomics *s, int64_t frames) {
    atomic_store_explicit(&s->targetClampFrames.value, frames, memory_order_release);
}

static inline int64_t prism_ring_load_max_clamp_acquire(const PrismRingAtomics *s) {
    return atomic_load_explicit(&s->maxClampFrames.value, memory_order_acquire);
}

static inline void prism_ring_store_max_clamp_release(PrismRingAtomics *s, int64_t frames) {
    atomic_store_explicit(&s->maxClampFrames.value, frames, memory_order_release);
}

static inline void prism_ring_atomics_init(PrismRingAtomics *s) {
    prism_atomic_i64_init(&s->writeHead, 0);
    prism_atomic_i64_init(&s->writeReserveHead, 0);
    prism_atomic_i64_init(&s->trimHead, 0);
    prism_atomic_i64_init(&s->lastWriteFrames, 0);
    prism_atomic_u64_init(&s->captureAnchorBits, 0);
    prism_atomic_u64_init(&s->soundLatencyBits, 0);
    prism_atomic_i64_init(&s->rateScale, 1);
    prism_atomic_i64_init(&s->readHead, 0);
    prism_atomic_i64_init(&s->activeReadFloor, INT64_MAX);
    prism_atomic_i64_init(&s->maxObservedQuantum, 0);
    prism_atomic_i64_init(&s->clearFloor, 0);
    prism_atomic_u64_init(&s->clearEpoch, 0);
    prism_atomic_i64_init(&s->extraDelay, 0);
    prism_atomic_u64_init(&s->delayIncreaseEpoch, 0);
    prism_atomic_u64_init(&s->underrunTotal, 0);
    prism_atomic_u64_init(&s->driftDropTotal, 0);
    prism_atomic_u64_init(&s->rewindTotal, 0);
    prism_atomic_u64_init(&s->overflowTotal, 0);
    prism_atomic_u64_init(&s->underrunBase, 0);
    prism_atomic_u64_init(&s->driftDropBase, 0);
    prism_atomic_u64_init(&s->rewindBase, 0);
    prism_atomic_u64_init(&s->overflowBase, 0);
    prism_atomic_i64_init(&s->targetClampFrames, 0);
    prism_atomic_i64_init(&s->maxClampFrames, 0);
}

static inline PrismRingAtomics *prism_ring_atomics_alloc(void) {
    void *ptr = NULL;
    if (posix_memalign(&ptr, 128, sizeof(PrismRingAtomics)) != 0 || ptr == NULL) {
        abort();
    }
    PrismRingAtomics *s = (PrismRingAtomics *)ptr;
    prism_ring_atomics_init(s);
    return s;
}

static inline void prism_ring_atomics_free(PrismRingAtomics *s) {
    free(s);
}

#endif /* PRISM_ATOMICS_H */
