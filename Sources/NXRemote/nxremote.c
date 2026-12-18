// NXRemote: loaded into a game's dmhost through DYLD_INSERT_LIBRARIES.
// - NXL_REMOTE_SOCK: it listens on that Unix datagram socket and feeds controllers the launcher reads (a stream client's,
//   or the Mac's SDL / Flydigi pads), their motion and touches straight into the host's input paths (dm_pad_set_player /
//   dm_pad_players / dm_motion_set / dm_touch_set, exported by every nxnative dmhost).
// - NXL_RUMBLE_SOCK: the game's rumble for the players it drives goes back to the launcher there (NXR_RUMBLE), for the
//   controllers it reads (a Flydigi's vendor protocol, SDL): nxnative hands a player's vibration to a sink of ours instead
//   of Core Haptics (dm_haptics_apple_set_sink, made for its own Switch 2 and HID pads), with its Rumble strength and
//   cutoff applied, and silence when the game loses focus. A player another controller already rumbles for is left alone.
// - NXL_SWAP_FACE=1: the Mac's own Xbox / PlayStation controllers press the Switch button their labels name. dmhost
//   maps GameController pads by position (dm_pad_face in nxnative's pad_apple.h: buttonB, on the right, is Switch A),
//   with no setting to change it, so GCExtendedGamepad's buttonA/B and buttonX/Y getters trade places here for every pad
//   dmhost reads by position. Switch Pro Controllers and Joy-Cons, which dmhost reads by label, keep theirs.
// Nothing happens in a process that lacks those symbols (nxnative, the launcher itself).
#include "nxremote.h"
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <errno.h>
#include <mach-o/dyld.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

typedef struct { uint32_t id; float x, y; } dm_touch;
typedef void (*pad_set_player_fn)(int, uint64_t, int32_t, int32_t, int32_t, int32_t);
typedef void (*pad_players_fn)(uint32_t);
typedef void (*touch_set_fn)(const dm_touch *, int);
typedef void (*motion_set_fn)(int, const float[3], const float[3]);
typedef void (*motion_clear_fn)(int);

static pad_set_player_fn g_pad_set_player;
static pad_players_fn g_pad_players;
static touch_set_fn g_touch_set;
static motion_set_fn g_motion_set;
static motion_clear_fn g_motion_clear;
static uint32_t g_mask = 1;
static uint32_t g_driven;   // players the launcher's pads have driven (serve thread)

// MARK: rumble back to the launcher

// nxnative's hle_haptics.h, as dm_haptics_apple_set_sink hands a player's state over
typedef struct { float amplitude_low, frequency_low, amplitude_high, frequency_high; } dm_vibration;
typedef struct { int player; uint64_t epoch; dm_vibration motor[2]; } dm_haptic_state;
typedef void (*haptic_sink_fn)(const dm_haptic_state *);
typedef void (*set_sink_fn)(int, haptic_sink_fn);
typedef int (*haptics_enabled_fn)(void);
typedef uint32_t (*haptics_available_fn)(void);

static set_sink_fn g_set_sink;
static haptics_enabled_fn g_haptics_enabled;
static haptics_available_fn g_haptics_available;
static int g_rumble_fd = -1;
static struct sockaddr_un g_rumble_addr;
static uint32_t g_sunk;   // players whose rumble comes here (serve thread)
static pthread_mutex_t g_rumble_lock = PTHREAD_MUTEX_INITIALIZER;
static float g_rumble[8][2];   // the last strong, weak per player (g_rumble_lock)

static float unit(float x) { return x > 0 ? (x < 1 ? x : 1) : 0; }   // NaN too gives 0

static void rumble_send(int p, float strong, float weak) {
    nxr_rumble m = {{NXR_MAGIC, NXR_RUMBLE, (uint8_t)p, 0}, strong, weak};
    sendto(g_rumble_fd, &m, sizeof m, MSG_DONTWAIT, (const struct sockaddr *)&g_rumble_addr, sizeof g_rumble_addr);
}

// On nxnative's rumble queue: two motors, as its own two-motor routes mix them (haptics_apple.m erm_mix_f).
static void rumble_sink(const dm_haptic_state *s) {
    if (!s || s->player < 0 || s->player >= 8) return;
    const dm_vibration *l = &s->motor[0], *r = &s->motor[1];
    float strong = unit(0.85f * l->amplitude_low + 0.15f * r->amplitude_low);
    float weak = unit(0.15f * l->amplitude_high + 0.85f * r->amplitude_high);
    pthread_mutex_lock(&g_rumble_lock);
    int same = g_rumble[s->player][0] == strong && g_rumble[s->player][1] == weak;
    g_rumble[s->player][0] = strong; g_rumble[s->player][1] = weak;
    if (!same) rumble_send(s->player, strong, weak);
    pthread_mutex_unlock(&g_rumble_lock);
}

