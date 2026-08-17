set working-directory := "codex-rs"
set positional-arguments
export CODEX_REPO_ROOT := justfile_directory()
export JUST_SHELL := justfile_directory() / "scripts/just-shell.py"

set shell := ["python3", "-c", 'import os, runpy; runpy.run_path(os.environ["JUST_SHELL"], run_name="__main__")']
set windows-shell := ["python", "-c", 'import os, runpy; runpy.run_path(os.environ["JUST_SHELL"], run_name="__main__")']

rust_min_stack := "8388608"
python := if os_family() == "windows" { "python" } else { "python3" }

# Display help
help:
    just -l

# Rebase the current branch onto upstream/main after creating a backup.
[no-cd]
rebase-upstream:
    #!/usr/bin/env bash
    set -euo pipefail
    repo_root="$(git rev-parse --show-toplevel)"
    cd "$repo_root"

    git_dir="$(git rev-parse --git-dir)"
    if [ -d "$git_dir/rebase-merge" ] || [ -d "$git_dir/rebase-apply" ]; then
        echo "A rebase is already in progress."
        echo "Run 'just rebase-status' to inspect it."
        exit 1
    fi

    if ! git remote get-url upstream >/dev/null 2>&1; then
        echo "Remote 'upstream' is not configured."
        exit 1
    fi

    branch="$(git branch --show-current)"
    if [ -z "$branch" ]; then
        echo "Detached HEAD; check out a branch before rebasing onto upstream/main."
        exit 1
    fi

    if [ -n "$(git status --porcelain)" ]; then
        echo "Worktree is not clean. Commit, stash, or discard changes before rebasing."
        git status --short
        exit 1
    fi

    echo "Fetching origin and upstream..."
    git fetch --multiple origin upstream

    backup_branch="backup/${branch}-before-upstream-rebase-$(date +%Y%m%d-%H%M%S)"
    git branch "$backup_branch" "$branch"
    echo "Created backup branch: $backup_branch"
    echo "Rebasing $branch onto upstream/main..."

    if git rebase upstream/main; then
        echo "Rebase complete."
        echo
        echo "Next: squash the fork commits on top of upstream/main into atomic units."
        echo "Fold formatting, fixup, and follow-up commits into the change they belong to:"
        echo "   git rebase -i upstream/main"
        echo "Then confirm the tree is unchanged (empty output): git diff $(git rev-parse --short HEAD) HEAD"
    else
        echo
        echo "Rebase stopped due to conflicts."
        echo "Unresolved files:"
        git diff --name-only --diff-filter=U || true
        echo
        echo "Resolve and stage files, then run: git rebase --continue"
        echo "After the rebase completes, squash the fork commits into atomic units (see README)."
        echo "To inspect: git status"
        echo "To abort: git rebase --abort"
        exit 1
    fi

[no-cd]
rebase-status:
    #!/usr/bin/env bash
    set -euo pipefail
    repo_root="$(git rev-parse --show-toplevel)"
    cd "$repo_root"

    git_dir="$(git rev-parse --git-dir)"
    branch="$(git branch --show-current)"
    branch="${branch:-DETACHED}"

    if [ -d "$git_dir/rebase-merge" ] || [ -d "$git_dir/rebase-apply" ]; then
        echo "Rebase in progress on branch $branch."
        unresolved="$(git diff --name-only --diff-filter=U || true)"
        if [ -n "$unresolved" ]; then
            echo "Unresolved files:"
            printf '%s\n' "$unresolved"
        else
            echo "No unresolved files currently reported."
        fi
        echo
        git status --short --branch
        echo
        echo "Next: resolve and stage files, then run 'git rebase --continue', or run 'git rebase --abort'."
    else
        echo "No rebase in progress on branch $branch."
        git status --short --branch
    fi

[no-cd]
rebase-continue:
    #!/usr/bin/env bash
    set -euo pipefail
    repo_root="$(git rev-parse --show-toplevel)"
    cd "$repo_root"
    git rebase --continue

[no-cd]
rebase-abort:
    #!/usr/bin/env bash
    set -euo pipefail
    repo_root="$(git rev-parse --show-toplevel)"
    cd "$repo_root"
    git rebase --abort

