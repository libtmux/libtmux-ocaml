# Changelog

## Unreleased

- Add `Program`: `start` runs an executable with literal arguments in a new
  detached window, `wait` returns its exit status or signal, `screen` reads
  its visible rows, `stop` ends it with TERM then KILL and removes its pane,
  and `with_` does all of that around a function. `Program.wait` and
  `Program.screen` take a cancellation token. A pane another client respawned
  gives `Error.Respawned` and stays as it is. `Program` needs tmux 3.7 or
  newer and returns `Error.Unsupported_version` on an older daemon. The screen
  can miss the end of the output of a program that exits right after writing
  it, on every tmux release measured (3.7 through 3.8). (#24)
- Return an error when a control client has ended before a write to it. Until
  now SIGPIPE ended the whole program by default. (#84)
- Pause observed panes before releasing a stream lane so tmux 3.2 through 3.8
  do not abort when a subscription closes while its pane is still printing.
- Preserve rendered-wait errors and cancellation when subscription cleanup
  fails; report cleanup failure before success or renewed coverage.
- Retain connection and subscription cleanup results; overlapping Eio closes
  wait for the same helper cleanup instead of returning before reaping.
- Reject process I/O after closure and retain helper cleanup failures on
  repeated stops.
- Add caller-owned cleanup reports and preserve primary failures while
  attempting independent resource releases.
- Reap stopped and TERM-resistant client helpers after a 200 ms shutdown grace,
  including failed connection setup and terminal cancellation.
- Use `poll` for client and terminal readiness so descriptors above the
  `Unix.select` ceiling remain usable.
- Add `Client.kill_server`: stop the daemon the client is bound to, report
  success when that daemon exits, and close the client.
- Add `with_private_daemon`: run a function against a foreground tmux daemon in
  its own `0700` directory, with an optional config file and an optional first
  session. It stops and reaps the daemon, checks that nothing answers and
  removes the directory on every exit, and keeps the directory when the
  daemon still answers. Add the `Cleanup.Remove_directory` phase.
- Add `?config_file` to `Workspace.submit_bootstrap`, passed to tmux as `-f`
  when the new-session command starts the server.
- Add `Workspace`: apply a workspace plan through an existing client, or
  bootstrap a missing endpoint with `Workspace.submit_bootstrap` and bind the
  same connection. A handle retains its journal after cancellation and close.
