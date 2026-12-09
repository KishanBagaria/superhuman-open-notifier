#ifndef OFFSET_VFS_H
#define OFFSET_VFS_H

#define OFFSET_VFS_NAME "superhuman-offset"

/// Size of the header in front of the database in each Superhuman slot file.
#define OFFSET_VFS_HEADER_SIZE 4096

/// Registers the read-only "superhuman-offset" SQLite VFS. Returns SQLITE_OK (0) on success.
int offset_vfs_register(void);

#endif