// Every 200 ms on the serve thread: a sink for each player the launcher drives, once nxnative's haptics run (their queue
// starts at launch, after this library's constructor), and again after something took it away (⌘⇧P reassigns players and
// clears every sink); a held rumble said again, so a lost silence cannot leave a controller rumbling (the launcher lets
// one go that it has not heard of for a second).
static void rumble_maintain(void) {
    if (g_rumble_fd < 0 || !g_haptics_enabled()) return;   // not started yet, or rumble is off
    uint32_t available = g_haptics_available();
    for (int p = 0; p < 8; p++) {
        uint32_t bit = 1u << p;
        if (!(g_driven & bit) || (available & bit)) continue;   // not ours to drive, or in place (ours or a controller's)
        g_set_sink(p, rumble_sink);
        if (!(g_sunk & bit)) fprintf(stderr, "[nxremote] player %d's rumble goes to the launcher\n", p + 1);
        g_sunk |= bit;
    }
    pthread_mutex_lock(&g_rumble_lock);
    for (int p = 0; p < 8; p++)
        if ((g_sunk >> p & 1) && (g_rumble[p][0] > 0 || g_rumble[p][1] > 0)) rumble_send(p, g_rumble[p][0], g_rumble[p][1]);
    pthread_mutex_unlock(&g_rumble_lock);
}

static uint64_t now_ms(void) {
    struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000 + (uint64_t)t.tv_nsec / 1000000;
}

static void rumble_start(const char *path) {
    g_set_sink = (set_sink_fn)dlsym(RTLD_DEFAULT, "dm_haptics_apple_set_sink");
    g_haptics_enabled = (haptics_enabled_fn)dlsym(RTLD_DEFAULT, "dm_haptics_enabled");
    g_haptics_available = (haptics_available_fn)dlsym(RTLD_DEFAULT, "dm_haptics_available");
    if (!g_set_sink || !g_haptics_enabled || !g_haptics_available) {
        fprintf(stderr, "[nxremote] this nxnative has no rumble sink: controllers read by the launcher do not rumble\n");
        return;
    }
    if (strlen(path) >= sizeof g_rumble_addr.sun_path) return;
    int fd = socket(AF_UNIX, SOCK_DGRAM, 0);
    if (fd < 0) return;
    g_rumble_addr.sun_family = AF_UNIX;
    strcpy(g_rumble_addr.sun_path, path);
    g_rumble_fd = fd;
}

static void handle(const uint8_t *buf, ssize_t n) {
    if (n < (ssize_t)sizeof(nxr_header)) return;
    const nxr_header *h = (const nxr_header *)buf;
    if (h->magic != NXR_MAGIC) return;
    switch (h->type) {
    case NXR_PAD: {
        if (n < (ssize_t)sizeof(nxr_pad)) return;
        const nxr_pad *p = (const nxr_pad *)buf;
        if (p->h.player >= 8) return;
        g_driven |= 1u << p->h.player;
        uint32_t mask = g_mask | (1u << p->h.player);
        if (mask != g_mask && g_pad_players) { g_mask = mask; g_pad_players(mask); }
        g_pad_set_player(p->h.player, p->buttons, p->lx, p->ly, p->rx, p->ry);
        break;
    }
    case NXR_PLAYERS: {
        if (n < (ssize_t)sizeof(nxr_players)) return;
        const nxr_players *p = (const nxr_players *)buf;
        g_mask = p->mask | 1u;
        if (g_pad_players) g_pad_players(g_mask);
        break;
    }
    case NXR_TOUCH: {
        if (n < (ssize_t)sizeof(nxr_touch) || !g_touch_set) return;
        const nxr_touch *t = (const nxr_touch *)buf;
        int count = t->h.count > NXR_MAX_TOUCHES ? NXR_MAX_TOUCHES : t->h.count;
        dm_touch pts[NXR_MAX_TOUCHES];
        for (int i = 0; i < count; i++) { pts[i].id = t->points[i].id; pts[i].x = t->points[i].x; pts[i].y = t->points[i].y; }
        g_touch_set(count ? pts : NULL, count);
        break;
    }
    case NXR_MOTION: {
        if (n < (ssize_t)sizeof(nxr_motion) || !g_motion_set) return;
        const nxr_motion *m = (const nxr_motion *)buf;
        if (m->h.player >= 8) return;
        g_motion_set(m->h.player, m->acc, m->rot);
        break;
    }
    case NXR_RESET:
        for (int p = 0; p < 8; p++) { g_pad_set_player(p, 0, 0, 0, 0, 0); if (g_motion_clear) g_motion_clear(p); }
        if (g_touch_set) g_touch_set(NULL, 0);
        break;
    }
}

// MARK: face buttons by label

static IMP g_face[4];   // GCExtendedGamepad's own buttonA, buttonB, buttonX, buttonY
static SEL g_face_sel[4];
static int g_swapped;

