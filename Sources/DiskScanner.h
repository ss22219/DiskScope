#ifndef DISK_SCANNER_H
#define DISK_SCANNER_H

#include <stdint.h>

uint64_t ds_scan_path(const char *path, int32_t *had_error);

#endif
