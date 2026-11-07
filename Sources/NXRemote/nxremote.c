// NXRemote: loaded into a game's dmhost through DYLD_INSERT_LIBRARIES while the game is streamed.
// It listens on a Unix datagram socket (path in NXL_REMOTE_SOCK) and feeds the remote client's controllers, their
// motion and touches straight into the host's input paths (dm_pad_set_player / dm_pad_players / dm_motion_set /
// dm_touch_set, exported by every nxnative dmhost). Nothing happens in a process that lacks those symbols (nxnative,
// the launcher itself).
#include "nxremote.h"
#include <dlfcn.h>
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
    const char *path = getenv("NXL_REMOTE_SOCK");
    if (!path || !*path) return;
    g_pad_set_player = (pad_set_player_fn)dlsym(RTLD_DEFAULT, "dm_pad_set_player");
    if (!g_pad_set_player) return;   // not a dmhost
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
    unsetenv("DYLD_INSERT_LIBRARIES");
}
