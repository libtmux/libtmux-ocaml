# Code and architecture review

Posture: `experimental` (pre-1.0 OCaml package suite for `tmux`; align
observable semantics, capability claims, error categories, and target
resolution with the libtmux ports documented at
[libtmux.org](https://libtmux.org) while expressing APIs in native `.mli`
signatures, abstract types, and `result` values).

[Posture](https://github.com/libtmux/.github/blob/HEAD/CONTRIBUTING.md#posture)
defines `experimental`, `stable` and `private`.

Review the complete change against `<base>`, including untracked files. Report
all findings in one pass without editing files. Keep total Markdown links in
this file at `64` or fewer and do not add symbolic links. See
[WRITING.md](.github/WRITING.md) and
[AI_POLICY.md](https://github.com/libtmux/.github/blob/HEAD/AI_POLICY.md).

## 1. Layer ownership

| Layer | Paths | Owns | Must not own |
| --- | --- | --- | --- |
| Pure core (`libtmux`) | `lib/libtmux.mli`, `lib/libtmux.ml`, `lib/{capabilities,commands,endpoint,error,filter,format_catalog,formats,generated_fields,graph,option_catalog,options,output,planner,program,protocol}.ml`, `catalog/*.json`, `capabilities.json` | Immutable `Snapshot.t` graphs, `Endpoint.t` and `Source.t`, typed `Query` and `Filter` evaluation, query `Planner`, wire `Protocol`, option/format metadata, the capability registry behind `capabilities.json`, program exit types, and `Error.t` (stdlib-only) | Unix/Eio I/O, third-party runtime dependencies, JSON serialization, or CLI flag parsing |
| Unix backend (`libtmux-unix`) | `unix/libtmux_unix.mli`, `unix/cleanup.mli`, `unix/*.ml`, `unix/linux_stubs.c` | Synchronous `Libtmux_unix.Client`, `with_private_daemon`, Linux pidfd stubs, streaming `-C` control mode, terminal programs, owned `Program` runs shared with the Eio backend, and owned cleanup | Fiber scheduling (`Eio`) or workspace JSON document parsing |
| Eio backend (`libtmux-eio`) | `eio/libtmux_eio.mli`, `eio/{libtmux_eio,owned_process,runtime,generated_operations}.ml` | Direct-style `Libtmux_eio.Client`, structured fiber concurrency, owned processes, and fibre cancellation semantics | Duplicating core `Protocol`, `Filter`, or catalog tables owned by `lib/` |
| JSON codecs (`libtmux-json`) | `json/libtmux_json.mli`, `json/{libtmux_json,document,workspace_json,workspace_output}.ml` | Filter/query wire JSON and workspace JSON serialization/deserialization | Spawning `tmux` processes or mutating live sessions |
| Workspace planner and CLI (`libtmux-workspace`, `libtmux-workspace-cli`) | `workspace/libtmux_workspace.mli`, `workspace/{libtmux_workspace,config,plan,execution}.ml`, `cli/{main,runtime}.ml` | Pure workspace validation and execution plans (`workspace/`, stdlib-only) and the `tmux-workspace` CLI (`cli/`) | Bypassing public `Libtmux` / `Libtmux_unix` interfaces or shelling out to raw `tmux` |
| Tests, API tools, and scripts | `test/`, `tools/`, `examples/`, `scripts/` | Sandboxed `libtmux-ocaml-` tests, MDX doc checks, compiler-backed `api_export`, the `capabilities.json` emitter, and typed Python generators/checkers | Touching the default `tmux` server or shipping Python comparison oracles |

### Changing the map

Do not `BLOCK` against `<base>:REVIEW.md`'s prior owner row when a pull request
migrates an invariant cleanly to a single owner, updates `.mli` signatures,
callers, tests, and `REVIEW.md` in the same diff, and states the old and new
owner in the pull request description. Before blocking on placement, state the
strongest case that the change is a valid boundary adapter or ownership
transfer and explain why that case fails.

### Rejected here

- **Pythonic class hierarchies, untyped string maps, or stale Python typing
  rules**: Express the contracts the ports share, documented at
  [libtmux.org](https://libtmux.org), with explicit `.mli` signatures, abstract
  `t` types, algebraic variants, and `('a, Error.t) result` returns. Keep
  `## Python typing` instructions out of repository guides.
- **Unchecked partial calls, `Obj.magic`, or silenced pattern warnings**: Block
  `Obj.magic`, `[@warning "-8"]`, discarded `result` values (`ignore` on
  fallible operations), and partial `Stdlib` helpers (`List.hd`, `Option.get`)
  on wire or user inputs in library packages.
- **Fixed `Unix.sleepf` polling or default-socket access**: Isolate live `tmux`
  runs with private `libtmux-ocaml-` sockets (`tmux -L <socket> -f /dev/null`
  or `with_private_daemon`, clearing inherited `TMUX`, `TMUX_PANE`,
  `LIBTMUX_SOCKET`, and `LIBTMUX_SOCKET_PATH`), wait on control frames, format
  readiness, or pidfds instead of sleeping, and verify child exit on teardown.
- **Unverified capability claims**: Root `README.md`, package `*/README.md`
  files, `.mli` `odoc` comments, [catalog/releases.json](catalog/releases.json),
  and `examples/showcase.json` must claim only features implemented and tested
  in this repository.
- **Lower-layer dependency or format leaks**: Keep `lib/` and `workspace/` free
  of third-party runtime dependencies, and block `lib/` from parsing workspace
  schemas or branching on test-runner environment variables.

## 2. Interoperability and runtime checks

1. **Rule, owner, and siblings**: Derive the invariant from `<base>` before
   trusting the diff's framing. Trace to the first package where the rule
   breaks and check sibling entry points (`Libtmux_unix.Client` vs
   `Libtmux_eio.Client`, generated operations across both backends, single vs
   batched commands, and `with_private_daemon` vs borrowed endpoints).
2. **Control-mode and subprocess lifecycle**: Check split-frame reads, octal
   escape decoding, `%begin`/`%end`/`%error` pairing, `unix/linux_stubs.c`
   pidfd ownership, fiber cancellation in `eio/`, and partial multi-step
   failure reporting (what `tmux` state persisted before failure and what
   `Error.t` or execution summary reaches callers).
3. **Clean-room specification discipline**: Derive wire, control-mode, and
   workspace parsers from `tmux(1)` documentation, black-box `tmux -C` runs,
   and permissive (`MIT`, `ISC`, `BSD`, `Apache-2.0`) workspace specifications.

## 3. Regression baseline and decision

- **Baseline selection (for bug fixes and behavioral changes)**: Reproduce the
  failure on `<base>` before the fix. When a follow-up commit fixes a defect
  introduced earlier in the same open pull request that did not exist on
  `<base>`, cite `<pre_fix_head>` and prove the regression test fails there.
- **Test bite and real owners**: Exercise the real owning library rather than
  mocking it. Confirm that reverting non-test production changes in `lib/`,
  `unix/`, `eio/`, `json/`, `workspace/`, and `cli/` while keeping `test/` at
  `HEAD` makes the regression test fail for the expected reason.
- **Decision**: Emit `BLOCK` or `NO FINDINGS` (plus optional non-blocking
  `NOTE` items). Every `BLOCK` must cite the file and invariant or failing
  input, and state a concrete test, command, or code observation that would
  prove the finding wrong.

## 4. Verdict

These rules decide which findings block.

- **Base run**: A finding that code misbehaves shows its check run on `<base>`
  and on the change, with one line of output from each.
- **Existing and separate**: Behavior `<base>` already has does not block.
  Report it as a `NOTE`, unless the change adds a promise the behavior breaks;
  then the broken promise is the finding.
- **Unverified**: A gate nobody ran is unverified. Name the command that would
  run it. It holds the merge until someone runs it, and it does not make the
  verdict `BLOCK`.
- **Behavior defects**: A behavior defect blocks when a caller can reach it in
  a supported environment, or when it breaks a promise in the pull request
  description, a docstring, help text or the changelog. Otherwise it is a
  `NOTE`.
- **Checks and claims**: A weakened check, a rule written in a second place and
  a behavior claimed as tested with no test that bites block whether or not a
  caller reaches them.
