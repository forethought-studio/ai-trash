/*
 * ai-trash-move.c: move files to the macOS Trash through CoreServices.
 *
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
 */
#include <CoreServices/CoreServices.h>
#include <pwd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* Apple deprecated these calls without a replacement that records Put Back. */
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

#define MAX_TRASH_PATH 4096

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

int main(void) {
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
