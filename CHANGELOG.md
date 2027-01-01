# Changelog

## Unreleased

- Add `Program` to the blocking and Eio clients: start a program from an
  executable and literal arguments in a pane of its own, wait for its exit
  status or signal, read its final screen, stop it and remove the pane. Add
  `Libtmux.Program` for the exit types and `Operations.program_state` to read
  them from any pane tmux retained. `Program` and `program_state` need tmux
  3.7 or newer and return `Error.Unsupported_version` on an older daemon. The
  exit status and signal are exact; the screen can miss the end of the output
  of a program that exits right after writing it, on every tmux release
  measured (3.7 through 3.8). (#24)
- Breaking: `Error.t` gains `Respawned`, which the program calls return for a
  pane another client respawned. An exhaustive match on `Error.t` needs a case
  for it. (#24)
- Breaking: `Command.view` gains `Program_state`, the command
  `Operations.program_state` builds. An exhaustive match on a view needs a case
  for it. (#24)
- An Eio client whose switch ends, or that is closed, first waits for the
  `Program` calls that are starting or ending a program. It gives up when none
  of them gets further for their longest grace and eight exchange timeouts.
  (#24)
- The blocking client returns an error when it writes to a control client that
  has ended. Until now SIGPIPE ended the whole program by default. (#84)
- `Exec` with a program and no arguments starts it through `/usr/bin/env`, or
  through `/bin/sh` when its name contains `=`, in every call that takes a
  `Spawn.t`. A shell can write to the program's screen, as bash does with a
  locale warning, and only a name with `=` still meets one. (#24)
- Add the root `capabilities.json` manifest with the `program-argv` and
  `program-owned` entries, both from tmux 3.7. `dune runtest` generates it
  from the registry the program calls check and fails when the file differs;
  `dune promote` accepts the new text. Other capability claims are not
  recorded yet.
- CI checks the Python support scripts and test drivers against Python 3.11
  and fails on type warnings. (#47)
- The Python support scripts and test drivers are checked with ruff 0.17.8.
- Select the test and benchmark `tmux` executable from `LIBTMUX_TEST_TMUX` when
  no positional binary path is passed, falling back to `TMUX_BINARY` and `tmux`
  on `PATH`.
- Add `Libtmux.Endpoint.from_env` and default server selection in
  `tmux-workspace` (`LIBTMUX_SOCKET_PATH`, else `LIBTMUX_SOCKET`, else `TMUX`,
  else `default`, plus `--socket-name`), and scrub `LIBTMUX_SOCKET` and
  `LIBTMUX_SOCKET_PATH` across the test and documentation harnesses.
- Support every tmux release from 3.3a through 3.8.
- Add `Client.kill_server` and `with_private_daemon` to the blocking and Eio
  clients, and `?config_file` to `Workspace.submit_bootstrap`, so a program
  starts, uses and stops its own private tmux daemon without a shell.
- Add the workspace packages: `libtmux-workspace` plans and applies layouts,
  `libtmux-json` encodes them and their receipts, and `libtmux-workspace-cli`
  runs them from the shell.
- Pause observed panes before releasing a stream lane so tmux 3.2 through 3.8
  do not abort when a subscription closes while its pane is still printing.
- Preserve rendered-wait errors and cancellation when subscription cleanup
  fails; report cleanup failure before success or renewed coverage.
- Retain connection and subscription cleanup results; overlapping Eio closes
  wait for the same helper cleanup instead of returning before reaping.
- Reject new Eio command and subscription admission as soon as client close
  starts, before waiting for stream helpers to exit.
- Reject resumed process I/O after close, including when descriptor numbers
  have been reused. Retain helper-stop results across repeated cleanup.
- Wait for shared teardown completion when Eio callers close a client
  concurrently.
- Retain process cleanup diagnostics across failed setup, cancellation and
  closure without replacing the original exception.
- Escalate owned-helper shutdown from TERM to KILL after a 200 ms cooperative
  grace and reap the child in blocking and Eio clients.
- Support high-numbered file descriptors in the blocking client and terminal
  attachment, including cancellation and readiness deadlines.
- Group the `Session`, `Window`, `Pane` and `Operations` reference docs by task,
  as the `Libtmux_unix.Client` docs are, so each page opens with a directory of
  what its members do.
