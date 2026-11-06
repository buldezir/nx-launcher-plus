#include <string.h>
#include "rs.h"
#include "nanors_helpers.h"

void nanors_set_parity_matrix(reed_solomon *rs, const uint8_t *matrix, size_t len) {
    memcpy(rs->p, matrix, len);
}