# Show the full fork-maintenance audit flow for a pre-rebase backup branch.
[no-cd]
audit-fork backup_branch="":
    #!/usr/bin/env bash
    set -euo pipefail
    repo_root="$(git rev-parse --show-toplevel)"
    cd "$repo_root"

    git_dir="$(git rev-parse --git-dir)"
    if [ -d "$git_dir/rebase-merge" ] || [ -d "$git_dir/rebase-apply" ]; then
        echo "A rebase is in progress. Finish or abort it before auditing the fork."
        exit 1
    fi

    branch="$(git branch --show-current)"
    if [ -z "$branch" ]; then
        echo "Detached HEAD; check out the rebased branch before auditing the fork."
        exit 1
    fi

    selected_backup="${1:-}"
    if [ -z "$selected_backup" ]; then
        selected_backup="$(git for-each-ref --sort=-refname --count=1 --format='%(refname:short)' "refs/heads/backup/${branch}-before-upstream-rebase-*")"
    fi
    if [ -z "$selected_backup" ]; then
        echo "No pre-rebase backup found for $branch."
        echo "Pass one explicitly: just audit-fork backup/<branch>-before-upstream-rebase-<timestamp>"
        exit 1
    fi
    if ! git show-ref --verify --quiet "refs/heads/$selected_backup"; then
        echo "Backup branch does not exist: $selected_backup"
        exit 1
    fi
    if ! git rev-parse --verify --quiet upstream/main >/dev/null; then
        echo "Remote branch 'upstream/main' is not available."
        exit 1
    fi

    old_base="$(git merge-base "$selected_backup" upstream/main)"
    echo "Full fork-maintenance audit for $branch"
    echo "Pre-rebase backup: $selected_backup"
    echo
    echo "1. Confirm the stack is consolidated into atomic commits (required after every rebase):"
    echo "   git log --oneline upstream/main..HEAD"
    echo "2. Compare the old and current fork stacks:"
    echo "   git range-diff $old_base..$selected_backup upstream/main..HEAD"
    echo "3. Run focused tests, the complete suite, lint fixes, and formatting."
    echo "4. From a clean tree, build the CLI and code-mode host; version stamping is temporary."
    echo "5. Update the fork remote when the audit is complete:"
    echo "   git push origin $branch --force-with-lease"

# Preview or manually apply the version derived from the upstream and fork commits.
[no-cd]
set-local-version *args:
    {{ justfile_directory() }}/scripts/set-local-version.py "$@"

# Require clean source, stamp temporarily, then build with verified V8 artifacts.
[no-cd]
build-local:
    {{ justfile_directory() }}/scripts/build-local.py

# Run nextest with verified V8 artifacts and an isolated HOME and TMPDIR.
[no-cd]
test-local *args:
    {{ justfile_directory() }}/scripts/test-local.py "$@"

# Install previously built local binaries as a Codex package, preserving one rollback copy.
[no-cd]
[unix]
install-local *args:
    {{ justfile_directory() }}/scripts/install-local.py "$@"

# `codex`

alias c := codex

codex *args:
    cargo run --bin codex -- {args}

# `codex exec`
exec *args:
    cargo run --bin codex -- exec {args}

# Start `codex exec-server` and run codex-tui.
[no-cd]
[positional-arguments]
[unix]
tui-with-exec-server *args:
    {{ justfile_directory() }}/scripts/run_tui_with_exec_server.sh "$@"

# Run the CLI version of the file-search crate.
file-search *args:
    cargo run --bin codex-file-search -- {args}

# Run the standalone code-mode host from source.
code-mode-host *args:
    cargo run --bin codex-code-mode-host -- {args}

# Assemble a local Codex package.
[no-cd]
assemble-codex-package *args:
    {{ python }} {{ justfile_directory() }}/scripts/build_codex_package.py {args}

# Build the CLI and run the app-server test client
app-server-test-client *args:
    cargo build -p codex-cli
    cargo run -p codex-app-server-test-client -- --codex-bin ./target/debug/codex {args}

# Format the justfile, Rust, Bazel/Starlark, Python SDK code, and Python scripts.
fmt:
    @{{ python }} ../scripts/format.py

# Check formatting without modifying files.
fmt-check:
    @{{ python }} ../scripts/format.py --check

fix *args:
    cargo clippy --fix --tests --allow-dirty {args}

clippy *args:
    cargo clippy --tests {args}

[unix]
install:
    rustup show active-toolchain
    cargo fetch

[windows]
install:
    #!powershell.exe -File
    $pwsh = Get-Command pwsh.exe -ErrorAction SilentlyContinue
    if (-not $pwsh) {
        winget install --exact --id Microsoft.PowerShell --source winget --accept-package-agreements --accept-source-agreements
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    }
    rustup show active-toolchain
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    cargo fetch
    exit $LASTEXITCODE

# Run nextest with --no-fail-fast so all tests are run.
#
# Run `cargo install --locked cargo-nextest` if you don't have it installed.
# Prefer this for routine local runs. Workspace crate features are banned, so

# there should be no need to add `--all-features`.
[unix]
test *args:
    RUST_MIN_STACK={{ rust_min_stack }} NEXTEST_PROFILE=local cargo nextest run --no-fail-fast "$@"

[windows]
test *args:
    $env:RUST_MIN_STACK = "{{ rust_min_stack }}"; $env:NEXTEST_PROFILE = "local"; cargo nextest run --no-fail-fast @($args | Select-Object -Skip 1)

# Run from the repository root so scripts that resolve paths from `cwd` see

# the same layout they use in GitHub Actions.
[no-cd]
test-github-scripts:
    {{ python }} -m unittest discover -s {{ justfile_directory() }}/.github/scripts -p 'test_*.py'

# Run explicit workspace benchmark targets.
bench *args:
    cargo bench --workspace --bench '*' {args}

# Run benchmark targets once to ensure they start successfully.
bench-smoke:
    just bench -- --test

