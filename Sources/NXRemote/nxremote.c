// NXRemote: loaded into a game's dmhost through DYLD_INSERT_LIBRARIES.
// - NXL_REMOTE_SOCK: it listens on that Unix datagram socket and feeds controllers the launcher reads (a stream client's,
//   or the Mac's SDL / Flydigi pads), their motion and touches straight into the host's input paths (dm_pad_set_player /
//   dm_pad_players / dm_motion_set / dm_touch_set, exported by every nxnative dmhost).
// - NXL_SWAP_FACE=1: the Mac's own Xbox / PlayStation controllers press the Switch button their labels name. dmhost
//   maps GameController pads by position (dm_pad_face in nxnative's pad_apple.h: buttonB, on the right, is Switch A),
//   with no setting to change it, so GCExtendedGamepad's buttonA/B and buttonX/Y getters trade places here for every pad
//   dmhost reads by position. Switch Pro Controllers and Joy-Cons, which dmhost reads by label, keep theirs.
// Nothing happens in a process that lacks those symbols (nxnative, the launcher itself).
#include "nxremote.h"
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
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

static void handle(const uint8_t *buf, ssize_t n) {
    if (n < (ssize_t)sizeof(nxr_header)) return;
    const nxr_header *h = (const nxr_header *)buf;
    if (h->magic != NXR_MAGIC) return;
    switch (h->type) {
    case NXR_PAD: {
        if (n < (ssize_t)sizeof(nxr_pad)) return;
        const nxr_pad *p = (const nxr_pad *)buf;
        if (p->h.player >= 8) return;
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
    for (;;) {
        ssize_t n = recv(fd, buf, sizeof buf, 0);
        if (n < 0) { usleep(1000); continue; }
        handle(buf, n);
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
