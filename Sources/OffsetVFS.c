// A read-only SQLite VFS that reads a database stored at a fixed byte offset
// inside a file.
//
// Superhuman keeps each account's database in a SQLite "OPFS access-handle pool"
// slot file: a 4096-byte header (which holds the database's logical name)
// followed by the database itself. This VFS hides that header so SQLite can read
// the database in place, without copying 250+ MB each time something changes.
//
// It is strictly read-only: writes and truncates fail, and locks do nothing (we
// never write, and Superhuman doesn't use POSIX locks on these files).

#include <sqlite3.h>
#include <string.h>
#include "OffsetVFS.h"

typedef struct {
    sqlite3_file base;   // must be first
    sqlite3_file *real;  // the underlying file, stored right after this struct
} OffsetFile;

static sqlite3_vfs *orig_vfs = NULL;
static sqlite3_vfs offset_vfs;

#define REAL(f) (((OffsetFile *)(f))->real)

static int oClose(sqlite3_file *f) {
    sqlite3_file *r = REAL(f);
    return r->pMethods ? r->pMethods->xClose(r) : SQLITE_OK;
}

static int oRead(sqlite3_file *f, void *buf, int amt, sqlite3_int64 off) {
    sqlite3_file *r = REAL(f);
    return r->pMethods->xRead(r, buf, amt, off + OFFSET_VFS_HEADER_SIZE);
}

static int oWrite(sqlite3_file *f, const void *buf, int amt, sqlite3_int64 off) {
    (void)f; (void)buf; (void)amt; (void)off;
    return SQLITE_READONLY;
}

static int oTruncate(sqlite3_file *f, sqlite3_int64 size) {
    (void)f; (void)size;
    return SQLITE_READONLY;
}

static int oSync(sqlite3_file *f, int flags) {
    (void)f; (void)flags;
    return SQLITE_OK;
}

static int oFileSize(sqlite3_file *f, sqlite3_int64 *size) {
    sqlite3_file *r = REAL(f);
    sqlite3_int64 s = 0;
    int rc = r->pMethods->xFileSize(r, &s);
    if (rc != SQLITE_OK) return rc;
    *size = s > OFFSET_VFS_HEADER_SIZE ? s - OFFSET_VFS_HEADER_SIZE : 0;
    return SQLITE_OK;
}

static int oLock(sqlite3_file *f, int level) { (void)f; (void)level; return SQLITE_OK; }
static int oUnlock(sqlite3_file *f, int level) { (void)f; (void)level; return SQLITE_OK; }
static int oCheckReservedLock(sqlite3_file *f, int *out) { (void)f; *out = 0; return SQLITE_OK; }
static int oFileControl(sqlite3_file *f, int op, void *arg) { (void)f; (void)op; (void)arg; return SQLITE_NOTFOUND; }
static int oSectorSize(sqlite3_file *f) { (void)f; return 4096; }
static int oDeviceCharacteristics(sqlite3_file *f) { (void)f; return 0; }

static const sqlite3_io_methods offset_io = {
    1,
    oClose, oRead, oWrite, oTruncate, oSync, oFileSize,
    oLock, oUnlock, oCheckReservedLock, oFileControl,
    oSectorSize, oDeviceCharacteristics,
};

static int oOpen(sqlite3_vfs *vfs, const char *name, sqlite3_file *f, int flags, int *outFlags) {
    (void)vfs;
    if (!(flags & SQLITE_OPEN_MAIN_DB)) {
        // Temp files etc. go straight to the default VFS.
        return orig_vfs->xOpen(orig_vfs, name, f, flags, outFlags);
    }
    OffsetFile *p = (OffsetFile *)f;
    memset(p, 0, sizeof(OffsetFile));
    p->real = (sqlite3_file *)&p[1];
    int roFlags = (flags & ~(SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)) | SQLITE_OPEN_READONLY;
    int rc = orig_vfs->xOpen(orig_vfs, name, p->real, roFlags, outFlags);
    if (rc == SQLITE_OK) p->base.pMethods = &offset_io;
    return rc;
}

int offset_vfs_register(void) {
    if (orig_vfs) return SQLITE_OK;
    orig_vfs = sqlite3_vfs_find(NULL);
    if (!orig_vfs) return SQLITE_ERROR;
    offset_vfs = *orig_vfs;
    offset_vfs.zName = OFFSET_VFS_NAME;
    offset_vfs.szOsFile = (int)sizeof(OffsetFile) + orig_vfs->szOsFile;
    offset_vfs.xOpen = oOpen;
    offset_vfs.pNext = NULL;
    return sqlite3_vfs_register(&offset_vfs, 0);
}
