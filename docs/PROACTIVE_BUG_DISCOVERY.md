# Proactive Bug Discovery

This catalog records structural bug shapes that have caused observed failures
in ai-trash. Every bug-fix close names a matching entry or records `none`, then
searches the repository for every sibling of that shape.

## 4. Bug-class lint

Before closing a bug fix:

1. Name the structural shape, not only the reported symptom.
2. Match it to the catalog below, or record `none` for a novel shape.
3. Search every wrapper and shared library path for siblings.
4. Fix all matching siblings in the same change and record the search scope.

### Pattern catalog

| ID | Structural shape | Incident evidence | Where to search for siblings |
|---|---|---|---|
| **A. Filesystem mutation dereferences a symlink operand before acting** | A command resolves the final symlink component and then reuses that referent path for deletion, trash routing, metadata writes, timestamps, directory checks, or mount-point selection. The caller names one directory entry but the implementation acts on another. | Task `t_260830_221351_489`: on 2026-08-20 `rm` moved `/Users/user/dev/secretary-ai`; on 2026-08-30 it moved that repository's `node_modules`. Reproduction and before/after logs are in `deliverables/t_260830_221351_489/`. | Every `realpath` result that reaches `rm`, `mv`, trash APIs, bypass matching, `stat`, or `df`; every `-d` directory check on an operand; every filesystem API that follows the leaf symlink by default; every metadata or timestamp write to a symlink. Check all `rm`, `rmdir`, `unlink`, safe-mode, boot-volume, external-volume, Linux, snapshot, and restore paths. |
| **B. Helper or scan failure discarded, so failure reads as success** | A trash tag write or trash scan reaches its tool through a PATH lookup or a directory listing, and every error stream is sent to `/dev/null` or ended with `\|\| true`, so a missing, shadowed or denied tool produces the same result as a clean run: an untagged item, an "empty" trash, a cleanup that exits 0 having reclaimed nothing. | Task `t_261109_061445_867` (securityStuff): on 2026-11-09 a dead pip shim at `/usr/local/bin/xattr` on the 2015 MacBook Air left 90 of 90 trash entries untagged, so retention never reclaimed them and the disk fell below its 10 GiB floor. Evidence in securityStuff `deliverables/t_261109_061445_867/`. | Every bare tool name in `ai-trash-lib.sh`, `ai-trash`, `ai-trash-cleanup` and the wrappers that is not a shell builtin and is not already an absolute path (`/bin/rm`, `/usr/bin/xattr`); every `>/dev/null 2>&1`, `2>/dev/null` and `\|\| true` on a metadata write or a trash `find`; every process substitution feeding a loop whose emptiness is reported to the user as "empty". |
