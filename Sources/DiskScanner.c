#include "DiskScanner.h"

#include <fts.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

static uint64_t add_saturating(uint64_t lhs, uint64_t rhs) {
    return UINT64_MAX - lhs < rhs ? UINT64_MAX : lhs + rhs;
}

uint64_t ds_scan_path(const char *path, int32_t *had_error) {
    if (had_error != NULL) *had_error = 0;
    if (path == NULL || path[0] == '\0') {
        if (had_error != NULL) *had_error = 1;
        return 0;
    }

    char *root = strdup(path);
    if (root == NULL) {
        if (had_error != NULL) *had_error = 1;
        return 0;
    }

    char *paths[] = {root, NULL};
    FTS *tree = fts_open(paths, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, NULL);
    if (tree == NULL) {
        free(root);
        if (had_error != NULL) *had_error = 1;
        return 0;
    }

    uint64_t total = 0;
    FTSENT *entry;
    while ((entry = fts_read(tree)) != NULL) {
        switch (entry->fts_info) {
            case FTS_DNR:
            case FTS_ERR:
            case FTS_NS:
                if (had_error != NULL) *had_error = 1;
                continue;
            case FTS_DP:
                continue;
            default:
                break;
        }

        if (entry->fts_info == FTS_D) {
            if (strcmp(entry->fts_path, "/System/Volumes/Data") == 0) {
                fts_set(tree, entry, FTS_SKIP);
            }
#ifdef SF_DATALESS
            if (entry->fts_statp != NULL && (entry->fts_statp->st_flags & SF_DATALESS) != 0) {
                fts_set(tree, entry, FTS_SKIP);
            }
#endif
        }

        if (entry->fts_statp != NULL && entry->fts_statp->st_blocks > 0) {
            uint64_t blocks = (uint64_t)entry->fts_statp->st_blocks;
            total = add_saturating(total, blocks > UINT64_MAX / 512 ? UINT64_MAX : blocks * 512);
        }
    }

    if (fts_close(tree) != 0 && had_error != NULL) *had_error = 1;
    free(root);
    return total;
}
