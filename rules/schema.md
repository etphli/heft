# Cleanup rules

Heft ships the TOML files in `builtin/`. To override a built-in, put a TOML file
with the same `id` in `~/Library/Application Support/Heft/rules.d/`. New IDs add
rules. User rules take precedence in filename order. A duplicate user ID or
invalid file appears in the rule errors. Heft keeps the built-in when its
proposed override is invalid.

```toml
id = "rust-target"
name = "Rust build output"
category = "dev-build"
match.dir_name = "target"
match.parent_has = ["Cargo.toml"]
match.contains_any = ["CACHEDIR.TAG", "debug", "release"]
regenerable = true
confidence = "high"
rebuild_cost = "minutes"
rebuild_hint = "cargo build"
requires_idle_days = 7
protect_if_in_use = true
git_scope = "project"
```

## Match fields

When a rule specifies multiple fields, the path must satisfy each field.

| Field | Matches |
| --- | --- |
| `dir_name`, `dir_names` | A directory with one of these exact names. |
| `parent_has` | A parent containing all these sentinels. |
| `parent_has_any`, `contains_any` | At least one sentinel in the parent or candidate, respectively. |
| `prefer_parent_has_any` | Keep high confidence when the parent has one of these sentinels. Otherwise use medium confidence. |
| `parent_package_build` | A regular `package.json` in the parent with a nonempty string at `scripts.build`. |
| `home_paths` | One of these exact paths relative to home. |
| `children_of`, `descendants_of` | A direct child or a descendant of one of these home-relative directories. |
| `file_extensions` | A regular file with one of these extensions, case-insensitively. A home-relative location is required. Rules without this field match directories. |
| `bundle_id` | A candidate name that looks like a reverse-DNS app identifier. |
| `duplicate` | An installer in Downloads with the same name and verified content as another scanned installer. |

Sentinels use a single path component and may end in `*` for a prefix match.
Symlinks do not count as sentinels. All rule paths are relative to home and
reject parent traversal. Generic build names such as `build` require additional
evidence in user rules.

## Eligibility fields

- `category` is one of `dev-build`, `dev-deps`, `dev-venv`, `app-cache`,
  `os-cache`, `toolchain`, `download`, or `other`.
- `confidence` is `high`, `medium`, or `low`.
- `rebuild_cost` is `instant`, `minutes`, `hours`, or `manual`.
- `requires_idle_days` is the minimum idle age in days. Heft checks artifact
  and project modification times and relevant Git metadata.
- `regenerable` describes whether a rebuild or reinstall can recreate the
  artifact. Manual cleanup of nonregenerable files requires extra confirmation.
- `protect_if_in_use` expresses the rule's preference. Heft always checks for
  open files before allowing a move.
- `git_scope` is `none`, `project`, or `worktree`. The scope controls project
  activity checks. Heft always checks for tracked files in a containing
  worktree.

Hard exclusions apply to every rule. The generic build rule shows
unidentified output as locked by default. Items already in Trash are handled
by the separate Empty Trash flow.