# Run Bazel-backed end-to-end macrobenchmarks with optimized binaries.
bench-e2e:
    # Keep measured binaries comparable to production-style optimized builds.
    bazel test --compilation_mode=opt --cache_test_results=no --test_output=streamed //codex-rs:e2e-benchmarks

# Run Bazel-backed end-to-end macrobenchmarks once per case with release-like

# Rust cfg paths but fastbuild codegen.
bench-e2e-smoke:
    # Avoid optimizer cost because smoke runs only check that benchmarks work.
    # Compile target Rust code through the same release-only cfg paths as opt.
    # Compile exec-platform Rust tools through those release-only cfg paths too.
    bazel test --compilation_mode=fastbuild --@rules_rust//rust/settings:extra_rustc_flag=-Cdebug-assertions=no --@rules_rust//rust/settings:extra_exec_rustc_flag=-Cdebug-assertions=no --cache_test_results=no --test_output=streamed --test_arg=--test //codex-rs:e2e-benchmarks

# Build and run Codex from source using Bazel.
# On Unix, use `[no-cd]` and `--run_under="cd $PWD &&"` to ensure Bazel runs

# the command in the current working directory.
[no-cd]
[unix]
bazel-codex *args:
    bazel run //codex-rs/cli:codex --run_under="cd $PWD &&" -- "$@"

[windows]
bazel-codex *args:
    bazel run //codex-rs/cli:codex --run_under='cd /d "{{ invocation_directory_native() }}" &&' -- @($args | Select-Object -Skip 1)

# Build and run the standalone code-mode host from source using Bazel.
[no-cd]
[unix]
bazel-code-mode-host *args:
    bazel run //codex-rs/code-mode-host:codex-code-mode-host --run_under="cd $PWD &&" -- "$@"

[windows]
bazel-code-mode-host *args:
    bazel run //codex-rs/code-mode-host:codex-code-mode-host --run_under='cd /d "{{ invocation_directory_native() }}" &&' -- @($args | Select-Object -Skip 1)

[no-cd]
bazel-lock-update:
    bazel mod deps --lockfile_mode=update

[no-cd]
[unix]
bazel-lock-check:
    {{ justfile_directory() }}/scripts/check-module-bazel-lock.sh

[windows]
bazel-lock-check:
    bazel mod deps --lockfile_mode=error; if ($LASTEXITCODE -ne 0) { Write-Error "Unable to verify MODULE.bazel.lock; see the Bazel error above. If Bazel reports an out-of-date lockfile, run 'just bazel-lock-update' and commit the updated lockfile."; exit 1 }

bazel-test:
    bazel test --test_tag_filters=-argument-comment-lint //... --keep_going

[no-cd]
[unix]
bazel-clippy:
    bazel_targets="$({{ justfile_directory() }}/scripts/list-bazel-clippy-targets.sh)" && bazel build --config=clippy -- ${bazel_targets}

[no-cd]
[unix]
bazel-argument-comment-lint:
    bazel build --config=argument-comment-lint -- $({{ justfile_directory() }}/tools/argument-comment-lint/list-bazel-targets.sh)

build-for-release:
    bazel build //codex-rs/cli:release_binaries

# Regenerate the UI extensions manifest and bundled provider references.
write-ui-extensions-versioning:
    npm exec --yes --ignore-scripts --package=typescript@5.9.2 -- node tui/tests/fixtures/ui_tree/write-references.cjs

# Regenerate the json schema for config.toml from the current config types.
write-config-schema:
    cargo run -p codex-config-schema --bin codex-write-config-schema

# Regenerate app-server protocol schemas and the Python SDK derived from them.
write-app-server-schema *args:
    {{ python }} app-server-protocol/scripts/write_schema_fixtures.py {args}

[no-cd]
write-hooks-schema:
    cargo run --manifest-path {{ justfile_directory() }}/codex-rs/Cargo.toml -p codex-hooks --bin write_hooks_schema_fixtures

# Run the argument-comment Dylint checks across codex-rs.
[no-cd]
[unix]
argument-comment-lint *args:
    if [ "$#" -eq 0 ]; then \
      bazel build --config=argument-comment-lint -- $({{ justfile_directory() }}/tools/argument-comment-lint/list-bazel-targets.sh); \
    else \
      {{ justfile_directory() }}/tools/argument-comment-lint/run-prebuilt-linter.py "$@"; \
    fi

[no-cd]
argument-comment-lint-from-source *args:
    {{ python }} {{ justfile_directory() }}/tools/argument-comment-lint/run.py {args}

# Tail logs from the state SQLite database
[unix]
log *args:
    if [ "${1:-}" = "--" ]; then shift; fi; cargo run -p codex-cli --bin logs_client -- "$@"

[windows]
log *args:
    $forwarded_args = @($args | Select-Object -Skip 1); if ($forwarded_args.Count -gt 0 -and $forwarded_args[0] -eq "--") { $forwarded_args = @($forwarded_args | Select-Object -Skip 1) }; cargo run -p codex-cli --bin logs_client -- @forwarded_args
