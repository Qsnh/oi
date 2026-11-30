# Rewind

Rewinding moves a session back to an earlier point and puts your files back the way they were. Your next prompt starts a new branch from there.

```sh
oi log                     # the session's event tree
oi rewind <event>          # rewind to an event (or /rewind in the UI)
oi rewind <event> --force  # also overwrite files you changed since
oi rewind <event> --no-files   # move the conversation only
```

- Every `write` and `edit` is tracked, including those by sub-agents and Codemode.
- Changes made by shell commands are not tracked.
- A file you edited since oi last wrote it is left alone and reported, unless you pass `--force`.
- Rewinding onto another branch reapplies that branch's changes.

## Checkpoints

```sh
oi checkpoint export <session> session.json
oi checkpoint import session.json
```

A checkpoint holds the session, its sub-agents and the file snapshots. Snapshots containing secrets are left out.
