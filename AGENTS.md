# Agent instructions

This is the native OCaml libtmux library. Read [README.md](README.md),
[dune-project](dune-project), and [libtmux.opam](libtmux.opam) before editing.
Follow the active implementation epic and retain its remaining acceptance gates.

## Policies

- Setup, checks, tmux isolation, and pull requests:
  [.github/CONTRIBUTING.md](.github/CONTRIBUTING.md).
- Documentation, [examples](.github/WRITING.md#examples), comments, and commit
  messages: [.github/WRITING.md](.github/WRITING.md).
- Support scripts: what may stay, their language, layout and checks:
  [.github/SCRIPTS.md](.github/SCRIPTS.md).

Each guide owns its subject. `CLAUDE.md` is a relative symlink to this file.

## Checks

[.github/CONTRIBUTING.md](.github/CONTRIBUTING.md) lists every command and its
budget. Before handing off a change to a script or an outer test driver, run:

- `uv run --project scripts --python 3.11 --locked ruff format --check --config scripts/pyproject.toml scripts test`
- `uv run --project scripts --python 3.11 --locked ruff check --config scripts/pyproject.toml scripts test`
- `uv run --project scripts --python 3.11 --locked ty check --project scripts --error-on-warning scripts test`
- `opam exec -- uv run --project scripts --python 3.11 --locked pytest scripts`; set
  `LIBTMUX_API_EXPORT=1` to include the compiler-backed exporter tests and
  `LIBTMUX_TEST_TMUX` with `-m native` for the benchmark smoke tests.

For OCaml sources, run `opam exec -- dune build @fmt` and
`opam exec -- dune build @all @install`.

## Change discipline

- Inspect Git state and preserve unrelated work and existing symlink targets.
- Use `rg`, `ag`, or `fd` for searches and `jq` for JSON.
- Make the smallest coherent change. Reuse existing helpers and keep APIs
  private until an external caller needs them.
- Add files for distinct responsibilities or independent reuse, not one-line
  re-exports or single-use wrappers.
- Follow native OCaml conventions. Other ports provide behavioral references;
  their implementation and test results do not establish OCaml support.
- Target only the latest stable OCaml release in 2026. Verify upstream releases
  before replacing the exact compiler pin in `libtmux.opam`. Do not add
  backports, compatibility shims, or older-compiler test matrices unless
  explicitly requested.
- Support every tmux release from 3.3a through 3.8. Test only the latest stable
  OCaml compiler and the two tmux endpoints, 3.3a and 3.8. Verify upstream before
  advancing either current pin. Intermediate releases remain supported without
  extra runtime CI cells. Preserve historical results and pure assertions for
  version boundaries and catalog availability across the supported range.
- Keep `libtmux.opam` authored directly; it is not generated from Dune.
- Prefer the OCaml standard library. Keep the core and pure workspace library
  free of third-party runtime dependencies. Put JSON, concurrency and command-line
  dependencies in their optional packages; keep internal package versions aligned.
- Assess adoption and completion against the native APIs and workspace CLI.
- Add tests only for critical behavior. Avoid tests that repeat implementation.
  Confirm that a regression test fails for the original defect before relying
  on its passing result.
- Report commands, whole-command durations, failures, and skipped checks.
  Distinguish `PASS`, `FAIL`, `PARTIAL`, and `UNVERIFIED`.
- Bootstrap scope covers local metadata and instructions. Commits, remote
  changes, pushes, and publication require current authorization.

## Python typing

Give callers the most precise signature that covers supported behavior. Use
`object` for a parameter only when every value is valid or when the function
accepts unknown input for validation. Narrow unknown values before using them.
Reserve `Any` for an inherently dynamic interface where Python cannot express
the input contract. Explain the reason there and keep unchecked values out of
the rest of the API.

Before weakening a type, inspect real callers and try a precise alternative.
A union can describe known alternatives, a protocol can name the operations a
caller must provide, and a type parameter can preserve the relationship between
an input and its result. Try both a supported call and a plausible misuse with
ty. Check what downstream callers infer, whether the error is understandable,
and whether existing valid calls still work. Never widen a type, cast a value,
or suppress a diagnostic solely to make the checker pass.
