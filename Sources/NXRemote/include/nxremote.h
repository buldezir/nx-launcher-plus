// Wire format between the launcher's stream server and NXRemote (same machine, native byte order).
#pragma once
#include <stdint.h>

#define NXR_MAGIC 0x3152584Eu   // "NXR1"
#define NXR_MAX_TOUCHES 10

enum { NXR_PAD = 1, NXR_TOUCH = 2, NXR_PLAYERS = 3, NXR_RESET = 4, NXR_MOTION = 5 };

typedef struct { uint32_t magic; uint8_t type, player; uint16_t count; } nxr_header;

// Buttons: nn::hid::NpadButton bits (A0 B1 X2 Y3 LS4 RS5 L6 R7 ZL8 ZR9 Plus10 Minus11 Left12 Up13 Right14 Down15); sticks ±32767, y up
typedef struct { nxr_header h; uint32_t _pad; uint64_t buttons; int32_t lx, ly, rx, ry; } nxr_pad;

typedef struct { nxr_header h; uint32_t mask; } nxr_players;

// Motion in Apple's controller frame, as dm_motion_set takes it: acceleration in G (gravity's direction, (0, 0, -1) face
// up), rotation rate in rad/s
typedef struct { nxr_header h; float acc[3], rot[3]; } nxr_motion;

typedef struct { uint32_t id; float x, y; } nxr_point;   // x, y normalized on the picture, origin top left
typedef struct { nxr_header h; nxr_point points[NXR_MAX_TOUCHES]; } nxr_touch;