// As nxnative's dm_pad_labelled: the pads dmhost reads by their labels already.
static int labelled(id pad) {
    id controller = ((id (*)(id, SEL))objc_msgSend)(pad, sel_registerName("controller"));
    if (!controller) return 0;
    CFStringRef k = (CFStringRef)((id (*)(id, SEL))objc_msgSend)(controller, sel_registerName("productCategory"));
    if (!k) return 0;
    return CFStringCompare(k, CFSTR("Switch Pro Controller"), 0) == kCFCompareEqualTo
        || CFStringFind(k, CFSTR("Joy-Con"), 0).location != kCFNotFound;
}

static id face(id self, int own, int other) {
    int i = labelled(self) ? own : other;
    return ((id (*)(id, SEL))g_face[i])(self, g_face_sel[i]);
}
static id face_a(id self, SEL cmd) { (void)cmd; return face(self, 0, 1); }
static id face_b(id self, SEL cmd) { (void)cmd; return face(self, 1, 0); }
static id face_x(id self, SEL cmd) { (void)cmd; return face(self, 2, 3); }
static id face_y(id self, SEL cmd) { (void)cmd; return face(self, 3, 2); }

// Once GameController is loaded (it is by the time dmhost's dependencies are; else when it comes).
static void swap_face_buttons(void) {
    if (g_swapped) return;
    Class c = objc_getClass("GCExtendedGamepad");
    if (!c) return;
    const char *names[4] = {"buttonA", "buttonB", "buttonX", "buttonY"};
    IMP repl[4] = {(IMP)face_a, (IMP)face_b, (IMP)face_x, (IMP)face_y};
    Method m[4];
    for (int i = 0; i < 4; i++) {
        g_face_sel[i] = sel_registerName(names[i]);
        m[i] = class_getInstanceMethod(c, g_face_sel[i]);
        if (!m[i]) return;
        g_face[i] = method_getImplementation(m[i]);
    }
    for (int i = 0; i < 4; i++) method_setImplementation(m[i], repl[i]);
    g_swapped = 1;
    fprintf(stderr, "[nxremote] Xbox / PlayStation face buttons by label\n");
}

static void image_added(const struct mach_header *mh, intptr_t slide) {
    (void)mh; (void)slide;
    if (!g_swapped) swap_face_buttons();
}

static void *serve(void *arg) {
    int fd = (int)(intptr_t)arg;
    uint8_t buf[512];
    struct timeval wait = {0, 200000};   // recv returns at least every 200 ms, for rumble_maintain
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, sizeof wait);
    uint64_t next = 0;
    for (;;) {
        ssize_t n = recv(fd, buf, sizeof buf, 0);
        if (n > 0) handle(buf, n);
        else if (n < 0 && errno != EAGAIN && errno != EINTR) usleep(1000);
        uint64_t t = now_ms();
        if (t >= next) { next = t + 200; rumble_maintain(); }
    }
    return NULL;
}

__attribute__((constructor)) static void nxremote_init(void) {
    g_pad_set_player = (pad_set_player_fn)dlsym(RTLD_DEFAULT, "dm_pad_set_player");
    if (!g_pad_set_player) return;   // not a dmhost (nxnative passes the environment on to the one it starts)
    unsetenv("DYLD_INSERT_LIBRARIES");
    const char *swap = getenv("NXL_SWAP_FACE");
    if (swap && *swap == '1') {
        swap_face_buttons();
        if (!g_swapped) _dyld_register_func_for_add_image(image_added);
    }
    const char *path = getenv("NXL_REMOTE_SOCK");
    if (!path || !*path) return;
    g_pad_players = (pad_players_fn)dlsym(RTLD_DEFAULT, "dm_pad_players");
    g_touch_set = (touch_set_fn)dlsym(RTLD_DEFAULT, "dm_touch_set");
    g_motion_set = (motion_set_fn)dlsym(RTLD_DEFAULT, "dm_motion_set");
    g_motion_clear = (motion_clear_fn)dlsym(RTLD_DEFAULT, "dm_motion_clear");
    const char *rumble = getenv("NXL_RUMBLE_SOCK");
    if (rumble && *rumble) rumble_start(rumble);

    int fd = socket(AF_UNIX, SOCK_DGRAM, 0);
    if (fd < 0) return;
    struct sockaddr_un a = {0};
    a.sun_family = AF_UNIX;
    if (strlen(path) >= sizeof a.sun_path) { close(fd); return; }
    strcpy(a.sun_path, path);
    unlink(path);
    if (bind(fd, (struct sockaddr *)&a, sizeof a) < 0) { close(fd); return; }
    int rcv = 256 * 1024; setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcv, sizeof rcv);
    pthread_t th;
    if (pthread_create(&th, NULL, serve, (void *)(intptr_t)fd) == 0) {
        pthread_detach(th);
        fprintf(stderr, "[nxremote] remote input on %s\n", path);
    }
}
