#pragma once
#include <stddef.h>
#include <stdint.h>
#include "rs.h"
// Overwrites the first len bytes of the parity matrix (Moonlight's audio FEC uses a fixed non-standard 2x4 matrix)
void nanors_set_parity_matrix(reed_solomon *rs, const uint8_t *matrix, size_t len);
