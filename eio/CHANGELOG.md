# Changelog

## Unreleased

- Add `Program`: `start` runs an executable with literal arguments in a new
  detached window, `wait` returns its exit status or signal, `screen` reads its
  visible rows, `stop` ends it with TERM then KILL and removes its pane, and
  `with_` does all of that around a function. Cancelling `wait` leaves the
  program running; cancelling `start`, `stop` or `with_` ends it and removes its
  pane. A client whose switch ends, or that is closed, waits for that, up to a
  documented limit. A pane another client respawned gives `Error.Respawned` and
  stays as it is. `Program` needs tmux 3.7 or newer and returns
  `Error.Unsupported_version` on an older daemon. The screen can miss the end of
  the output of a program that exits right after writing it, on every tmux
  release measured (3.7 through 3.8). (#24)
- Preserve rendered-wait errors and cancellation when subscription cleanup
  fails; report cleanup failure before success or renewed coverage.
- Retain connection and subscription cleanup results; overlapping Eio closes
  wait for the same helper cleanup instead of returning before reaping.
- Reject new Eio command and subscription admission as soon as client close
  starts, before waiting for stream helpers to exit.
- Own transferred control pipes explicitly and join readiness waiters before
  closing their descriptors. Switch release shares the same helper cleanup.
- Keep process reapers alive during cancellation and switch release, avoiding
  a shutdown deadlock with Eio's POSIX backend on Linux.
- Make concurrent client closes await the same teardown result and retain an
  earlier teardown failure on later calls.
- Share cleanup reports with the blocking backend and preserve native
  cancellation when secondary resource cleanup fails.
- Escalate owned-helper shutdown after a 200 ms cooperative grace while other
  fibers can run, including failed and cancelled connection setup.
- Add `Client.kill_server`: stop the daemon the client is bound to, report
  success when that daemon exits, and close the client.
- Add `with_private_daemon`: run a function against a foreground tmux daemon in
  its own `0700` directory, with an optional config file and an optional first
  session. It stops and reaps the daemon, checks that nothing answers and
  removes the directory on every exit, including Eio cancellation. It keeps the
  directory when the daemon still answers.
- Add `?config_file` to `Workspace.submit_bootstrap`, passed to tmux as `-f`
  when the new-session command starts the server.
- Add `Workspace`: apply a workspace plan through an existing client, or
  bootstrap a missing endpoint with `Workspace.submit_bootstrap` and bind the
  same connection. A handle retains its journal after cancellation and close.
