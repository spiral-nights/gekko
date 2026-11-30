# `gekko` Diagnostics Guide

This guide groups the classes of errors `gekko` can emit and how to fix them.
Exact message wording may change between releases; the triggers are stable.
Run `gekko help <subcommand>` for CLI usage questions.

> Source-mapped diagnostics: whenever `moon check`/`moon build` output is
> shown after a transpile, `gekko` annotates each `file.mbt:LINE` reference
> with a `↳ Gleam source: <file>:<line> (<symbol>)` line using the generated
> `.gekko_sourcemap`. Patch-originated lines are annotated as
> `↳ Patch source: ...`, so `moon check` output looks like:
>
> ```text
> moon check build/moonbit/my_app failed:
> ./src/db.mbt:42:5: type mismatch
>   ↳ Gleam source: my_app:src/my_app/db.gleam:17 (load_rows)
> ```
>
> The `↳` line points at the Gleam declaration that produced the failing
> MoonBit code, not the generated file.

## Toolchain & Setup

`gekko doctor` reports missing required tools (Gleam, MoonBit) and optional
ones (`wasm-tools`, `wit-bindgen` — only needed for WebAssembly Component
commands). Install whatever it flags; see the README prerequisites.

## CLI Usage

Unknown subcommands, flags, or arguments always point back to
`gekko help <subcommand>`. Scaffold commands refuse to overwrite existing
directories.

## Loading & Dependencies

Failures reading `gleam.toml`, `manifest.toml`, `gekko.toml`, or
`build/packages/` include the offending path. The usual fixes: run
`gleam deps download` first, fix the malformed manifest, or `gekko clean` if
stale package directories cause ambiguity.

## FFI & External Functions

The most important diagnostic class. When an `@external` function has no
MoonBit mapping and no patch, `gekko` reports the fully qualified
`package:module.function`, the originating `file:line:col`, an optional
`via:` call chain, and a hint. With `--strict` (`gekko check|build|test
--strict`), all missing externals are listed together up front:

```text
gekko error: Missing MoonBit implementations for @external functions (--strict):
  - simplifile.read_bits
      via: my_app.db.load -> simplifile.read_bits
Hint: enable a companion shim in [tools.gekko.use_shims] if one exists, or run `gekko shim inspect` / `gekko shim patch --used`.
```

(Entries are `module.function`, or `package:module.function` for external
packages; nested module names appear verbatim, e.g. `ext/used.call_used`.
The `via:` chain lists `module.function` steps from the first reachable
caller down to the unmapped function.) Without `--strict`, the
transpile instead fails with a location-bearing form per function:

```text
Unmapped external function gleam_stdlib:simplifile.read_bits at
gleam_stdlib:src/simplifile.gleam:214:3
  via: my_app.db.load -> simplifile.read_bits
(enable a companion shim in [tools.gekko.use_shims], add
`/// @patch("simplifile.read_bits")` in Gleam, or run
`gekko shim inspect gleam_stdlib` / `gekko shim new gleam_stdlib`)
```

Remedies, in order of preference:

1. Enable a companion shim in `[tools.gekko.use_shims]` if one exists.
2. Add `/// @patch("<module>.<function>")` in Gleam (see
   [`docs/SHIMS.md`](./SHIMS.md)).
3. Run `gekko shim inspect <package>` / `gekko shim new <package>` to
   scaffold what is missing.

## Patching & Shims

Signature mismatches, duplicate patches, and never-spliced `/// @patch`
annotations are reported with the patch target spelled out:

```text
Signature mismatch at patches/up/gamma/gamma.mbt:2: patched function
'gamma.tag_num' expects 1 parameter(s), got 2
```

`Unspliced Gleam patch <mod>.<fn>` is not shown at compile time: if a
`/// @patch` fails to splice, the generated MoonBit call becomes
`abort("Unspliced Gleam patch ...")`, so the mismatch surfaces as a runtime
abort naming the unspliced patch. Use `gekko shim inspect <package>` to see
the current patch state (which declarations are patched, which are
reachable, which externals remain unmapped). See
[`docs/SHIMS.md`](./SHIMS.md) for the full model.

## MoonBit Backend (post-transpile)

Errors from `moon check`/`moon build`/`moon test` are printed verbatim and
sourcemap-annotated (see top of file). Runtime `abort` messages correspond
to Gleam `panic` / `todo` / `let assert` failures (see
[`docs/SEMANTICS.md`](./SEMANTICS.md)).

## Bindgen & WIT / Component Model

Parse and schema errors from `gekko moonbit bind` and the WIT commands
include byte offsets or file paths:

```text
unexpected token at byte offset 814          (Gleam source parse error)
Unexpected token inside `package { ... }`: identifier
```

The byte-offset form comes from Gleam source parsing; WIT syntax errors
name the enclosing construct (package block, interface, resource).
Typical causes: unbalanced blocks or comments, malformed
`package ns:name;` declarations, or missing/ambiguous `world`
declarations.

Missing WIT exports fail differently: `gekko wit gen` emits a Gleam stub
whose body is `todo as "Implement WIT export \`<name>\`"`, so an
unimplemented export surfaces as a runtime `todo` abort with the export
name in the message (and in the sourcemap annotation, pointing at the
generated stub).

## Reporting Gaps

Anything that crashes or emits nonsense rather than one of the diagnostics
above is a bug: please open an issue with the Gleam snippet and the full
command output.
