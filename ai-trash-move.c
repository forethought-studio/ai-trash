/*
 * ai-trash-move.c: the macOS Trash work that is too slow from a shell script.
 *
 * ai-trash-move                    moves files to the Trash
 * ai-trash-move --labels <key>...  reads ai-trash's labels of many items
 *
 * -- Moving --
 * FSMoveObjectToTrashSync is what makes Finder's Put Back work. Calling it from
 * a small compiled program avoids starting a Python interpreter on every delete,
 * which was most of the time a delete took.
 *
 * Input:  NUL-separated absolute paths on stdin.
 * Output: one NUL-terminated record per input path, in the same order: the
 *         item's new path inside ~/.Trash, or an empty record if it did not
 *         move. The caller (_fsmove in ai-trash-lib.sh) then moves it itself.
 *
 * The Python code in _fsmove is the fallback for machines without a C compiler
 * and must keep the same contract; test-trash-move.sh runs both.
 *
 * -- Reading labels --
 * xattr(1) opens every file it reads, and security software can hold up the
 * first open of each file for a third of a second. getxattr(2) by path opens
 * nothing, so listing a Trash of hundreds of items takes no noticeable time.
 *
 * Input:  NUL-separated item paths on stdin.
 * Output: for each item, in the same order, NUL-terminated fields: the item,
 *         then the value of com.ai-trash.<key> for each key, empty if missing.
 *
 * The xattr(1) code in _print_labels (ai-trash) is the fallback and must keep
 * the same contract; test-xattr-tagging.sh runs both.
 */
#include <CoreServices/CoreServices.h>
#include <errno.h>
#include <pwd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/xattr.h>
#include <unistd.h>

/* Apple deprecated these calls without a replacement that records Put Back. */
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

#define MAX_TRASH_PATH 4096
#define MAX_LABEL_NAME 128
#define MAX_LABEL_VALUE (128 * 1024)

/* Moves one item. Returns true and fills `moved` only when it is in our Trash. */
static bool move_to_trash(const char *path, const char *trash_prefix, char *moved) {
  FSRef source, result;
  const char *step = "FSPathMakeRefWithOptions";
  OSStatus status = FSPathMakeRefWithOptions((const UInt8 *)path,
                                             kFSPathMakeRefDoNotFollowLeafSymlink,
                                             &source, NULL);
  if (status == noErr) {
    step = "FSMoveObjectToTrashSync";
    status = FSMoveObjectToTrashSync(&source, &result, kFSFileOperationDefaultOptions);
  }
  if (status == noErr) {
    step = "FSRefMakePath";
    status = FSRefMakePath(&result, (UInt8 *)moved, MAX_TRASH_PATH);
  }
  if (status != noErr) {
    fprintf(stderr, "ai-trash-move: %s: %s failed (%d)\n", path, step, (int)status);
    return false;
  }
  return strncmp(moved, trash_prefix, strlen(trash_prefix)) == 0;
}

static void print_label(const char *item, const char *key) {
  static char value[MAX_LABEL_VALUE + 1];
  char name[MAX_LABEL_NAME];
  snprintf(name, sizeof name, "com.ai-trash.%s", key);
  ssize_t length = getxattr(item, name, value, MAX_LABEL_VALUE, 0, XATTR_NOFOLLOW);
  if (length < 0) {
    if (errno != ENOATTR)
      fprintf(stderr, "ai-trash-move: %s: cannot read %s: %s\n", item, name, strerror(errno));
    length = 0;
  }
  value[length] = '\0';
  fputs(value, stdout);
  putchar('\0');
}

static int print_labels(char *const *keys, int key_count) {
  char *item = NULL;
  size_t capacity = 0;
  while (getdelim(&item, &capacity, '\0', stdin) > 0) {
    fputs(item, stdout);
    putchar('\0');
    for (int i = 0; i < key_count; i++) print_label(item, keys[i]);
  }
  free(item);
  return 0;
}

int main(int argc, char **argv) {
  if (argc > 1) {
    if (strcmp(argv[1], "--labels") == 0) return print_labels(argv + 2, argc - 2);
    fprintf(stderr, "ai-trash-move: unknown option %s\n", argv[1]);
    return 2;
  }

  const char *home = getenv("HOME");
  const struct passwd *user = getpwuid(getuid());
  /* CoreServices always uses the account's own Trash, so an overridden HOME
   * (a test, a sandbox) must not reach it. */
  bool own_home = home && user && strcmp(home, user->pw_dir) == 0;

  char trash_prefix[MAX_TRASH_PATH];
  snprintf(trash_prefix, sizeof trash_prefix, "%s/.Trash/", home ? home : "");

  char *path = NULL;
  size_t capacity = 0;
  while (getdelim(&path, &capacity, '\0', stdin) > 0) {
    char moved[MAX_TRASH_PATH] = "";
    if (own_home && move_to_trash(path, trash_prefix, moved)) fputs(moved, stdout);
    putchar('\0');
    fflush(stdout);
  }
  free(path);
  return 0;
}
