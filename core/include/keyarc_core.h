#ifndef KEYARC_CORE_H
#define KEYARC_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct KeyArcCoreHandle KeyArcCoreHandle;

enum {
    KEYARC_OK = 0,
    KEYARC_EMPTY = 1,
    KEYARC_STALE = 2,
    KEYARC_FULL = 3,
    KEYARC_STOPPED = 4,
    KEYARC_BUFFER_TOO_SMALL = 5,
    KEYARC_INVALID = -1,
    KEYARC_STORAGE = -2,
    KEYARC_PLATFORM = -3
};

enum {
    KEYARC_INPUT_KEY = 1,
    KEYARC_INPUT_BUTTON = 2,
    KEYARC_INPUT_MOVE = 3,
    KEYARC_INPUT_WHEEL = 4
};

/* Keyboard a/b are usage page/usage ID; flags are up=0/down=1/repeat=2.
 * Button a is 1..5, b is zero, flags are up=0/down=1. Move and wheel a/b
 * are the two signed axes. Move has flags zero. Wheel uses 120 units per
 * notch with flags=0 for unclassified or continuous scrolling, flags=1
 * for a confirmed mouse wheel. Other wheel flags are invalid. Epoch and
 * generation identify exactly one capture lease. */
typedef struct {
    uint64_t generation;
    uint32_t epoch;
    uint16_t tag;
    uint16_t flags;
    int32_t a;
    int32_t b;
} KeyArcKvmInput;

enum {
    KEYARC_ACTION_PREPARE_RECEIVER = 1,
    KEYARC_ACTION_ACQUIRE_CAPTURE = 2,
    KEYARC_ACTION_RESTORE_CAPTURE = 3,
    KEYARC_ACTION_INJECT = 4,
    KEYARC_ACTION_RELEASE = 5,
    KEYARC_ACTION_RECEIVE_EDGES = 6,
    KEYARC_ACTION_RECEIVING = 7,
    KEYARC_EVENT_PAIR_PROMPT = 100,
    KEYARC_EVENT_PAIR_CLOSED = 101,
    KEYARC_EVENT_COMPLETE = 102,
    KEYARC_EVENT_SNAPSHOT = 103
};

/* Prepare receiver: a/b/c are edge, normalized position, screen generation
 * (read c as uint32_t). Inject/release: c is the input tag, a/b/flags are
 * the corresponding input fields. Restore capture: a is normalized return
 * position, or -1 for the entry display center. Tag 2: a is the remaining lease budget
 * in ms at poll time. It can carry a JSON peer UUID
 * for an adjacent-device handoff. Tag 3 can carry a JSON display destination,
 * and tag 6 carries the negotiated array of edge/span pairs. Tag 7 reports
 * receiving generation (zero ends observation), no ack. Tags >= 100
 * carry UTF-8 JSON. */
typedef struct {
    uint64_t generation;
    uint64_t action_id;
    uint64_t request_id;
    uint32_t epoch;
    uint16_t tag;
    uint16_t flags;
    int32_t a;
    int32_t b;
    int32_t c;
    uint32_t reserved;
} KeyArcKvmAction;

/* tag 0 acknowledges an exact action; flags bit 0 is success.
 * tag 1 reports readiness: generation/action_id/epoch are zero, screen_gen
 * identifies the display configuration, flags bits 0/1 are receive/capture ready.
 * tag 2 requests local yield with the observed receiving generation only.
 * Acknowledgements use screen_gen = 0. Reserved is always zero. */
typedef struct {
    uint64_t generation;
    uint64_t action_id;
    uint32_t epoch;
    uint32_t screen_gen;
    uint16_t flags;
    uint16_t tag;
    uint32_t reserved;
} KeyArcKvmPlatformResult;

#ifdef __cplusplus
#define KEYARC_ASSERT static_assert
#else
#define KEYARC_ASSERT _Static_assert
#endif
KEYARC_ASSERT(sizeof(KeyArcKvmInput) == 24, "Input ABI size");
KEYARC_ASSERT(offsetof(KeyArcKvmInput, a) == 16, "Input ABI data offset");
KEYARC_ASSERT(sizeof(KeyArcKvmAction) == 48, "Action ABI size");
KEYARC_ASSERT(offsetof(KeyArcKvmAction, tag) == 28, "Action ABI tag offset");
KEYARC_ASSERT(sizeof(KeyArcKvmPlatformResult) == 32, "Platform result ABI size");
KEYARC_ASSERT(offsetof(KeyArcKvmPlatformResult, flags) == 24, "Platform result ABI flags offset");
#undef KEYARC_ASSERT

uint32_t keyarc_core_abi_version(void);

/* Encode a fresh identity into a caller-owned UTF-8 buffer (4 KiB suffices
 * for the v1 P-256 identity). Clear the buffer after secure storage. */
int32_t keyarc_core_generate_identity(uint8_t *buffer, size_t capacity, size_t *length);

/* Apple physical keyboard layouts: ANSI=0, ISO=1, JIS=2. Zero is unmapped. */
uint16_t keyarc_core_mac_hid(uint16_t keycode, uint8_t layout);
/* The reverse mapping returns UINT16_MAX for an unmapped usage. */
uint16_t keyarc_core_hid_mac(uint16_t usage, uint8_t layout);

/* An empty input creates a disabled ephemeral instance for smoke tests.
 * Production hosts supply UTF-8 JSON with config, configPath (optional),
 * trustPath, certificateDer and privateKeyPkcs8 (byte arrays from the host
 * credential store), and optional bindAddress. The host owns all pointers
 * and clears its credential buffer after this call. */
int32_t keyarc_core_create(const uint8_t *config, size_t length, KeyArcCoreHandle **out_handle);

/* Start/stop from a control thread. Stop may wait for platform release;
 * keep the host's action poller available until stop returns. */
int32_t keyarc_core_start(KeyArcCoreHandle *handle);
int32_t keyarc_core_stop(KeyArcCoreHandle *handle);

/* One capture producer per instance. This call does not allocate, lock, or
 * call the OS. FULL invalidates the live capture and requests rollback. */
int32_t keyarc_core_try_push_input(KeyArcCoreHandle *handle, const KeyArcKvmInput *input);

/* Commands are UTF-8 JSON objects, e.g. {"cmd":"status"}. request_id is a
 * nonzero correlation ID. Submission acknowledges enqueueing only. */
/* Host-only JSON commands supplement readiness: platform_screen carries the
 * ScreenInfo for screen_gen, and platform_edge carries generation, epoch,
 * edge and position for the currently receiving lease. */
int32_t keyarc_core_command(KeyArcCoreHandle *handle, uint64_t request_id,
                            const uint8_t *data, size_t length);

/* One poller per instance. Use the reported required bytes on SMALL; the
 * retained item is available on the next call unless invalidated by a
 * generation change. Safety actions may arrive first. No trailing NUL. */
int32_t keyarc_core_poll(KeyArcCoreHandle *handle, KeyArcKvmAction *action,
                         uint8_t *buffer, size_t capacity, size_t *required);

int32_t keyarc_core_platform_result(KeyArcCoreHandle *handle,
                                    const KeyArcKvmPlatformResult *result);

/* After stop, when all host references/callbacks are quiescent. */
int32_t keyarc_core_destroy(KeyArcCoreHandle *handle);

#ifdef __cplusplus
}
#endif

#endif
