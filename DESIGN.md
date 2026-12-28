# How Headroom shares disk space

Headroom lets each Git worktree keep its own files. On an APFS volume, two copies of a file can share storage until someone edits one. The edit affects only that copy.

## When a worktree appears

A macOS login agent watches worktree folders. If a new worktree has no `node_modules` folder, Headroom looks for a copy with matching dependency lockfiles. It clones the folder to a temporary path and moves it into place. If the lockfiles differ, Headroom leaves installation to the project.

We chose a folder watcher because some apps create worktrees without calling Git or Claude Code hooks. A watcher also picks up new worktrees while the menu is closed.

## Every 6 hours

Headroom compares files in the folders you chose. It starts with matching paths, then checks for duplicates under different names. It verifies the files match before replacing a duplicate with an APFS clone. The copy keeps its own permissions, dates, and extended attributes.

By default, Headroom skips files under 64 KiB and files that changed in the past 24 hours. It also skips open files, hard links, symbolic links, and Git’s internal files. Headroom checks again before replacing a file, in case a program opened or changed it during the scan.

Headroom leaves worktree removal to you. For package caches, it runs each package manager’s own cleanup command on a separate schedule.

## Verify the safeguards

After building Headroom, run `bench/prove-disk.sh`. It sets up disposable worktrees and checks that the contents and metadata survive cloning. It also checks that open files stay in place and that a new worktree gets dependencies only when its lockfiles match.

The [dedup project](https://github.com/ttkb-oss/dedup) informed the checks for hard links and the way Headroom preserves file metadata. [This write-up on sparse worktrees](https://vivecuervo7.github.io/dev-blog/p/sparse-worktrees/) informed the choice to clone a dependency folder in one operation.
