#!/usr/bin/env bash

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS_COUNT=0
FAIL_COUNT=0
RUN_OUTPUT=""
RUN_STATUS=0

pass() {
    printf 'PASS: %s\n' "$1"
    PASS_COUNT=$((PASS_COUNT + 1))
}

fail() {
    printf 'FAIL: %s\n' "$1"
    FAIL_COUNT=$((FAIL_COUNT + 1))
}

# Assertions exit, not return: run_test calls each test inside `if ( ... )`,
# where bash ignores set -e, so a returned failure mid-test was silently
# dropped and only a test's last command decided its result. Each test runs in
# its own subshell, so exit ends just that test.
assert_eq() {
    local expected="$1"
    local actual="$2"
    local message="$3"

    if [ "$actual" != "$expected" ]; then
        printf 'ASSERTION FAILED: %s\n' "$message" >&2
        printf '  expected: %s\n' "$expected" >&2
        printf '  actual:   %s\n' "$actual" >&2
        exit 1
    fi
}

assert_match() {
    local pattern="$1"
    local actual="$2"
    local message="$3"

    if [[ ! "$actual" =~ $pattern ]]; then
        printf 'ASSERTION FAILED: %s\n' "$message" >&2
        printf '  pattern: %s\n' "$pattern" >&2
        printf '  actual:  %s\n' "$actual" >&2
        exit 1
    fi
}

assert_file_exists() {
    local path="$1"
    local message="$2"

    if [ ! -f "$path" ]; then
        printf 'ASSERTION FAILED: %s\n' "$message" >&2
        printf '  missing file: %s\n' "$path" >&2
        exit 1
    fi
}

assert_file_missing() {
    local path="$1"
    local message="$2"

    if [ -e "$path" ]; then
        printf 'ASSERTION FAILED: %s\n' "$message" >&2
        printf '  unexpected path: %s\n' "$path" >&2
        exit 1
    fi
}

assert_file_contains() {
    local path="$1"
    local needle="$2"
    local message="$3"

    if ! grep -Fq -- "$needle" "$path"; then
        printf 'ASSERTION FAILED: %s\n' "$message" >&2
        printf '  file:   %s\n' "$path" >&2
        printf '  needle: %s\n' "$needle" >&2
        exit 1
    fi
}

setup_project() {
    local project_dir
    project_dir="$(mktemp -d)"

    mkdir -p "$project_dir/scripts" "$project_dir/bin"
    cp "$REPO_DIR/scripts/generate.sh" "$project_dir/scripts/generate.sh"
    cp "$REPO_DIR/scripts/lib.sh" "$project_dir/scripts/lib.sh"
    chmod +x "$project_dir/scripts/generate.sh"

    cat > "$project_dir/bin/claude" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

mode="${GENERATE_STUB_MODE:-success}"

# generate.sh calls claude with --output-format json and parses .result /
# .modelUsage with node, so the stub emits JSON like the real CLI does.
case "$mode" in
    success)
        printf '%s\n' '{"result":"morning sparrow sings\nrooftops warming into gold\nday opens its hands","modelUsage":{"claude-stub":{}}}'
        ;;
    empty)
        ;;
    null)
        printf 'null\n'
        ;;
    twolines)
        printf '%s\n' '{"result":"just two\nlines here","modelUsage":{"claude-stub":{}}}'
        ;;
    sidecall)
        # The real CLI's shape: its own small side call is listed before the
        # model that actually wrote the haiku.
        printf '%s\n' '{"result":"morning sparrow sings\nrooftops warming into gold\nday opens its hands","modelUsage":{"claude-side-stub":{"inputTokens":897,"outputTokens":12,"cacheReadInputTokens":0,"cacheCreationInputTokens":0},"claude-main-stub":{"inputTokens":2,"outputTokens":35,"cacheReadInputTokens":0,"cacheCreationInputTokens":18232}}}'
        ;;
    fail)
        printf 'stubbed claude failure\n' >&2
        exit 1
        ;;
    hangwithchild)
        # Starts a helper that outlives the CLI, then hangs until the
        # timeout kills the CLI itself (but not the helper).
        sleep 30 > /dev/null 2>&1 &
        printf '%s\n' "$!" > "$CLAUDE_STUB_CHILD_PID"
        wait
        ;;
    authfail)
        # Mirrors the real CLI's auth-failure shape: empty stderr, the
        # actual reason buried in the JSON on stdout.
        printf '%s\n' '{"is_error":true,"result":"OAuth token has expired. Please run claude login to reauthenticate."}'
        exit 1
        ;;
    *)
        printf '%s\n' "$mode"
        ;;
esac
EOF

    cat > "$project_dir/bin/codex" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

output_file=""
model="__default__"

# Every argument, one per line, so tests can check how codex was called.
[ -n "${CODEX_STUB_ARGS:-}" ] && printf '%s\n' "$@" "--- end of call" >> "$CODEX_STUB_ARGS"

# A CLI that rejects trimming switches the way codex rejects a field the
# multi_agent_v2 table lacks, or a wrongly-typed key: before doing anything,
# with a config error. AGENT rejects only multi_agent_v2 fields; ANY rejects
# every feature switch.
if [ -n "${CODEX_STUB_REJECT_AGENT:-}" ] && printf '%s\n' "$@" | grep -q '^features\.multi_agent_v2\.'; then
    printf 'Error loading config.toml: data did not match any variant of untagged enum FeatureToml\n' >&2
    exit 1
fi
if [ -n "${CODEX_STUB_REJECT_ANY:-}" ] && printf '%s\n' "$@" | grep -q '^features\.'; then
    printf 'Error loading config.toml: invalid type: boolean `false`, expected struct Stub\n' >&2
    exit 1
fi

while [ "$#" -gt 0 ]; do
    case "$1" in
        -o)
            output_file="$2"
            shift 2
            ;;
        -m)
            model="$2"
            shift 2
            ;;
        *)
            shift
            ;;
    esac
done

mode="${GENERATE_STUB_MODE:-success}"

# One line per call, so tests can see which models were tried and in what order.
[ -n "${CODEX_STUB_CALLS:-}" ] && printf '%s\n' "$model" >> "$CODEX_STUB_CALLS"

# A retired model is rejected the way the real CLI rejected gpt-5.4.
for retired in ${CODEX_STUB_RETIRED:-}; do
    if [ "$model" = "$retired" ]; then
        printf "The '%s' model is not supported when using Codex with a ChatGPT account.\n" "$model" >&2
        exit 1
    fi
done

# The real codex exec prints a startup banner to stderr naming the model that
# answered; generate.sh parses it back out of $HAIKU_ERROR. Set the variable
# to the empty string to simulate a CLI that prints no banner.
banner_model="${CODEX_STUB_BANNER_MODEL-gpt-stub-banner}"
if [ -n "$banner_model" ]; then
    printf 'model: %s\nreasoning effort: xhigh\n' "$banner_model" >&2
fi

case "$mode" in
    success)
        printf '%s\n' \
            'morning sparrow sings' \
            'rooftops warming into gold' \
            'day opens its hands' > "$output_file"
        ;;
    empty)
        : > "$output_file"
        ;;
    null)
        printf 'null\n' > "$output_file"
        ;;
    fail)
        printf 'stubbed codex failure\n' >&2
        exit 1
        ;;
    *)
        printf '%s\n' "$mode" > "$output_file"
        ;;
esac
EOF

    cat > "$project_dir/bin/agy" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

# agy -p prints the haiku as plain text to stdout (no JSON wrapper).
mode="${GENERATE_STUB_MODE:-success}"

has_model=0
for arg in "$@"; do
    [ "$arg" = "--model" ] && has_model=1
done

case "$mode" in
    success)
        printf '%s\n' \
            'morning sparrow sings' \
            'rooftops warming into gold' \
            'day opens its hands'
        ;;
    fallback)
        if [ "$has_model" -eq 0 ]; then
            printf 'default model unavailable\n' >&2
            exit 1
        fi
        printf '%s\n' \
            'morning sparrow sings' \
            'rooftops warming into gold' \
            'day opens its hands'
        ;;
    empty)
        ;;
    trailingprose)
        # A valid haiku followed by a sign-off: 4 non-empty lines, which the
        # old `tail -3` reshaped into a well-formed-looking 3-line entry.
        printf '%s\n' \
            'morning sparrow sings' \
            'rooftops warming into gold' \
            'day opens its hands' \
            '' \
            '(Hope you like it!)'
        ;;
    unauth)
        # agy exits 0 but prints a login blob when not authenticated.
        printf 'Authentication required: run agy -p test to log in\n'
        ;;
    fail)
        printf 'stubbed agy failure\n' >&2
        exit 1
        ;;
    *)
        printf '%s\n' "$mode"
        ;;
esac
EOF

    chmod +x "$project_dir/bin/claude" "$project_dir/bin/codex" "$project_dir/bin/agy"
    printf '%s\n' 'Write a haiku about the weather.' > "$project_dir/scripts/session_prompt.txt"

    printf '%s\n' "$project_dir"
}

run_generate() {
    local project_dir="$1"
    shift

    set +e
    RUN_OUTPUT="$(
        env \
            PROJECT_DIR="$project_dir" \
            STATE_DIR="$project_dir/.runtime" \
            STATUS_FILE="$project_dir/.runtime/last_run.env" \
            LOCK_FILE="$project_dir/.runtime/kickstart.lock" \
            CLAUDE_BIN="$project_dir/bin/claude" \
            CODEX_BIN="$project_dir/bin/codex" \
            AGY_BIN="$project_dir/bin/agy" \
            "$@" \
            bash "$project_dir/scripts/generate.sh" 2>&1
    )"
    RUN_STATUS=$?
    set -e
}

test_missing_prompt_file() {
    local project_dir
    local status_file

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT
    rm -f "$project_dir/scripts/session_prompt.txt"

    run_generate "$project_dir"
    assert_eq "1" "$RUN_STATUS" "missing prompt should fail"

    status_file="$project_dir/.runtime/last_run.env"
    assert_file_exists "$status_file" "missing prompt should still write status"

    # shellcheck source=/dev/null
    . "$status_file"
    assert_eq "prompt_missing" "$LAST_RUN_STATUS" "missing prompt should record prompt_missing"
    assert_eq "kickstart-cli" "$LAST_RUN_CONTEXT" "missing prompt should keep the CLI context"
    assert_eq "ERROR: $project_dir/scripts/session_prompt.txt not found" "$LAST_RUN_MESSAGE" "missing prompt should record the prompt path"
    assert_eq "unknown" "$LAST_RUN_COMMIT" "temp project without git should report an unknown commit"
    assert_file_missing "$project_dir/haiku.txt" "missing prompt should not create haiku output"
}

test_invalid_engine() {
    local project_dir
    local status_file

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT

    run_generate "$project_dir" ENGINE=bogus
    assert_eq "1" "$RUN_STATUS" "invalid ENGINE should fail"

    status_file="$project_dir/.runtime/last_run.env"
    assert_file_exists "$status_file" "invalid ENGINE should write status"

    # shellcheck source=/dev/null
    . "$status_file"
    assert_eq "invalid_engine" "$LAST_RUN_STATUS" "invalid ENGINE should record invalid_engine"
    assert_eq "ERROR: Unknown ENGINE=bogus (use claude, codex, agy, or omniroute)" "$LAST_RUN_MESSAGE" "invalid ENGINE should explain the accepted values"
    assert_file_missing "$project_dir/haiku.txt" "invalid ENGINE should not create haiku output"
}

test_claude_failure() {
    local project_dir
    local status_file

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT

    run_generate "$project_dir" GENERATE_STUB_MODE=fail
    assert_eq "1" "$RUN_STATUS" "CLI failure should fail the run"

    status_file="$project_dir/.runtime/last_run.env"
    assert_file_exists "$status_file" "CLI failure should write status"

    # shellcheck source=/dev/null
    . "$status_file"
    assert_eq "claude_failed" "$LAST_RUN_STATUS" "Claude failure should record claude_failed"
    assert_eq "ERROR: Claude CLI failed or timed out" "$LAST_RUN_MESSAGE" "Claude failure should record the timeout/error message"
    assert_match 'stubbed claude failure' "$RUN_OUTPUT" "Claude failure should surface stderr from the stub"
    assert_file_missing "$project_dir/haiku.txt" "CLI failure should not create haiku output"
}

test_claude_auth_failure() {
    local project_dir
    local status_file

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT

    run_generate "$project_dir" GENERATE_STUB_MODE=authfail
    assert_eq "1" "$RUN_STATUS" "auth failure should fail the run"

    status_file="$project_dir/.runtime/last_run.env"
    # shellcheck source=/dev/null
    . "$status_file"
    assert_eq "claude_auth_failed" "$LAST_RUN_STATUS" "auth failure should record claude_auth_failed"
    assert_eq "ERROR: Claude CLI authentication failed — run 'claude /login'" "$LAST_RUN_MESSAGE" "auth failure should record an actionable message"
    assert_match 'OAuth token has expired' "$RUN_OUTPUT" "auth failure should surface the reason from stdout"
    assert_file_missing "$project_dir/haiku.txt" "auth failure should not create haiku output"
}

test_empty_output() {
    local project_dir
    local status_file

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT

    run_generate "$project_dir" GENERATE_STUB_MODE=empty
    assert_eq "1" "$RUN_STATUS" "empty output should fail"

    status_file="$project_dir/.runtime/last_run.env"
    assert_file_exists "$status_file" "empty output should write status"

    # shellcheck source=/dev/null
    . "$status_file"
    assert_eq "haiku_empty" "$LAST_RUN_STATUS" "empty output should record haiku_empty"
    assert_eq "ERROR: claude returned empty or null output" "$LAST_RUN_MESSAGE" "empty output should mention empty or null output"
    assert_file_missing "$project_dir/haiku.txt" "empty output should not create haiku output"
}

test_null_output() {
    local project_dir
    local status_file

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT

    run_generate "$project_dir" GENERATE_STUB_MODE=null
    assert_eq "1" "$RUN_STATUS" "null output should fail"

    status_file="$project_dir/.runtime/last_run.env"
    assert_file_exists "$status_file" "null output should write status"

    # shellcheck source=/dev/null
    . "$status_file"
    assert_eq "haiku_empty" "$LAST_RUN_STATUS" "null output should record haiku_empty"
    assert_eq "ERROR: claude returned empty or null output" "$LAST_RUN_MESSAGE" "null output should mention empty or null output"
    assert_file_missing "$project_dir/haiku.txt" "null output should not create haiku output"
}

test_malformed_haiku() {
    local project_dir
    local status_file

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT

    run_generate "$project_dir" GENERATE_STUB_MODE=twolines
    assert_eq "1" "$RUN_STATUS" "non-3-line output should fail"

    status_file="$project_dir/.runtime/last_run.env"
    assert_file_exists "$status_file" "non-3-line output should write status"

    # shellcheck source=/dev/null
    . "$status_file"
    assert_eq "haiku_malformed" "$LAST_RUN_STATUS" "non-3-line output should record haiku_malformed"
    assert_eq "ERROR: claude returned 2 lines (expected 3)" "$LAST_RUN_MESSAGE" "non-3-line output should report the line count"
    assert_file_missing "$project_dir/haiku.txt" "non-3-line output should not create haiku output"
    assert_file_missing "$project_dir/model.log" "non-3-line output should not record a model.log entry"
}

test_successful_generation() {
    local project_dir
    local status_file
    local -a lines

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT

    run_generate "$project_dir"
    assert_eq "0" "$RUN_STATUS" "successful generation should exit cleanly"

    status_file="$project_dir/.runtime/last_run.env"
    assert_file_exists "$status_file" "successful generation should write status"

    # shellcheck source=/dev/null
    . "$status_file"
    assert_eq "success" "$LAST_RUN_STATUS" "successful generation should record success"
    assert_eq "Haiku [claude] appended to haiku.txt" "$LAST_RUN_MESSAGE" "successful generation should record a success message"

    assert_file_exists "$project_dir/haiku.txt" "successful generation should create haiku.txt"
    lines=()
    while IFS= read -r line; do lines+=("$line"); done < "$project_dir/haiku.txt"
    assert_eq "" "${lines[0]}" "successful generation should keep the blank separator line"
    assert_match '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} UTC \[claude\]$' "${lines[1]}" "successful generation should write a timestamped engine header"
    assert_eq "morning sparrow sings" "${lines[2]}" "successful generation should write the first haiku line"
    assert_eq "rooftops warming into gold" "${lines[3]}" "successful generation should write the second haiku line"
    assert_eq "day opens its hands" "${lines[4]}" "successful generation should write the third haiku line"
}

test_agy_successful_generation() {
    local project_dir
    local status_file
    local -a lines

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT

    run_generate "$project_dir" ENGINE=agy
    assert_eq "0" "$RUN_STATUS" "agy generation should exit cleanly"

    status_file="$project_dir/.runtime/last_run.env"
    # shellcheck source=/dev/null
    . "$status_file"
    assert_eq "success" "$LAST_RUN_STATUS" "agy generation should record success"
    assert_eq "Haiku [agy] appended to haiku.txt" "$LAST_RUN_MESSAGE" "agy generation should record a success message"

    assert_file_exists "$project_dir/haiku.txt" "agy generation should create haiku.txt"
    lines=()
    while IFS= read -r line; do lines+=("$line"); done < "$project_dir/haiku.txt"
    assert_match '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} UTC \[agy\]$' "${lines[1]}" "agy generation should write a timestamped engine header"
    assert_eq "morning sparrow sings" "${lines[2]}" "agy generation should write the first haiku line"
}

test_agy_random_model_fallback() {
    local project_dir

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT

    run_generate "$project_dir" ENGINE=agy GENERATE_STUB_MODE=fallback \
        AGY_FALLBACK_MODELS="gemini-test-one"
    assert_eq "0" "$RUN_STATUS" "agy should retry with a fallback model"
    assert_file_contains "$project_dir/model.log" \
        "engine=agy model=gemini-test-one effort=default" \
        "agy should record the selected fallback model"
}

test_run_with_timeout_without_gnu_timeout() {
    local project_dir

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT
    ln -s /bin/sleep "$project_dir/bin/sleep"

    set +e
    # The inner script must receive $1 from bash -c, not expand it here.
    # shellcheck disable=SC2016
    RUN_OUTPUT="$(env PATH="$(dirname "$project_dir/bin/claude")" \
        /bin/bash -c '. "$1/scripts/lib.sh"; run_with_timeout 1 /bin/sleep 5' \
        bash "$project_dir" 2>&1)"
    RUN_STATUS=$?
    set -e
    assert_eq "124" "$RUN_STATUS" "portable timeout should stop a hanging child"
}

test_timed_out_cli_child_does_not_hold_lock() {
    local project_dir
    local run_path="$PATH"

    project_dir="$(setup_project)"
    trap "kill \"\$(cat '$project_dir/child.pid' 2> /dev/null)\" 2> /dev/null || true; rm -rf '$project_dir'" EXIT

    # The bug needs the flock backend. flock(1) is Linux-only, so elsewhere
    # stand in a shim with its `flock -n FD` semantics: the lock belongs to
    # the open file, which the shell that passed FD keeps holding.
    if ! command -v flock > /dev/null 2>&1; then
        if [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
            printf 'note: no flock and bash %s cannot open {fd}; not checked\n' "$BASH_VERSION" >&2
            return 0
        fi
        mkdir -p "$project_dir/flock-shim"
        cat > "$project_dir/flock-shim/flock" <<'EOF'
#!/usr/bin/env bash
exec python3 -c 'import fcntl, sys; fcntl.flock(int(sys.argv[1]), fcntl.LOCK_EX | fcntl.LOCK_NB)' "${@: -1}" 2> /dev/null
EOF
        chmod +x "$project_dir/flock-shim/flock"
        run_path="$project_dir/flock-shim:$PATH"
    fi

    run_generate "$project_dir" PATH="$run_path" GENERATE_STUB_MODE=hangwithchild \
        CLAUDE_TIMEOUT_SECONDS=1 CLAUDE_STUB_CHILD_PID="$project_dir/child.pid"
    assert_eq "1" "$RUN_STATUS" "the hanging claude should time out"
    assert_match '^[0-9]+$' "$(cat "$project_dir/child.pid")" "the stub should have started a helper"
    kill -0 "$(cat "$project_dir/child.pid")" 2> /dev/null \
        || assert_eq "running" "gone" "the helper should outlive the timed-out CLI"

    run_generate "$project_dir" PATH="$run_path"
    assert_eq "0" "$RUN_STATUS" "a child left by a timed-out CLI must not hold the run lock: $RUN_OUTPUT"
}

test_git_child_does_not_hold_lock() {
    local project_dir
    local run_path

    project_dir="$(setup_project)"
    trap "kill \"\$(cat '$project_dir/child.pid' 2> /dev/null)\" 2> /dev/null || true; rm -rf '$project_dir'" EXIT

    # A stub git that leaves a detached child behind, like `git gc --auto`.
    mkdir -p "$project_dir/git-stub"
    cat > "$project_dir/git-stub/git" <<'EOF'
#!/usr/bin/env bash
sleep 30 > /dev/null 2>&1 &
printf '%s\n' "$!" > "$GIT_STUB_CHILD_PID"
EOF
    chmod +x "$project_dir/git-stub/git"
    run_path="$project_dir/git-stub:$PATH"

    if ! command -v flock > /dev/null 2>&1; then
        if [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
            printf 'note: no flock and bash %s cannot open {fd}; not checked\n' "$BASH_VERSION" >&2
            return 0
        fi
        mkdir -p "$project_dir/flock-shim"
        cat > "$project_dir/flock-shim/flock" <<'EOF'
#!/usr/bin/env bash
exec python3 -c 'import fcntl, sys; fcntl.flock(int(sys.argv[1]), fcntl.LOCK_EX | fcntl.LOCK_NB)' "${@: -1}" 2> /dev/null
EOF
        chmod +x "$project_dir/flock-shim/flock"
        run_path="$project_dir/flock-shim:$run_path"
    fi

    set +e
    # The inner scripts must receive $1 from bash -c, not expand it here.
    # shellcheck disable=SC2016
    RUN_OUTPUT="$(env PATH="$run_path" LOCK_FILE="$project_dir/.runtime/kickstart.lock" \
        GIT_STUB_CHILD_PID="$project_dir/child.pid" \
        bash -c '. "$1/scripts/lib.sh"; mkdir -p "$(dirname "$LOCK_FILE")"; acquire_project_lock || exit 3; git commit -q; release_project_lock' \
        bash "$project_dir" 2>&1)"
    RUN_STATUS=$?
    set -e
    assert_eq "0" "$RUN_STATUS" "the first run should take the lock: $RUN_OUTPUT"
    kill -0 "$(cat "$project_dir/child.pid")" 2> /dev/null \
        || assert_eq "running" "gone" "the git child should outlive its parent"

    set +e
    # shellcheck disable=SC2016
    RUN_OUTPUT="$(env PATH="$run_path" LOCK_FILE="$project_dir/.runtime/kickstart.lock" \
        bash -c '. "$1/scripts/lib.sh"; acquire_project_lock' bash "$project_dir" 2>&1)"
    RUN_STATUS=$?
    set -e
    assert_eq "0" "$RUN_STATUS" "a child left by git must not hold the run lock: $RUN_OUTPUT"
}

test_agy_unauthenticated() {
    local project_dir
    local status_file

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT

    run_generate "$project_dir" ENGINE=agy GENERATE_STUB_MODE=unauth
    assert_eq "1" "$RUN_STATUS" "unauthenticated agy should fail"

    status_file="$project_dir/.runtime/last_run.env"
    # shellcheck source=/dev/null
    . "$status_file"
    assert_eq "agy_unauthenticated" "$LAST_RUN_STATUS" "unauthenticated agy should record agy_unauthenticated"
    assert_file_missing "$project_dir/haiku.txt" "unauthenticated agy should not create haiku output"
}

test_trailing_prose_rejected() {
    local project_dir
    local status_file

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT

    run_generate "$project_dir" ENGINE=agy GENERATE_STUB_MODE=trailingprose
    assert_eq "1" "$RUN_STATUS" "a sign-off after the haiku should fail the cycle"

    status_file="$project_dir/.runtime/last_run.env"
    # shellcheck source=/dev/null
    . "$status_file"
    assert_eq "haiku_malformed" "$LAST_RUN_STATUS" "trailing prose should record haiku_malformed"
    assert_eq "ERROR: agy returned 4 lines (expected 3)" "$LAST_RUN_MESSAGE" "trailing prose should report all 4 non-empty lines, not the sliced 3"
    # The regression: tail -3 dropped line 1 and committed the sign-off.
    assert_file_missing "$project_dir/haiku.txt" "trailing prose should not commit a shifted haiku"
    assert_file_missing "$project_dir/model.log" "trailing prose should not record a model.log entry"
}

test_agy_records_unknown_model() {
    local project_dir

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT

    run_generate "$project_dir" ENGINE=agy
    assert_eq "0" "$RUN_STATUS" "agy generation should exit cleanly"

    # agy reports no model id, so the log must say so rather than logging the
    # literal "default", which reads as a model that never changes.
    assert_file_exists "$project_dir/model.log" "agy generation should record a model.log entry"
    assert_file_contains "$project_dir/model.log" "engine=agy model=unknown effort=unknown" "agy should record an unreported model as unknown"
}

test_codex_records_model_that_answered() {
    local project_dir

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT

    # The pin and the model that actually answered deliberately disagree: an
    # unpinned or silently-rolled run is exactly the event model.log exists to
    # catch, so the banner must win over the configured pin.
    run_generate "$project_dir" ENGINE=codex CODEX_MODEL=gpt-stub-pin \
        CODEX_STUB_BANNER_MODEL=gpt-stub-actual
    assert_eq "0" "$RUN_STATUS" "codex generation should exit cleanly"

    assert_file_exists "$project_dir/model.log" "codex generation should record a model.log entry"
    assert_file_contains "$project_dir/model.log" "engine=codex model=gpt-stub-actual effort=xhigh" "codex should record the model and effort from the banner, not the pin"
}

test_codex_falls_back_to_pin_without_banner() {
    local project_dir

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT

    # No banner (an older CLI, or a changed banner format): the pin is the
    # best remaining record — but still never the literal "default".
    run_generate "$project_dir" ENGINE=codex CODEX_MODEL=gpt-stub-pin \
        CODEX_STUB_BANNER_MODEL= CODEX_REASONING=low
    assert_eq "0" "$RUN_STATUS" "codex generation should exit cleanly"

    assert_file_contains "$project_dir/model.log" "engine=codex model=gpt-stub-pin effort=low" "codex should fall back to the configured pin and effort"
}

test_codex_runs_with_lean_context() {
    local project_dir

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT

    # A haiku needs none of codex's agent harness; sending it cost ~15.7k input
    # tokens a run. Outside the repo, with a one-line system prompt, memories
    # and tools off, and only through -c (--disable aborts on an unknown name).
    run_generate "$project_dir" ENGINE=codex CODEX_STUB_ARGS="$project_dir/codex.args"
    assert_eq "0" "$RUN_STATUS" "codex generation should exit cleanly"

    local args_file="$project_dir/codex.args"
    assert_eq "${TMPDIR:-/tmp}/dkc-c" "$(grep -A1 -x -- '-C' "$args_file" | tail -1)" "codex should run in the empty directory, not the repo"
    assert_file_contains "$args_file" "model_instructions_file=" "codex should get the one-line system prompt"
    assert_file_contains "$args_file" "features.memories=false" "codex memories should be off"
    assert_file_contains "$args_file" "features.shell_tool=false" "codex shell tool should be off"
    assert_eq "0" "$(grep -c -x -- '--disable' "$args_file" || true)" "codex switches should never use --disable"
}

# The arguments of call N (1-based) to the stub codex, one per line.
codex_call_args() {
    awk -v n="$2" '/^--- end of call$/ { call++; next } call == n - 1' "$1/codex.args"
}

test_codex_config_error_drops_agent_fields_first() {
    local project_dir

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT
    stub_notify "$project_dir"

    # A renamed multi_agent_v2 field must cost only that tier, not all trimming.
    run_generate "$project_dir" ENGINE=codex CODEX_STUB_REJECT_AGENT=1 \
        CODEX_STUB_ARGS="$project_dir/codex.args"
    assert_eq "0" "$RUN_STATUS" "a rejected multi_agent_v2 field should fall back, not fail"
    assert_file_contains "$project_dir/haiku.txt" "morning sparrow sings" "the fallback run should still append the haiku"
    assert_eq "2" "$(grep -c -x -- '--- end of call' "$project_dir/codex.args")" "codex should be retried once"
    assert_eq "0" "$(codex_call_args "$project_dir" 2 | grep -c '^features\.multi_agent_v2\.' || true)" "the retry should drop the multi_agent_v2 fields"
    assert_eq "1" "$(codex_call_args "$project_dir" 2 | grep -c -x 'features.memories=false')" "the retry should keep the other trimming switches"
    assert_eq "${TMPDIR:-/tmp}/dkc-c" "$(codex_call_args "$project_dir" 2 | grep -A1 -x -- '-C' | tail -1)" "the retry should still run outside the repo"
    assert_file_contains "$project_dir/notify.calls" "warning|daily-kickstart-claude codex lost its context trimming|The installed codex rejected the multi_agent_v2 fields" "lost trimming should send a warning"

    # Still broken next cycle: no second alert.
    run_generate "$project_dir" ENGINE=codex CODEX_STUB_REJECT_AGENT=1
    assert_eq "1" "$(wc -l < "$project_dir/notify.calls" | tr -d ' ')" "lost trimming should warn only once"
}

test_codex_config_error_falls_back_to_defaults() {
    local project_dir

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT

    # Every -c switch rejected: the haiku still comes, from an untrimmed codex,
    # but never from inside the repo.
    run_generate "$project_dir" ENGINE=codex CODEX_STUB_REJECT_ANY=1 \
        CODEX_STUB_ARGS="$project_dir/codex.args"
    assert_eq "0" "$RUN_STATUS" "rejected trimming switches should fall back, not fail"
    assert_file_contains "$project_dir/haiku.txt" "morning sparrow sings" "the fallback run should still append the haiku"
    assert_eq "3" "$(grep -c -x -- '--- end of call' "$project_dir/codex.args")" "codex should drop one tier per config error"
    assert_eq "0" "$(codex_call_args "$project_dir" 3 | grep -c '^features\.' || true)" "the last retry should carry no feature switches"
    assert_eq "${TMPDIR:-/tmp}/dkc-c" "$(codex_call_args "$project_dir" 3 | grep -A1 -x -- '-C' | tail -1)" "the last retry should still run outside the repo"
}

# A stub notify.sh that records each alert instead of sending it.
stub_notify() {
    local project_dir="$1"
    cat > "$project_dir/scripts/notify.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s|%s|%s\n' "$1" "$2" "$3" >> "$(dirname "$0")/../notify.calls"
EOF
    chmod +x "$project_dir/scripts/notify.sh"
}

# Models the stub codex was asked for, space-separated, in call order.
codex_calls() {
    tr '\n' ' ' < "$1/codex.calls" | sed 's/ $//'
}

test_codex_falls_back_when_pin_retired() {
    local project_dir

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT
    stub_notify "$project_dir"

    run_generate "$project_dir" ENGINE=codex CODEX_MODEL=gpt-stub-retired \
        CODEX_STUB_RETIRED=gpt-stub-retired CODEX_FALLBACK_MODELS="gpt-stub-next __default__" \
        CODEX_STUB_BANNER_MODEL= CODEX_STUB_CALLS="$project_dir/codex.calls"
    assert_eq "0" "$RUN_STATUS" "codex should fall back past a retired pin"
    assert_eq "gpt-stub-retired gpt-stub-next" "$(codex_calls "$project_dir")" "codex should try the pin, then the first fallback"
    assert_file_contains "$project_dir/model.log" "engine=codex model=gpt-stub-next" "codex should record the fallback model"
    assert_file_contains "$project_dir/notify.calls" "warning|daily-kickstart-claude codex fell back|Pin gpt-stub-retired is unavailable" "a fallback should send a warning"

    # Same broken pin next cycle: a haiku, but no second warning.
    run_generate "$project_dir" ENGINE=codex CODEX_MODEL=gpt-stub-retired \
        CODEX_STUB_RETIRED=gpt-stub-retired CODEX_FALLBACK_MODELS="gpt-stub-next"
    assert_eq "0" "$RUN_STATUS" "the second fallback run should succeed"
    assert_eq "1" "$(wc -l < "$project_dir/notify.calls" | tr -d ' ')" "a still-broken pin should warn only once"

    # The pin works again: the state clears, so a later break warns again.
    run_generate "$project_dir" ENGINE=codex CODEX_MODEL=gpt-stub-retired
    assert_eq "0" "$RUN_STATUS" "a working pin should succeed"
    assert_file_missing "$project_dir/.runtime/codex_fallback" "a working pin should clear the fallback state"
}

test_codex_unpinned_fallback_records_banner_model() {
    local project_dir

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT
    stub_notify "$project_dir"

    run_generate "$project_dir" ENGINE=codex CODEX_MODEL=gpt-stub-retired \
        CODEX_STUB_RETIRED=gpt-stub-retired CODEX_STUB_BANNER_MODEL=gpt-stub-cli-default \
        CODEX_STUB_CALLS="$project_dir/codex.calls"
    assert_eq "0" "$RUN_STATUS" "the default fallback should run codex unpinned"
    assert_eq "gpt-stub-retired __default__" "$(codex_calls "$project_dir")" "the unpinned run should pass no -m"
    assert_file_contains "$project_dir/model.log" "engine=codex model=gpt-stub-cli-default" "an unpinned run should record the model from the banner"
}

test_codex_all_models_unavailable() {
    local project_dir

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT

    run_generate "$project_dir" ENGINE=codex CODEX_MODEL=gpt-stub-retired \
        CODEX_STUB_RETIRED=gpt-stub-retired CODEX_FALLBACK_MODELS=""
    assert_eq "1" "$RUN_STATUS" "codex should fail when no model is left"
    # shellcheck source=/dev/null
    . "$project_dir/.runtime/last_run.env"
    assert_eq "codex_needs_upgrade" "$LAST_RUN_STATUS" "exhausted models should report codex_needs_upgrade"
}

test_codex_other_failure_skips_fallback() {
    local project_dir

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT

    run_generate "$project_dir" ENGINE=codex GENERATE_STUB_MODE=fail \
        CODEX_STUB_CALLS="$project_dir/codex.calls"
    assert_eq "1" "$RUN_STATUS" "a plain codex failure should fail the run"
    assert_eq "1" "$(wc -l < "$project_dir/codex.calls" | tr -d ' ')" "a plain failure should not try fallbacks"
    # shellcheck source=/dev/null
    . "$project_dir/.runtime/last_run.env"
    assert_eq "codex_failed" "$LAST_RUN_STATUS" "a plain failure should report codex_failed"
}

test_claude_records_default_effort() {
    local project_dir

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT

    run_generate "$project_dir" ENGINE=claude
    assert_eq "0" "$RUN_STATUS" "claude generation should exit cleanly"
    assert_file_contains "$project_dir/model.log" "engine=claude model=claude-stub effort=default" "claude passes no --effort, so it should record default"
}

test_claude_records_main_model_not_side_call() {
    local project_dir

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT

    run_generate "$project_dir" ENGINE=claude GENERATE_STUB_MODE=sidecall
    assert_eq "0" "$RUN_STATUS" "claude generation should exit cleanly"
    assert_file_contains "$project_dir/model.log" "engine=claude model=claude-main-stub effort=default" "claude should record the model that read the context, not the first modelUsage key"
}

test_effort_from_id() {
    # shellcheck source=/dev/null
    . "$REPO_DIR/scripts/lib.sh"
    assert_eq "medium" "$(effort_from_id gpt-oss-120b-medium)" "a -medium suffix names the effort"
    assert_eq "xhigh" "$(effort_from_id gemini-3.8-flash-xhigh)" "xhigh must not read as high"
    assert_eq "default" "$(effort_from_id claude-sonnet-4-6)" "no suffix means no effort was requested"
    assert_eq "default" "$(effort_from_id gemini-3.7-flash-tiered)" "only effort words count as a suffix"
}

test_write_status_round_trips_values() {
    local project_dir

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT

    cd "$project_dir"
    PROJECT_DIR="$project_dir"
    STATE_DIR="$project_dir/state"
    STATUS_FILE="$project_dir/state/last_run.env"

    # shellcheck source=/dev/null
    . "$project_dir/scripts/lib.sh"
    write_status "needs_attention" "status-tests" "message with spaces, quotes, and \$dollar signs"

    unset LAST_RUN_TIMESTAMP LAST_RUN_STATUS LAST_RUN_CONTEXT LAST_RUN_MESSAGE LAST_RUN_COMMIT
    load_status_file "$STATUS_FILE"

    assert_eq "needs_attention" "$LAST_RUN_STATUS" "write_status should preserve the status"
    assert_eq "status-tests" "$LAST_RUN_CONTEXT" "write_status should preserve the context"
    assert_eq "message with spaces, quotes, and \$dollar signs" "$LAST_RUN_MESSAGE" "write_status should preserve shell-sensitive characters"
    assert_eq "unknown" "$LAST_RUN_COMMIT" "write_status should use unknown without a git HEAD"
    assert_match 'UTC$' "$LAST_RUN_TIMESTAMP" "write_status should record a UTC timestamp"
}

test_write_health_state_round_trips_values() {
    local project_dir

    project_dir="$(setup_project)"
    trap "rm -rf '$project_dir'" EXIT

    cd "$project_dir"
    PROJECT_DIR="$project_dir"
    STATE_DIR="$project_dir/state"
    HEALTH_STATE_FILE="$project_dir/state/health.env"

    # shellcheck source=/dev/null
    . "$project_dir/scripts/lib.sh"
    write_health_state "warning" "summary with spaces, brackets [ok], and \$dollar signs"

    unset LAST_HEALTH_TIMESTAMP LAST_HEALTH_STATUS LAST_HEALTH_SUMMARY
    load_status_file "$HEALTH_STATE_FILE"

    assert_eq "warning" "$LAST_HEALTH_STATUS" "write_health_state should preserve the status"
    assert_eq "summary with spaces, brackets [ok], and \$dollar signs" "$LAST_HEALTH_SUMMARY" "write_health_state should preserve shell-sensitive characters"
    assert_match 'UTC$' "$LAST_HEALTH_TIMESTAMP" "write_health_state should record a UTC timestamp"
}

test_health_summary_key_ignores_ages() {
    # shellcheck source=/dev/null
    . "$REPO_DIR/scripts/lib.sh"

    assert_eq "$(health_summary_key "claude engine stalled: last success 805h ago (threshold 13h)")" \
        "$(health_summary_key "claude engine stalled: last success 806h ago (threshold 13h)")" \
        "an age that ticks up should not count as a new failure"
    if [ "$(health_summary_key "claude engine stalled: last success 805h ago")" = \
        "$(health_summary_key "codex engine stalled: last success 805h ago")" ]; then
        printf 'ASSERTION FAILED: a different failure should change the key\n' >&2
        exit 1
    fi
}

setup_sync_repo() {
    local project_dir
    project_dir="$(mktemp -d)"

    mkdir -p "$project_dir/scripts" "$project_dir/notes"
    cp "$REPO_DIR/scripts/sync.sh" "$project_dir/scripts/sync.sh"
    cp "$REPO_DIR/scripts/lib.sh" "$project_dir/scripts/lib.sh"

    git -C "$project_dir" init -q
    git -C "$project_dir" config user.email "tests@example.invalid"
    git -C "$project_dir" config user.name "sync tests"

    printf 'haiku\n' > "$project_dir/haiku.txt"
    printf 'model\n' > "$project_dir/model.log"
    # Tracked paths that merely *end* in the automation's output names. The
    # dirty-worktree gate must treat these as a human's files, not its own.
    printf 'human notes\n' > "$project_dir/notes/my_haiku.txt"
    printf 'human log\n' > "$project_dir/test_model.log"
    printf 'unrelated\n' > "$project_dir/old.txt"
    git -C "$project_dir" add -A > /dev/null
    git -C "$project_dir" commit -qm "init" > /dev/null

    printf '%s\n' "$project_dir"
}

run_sync() {
    local project_dir="$1"

    set +e
    RUN_OUTPUT="$(
        env \
            PROJECT_DIR="$project_dir" \
            STATE_DIR="$project_dir/.runtime" \
            STATUS_FILE="$project_dir/.runtime/last_run.env" \
            LOCK_FILE="$project_dir/.runtime/kickstart.lock" \
            FETCH_RETRY_COUNT=1 \
            FETCH_RETRY_DELAY_SECONDS=0 \
            bash "$project_dir/scripts/sync.sh" 2>&1
    )"
    RUN_STATUS=$?
    set -e
}

test_sync_refuses_lookalike_dirty_path() {
    local project_dir
    local status_file

    project_dir="$(setup_sync_repo)"
    trap "rm -rf '$project_dir'" EXIT

    # A human mid-edit on their own file. The gate used to match the porcelain
    # lines with an end-anchored regex, so notes/my_haiku.txt was filtered out
    # as if it were the automation's haiku.txt and --autostash carried the edit
    # across the unattended rebase.
    printf 'HUMAN EDIT\n' >> "$project_dir/notes/my_haiku.txt"

    run_sync "$project_dir"
    assert_eq "1" "$RUN_STATUS" "a dirty lookalike path should stop the sync"

    status_file="$project_dir/.runtime/last_run.env"
    assert_file_exists "$status_file" "a refused sync should write status"

    # shellcheck source=/dev/null
    . "$status_file"
    assert_eq "sync_foreign_changes" "$LAST_RUN_STATUS" "notes/my_haiku.txt should trip the foreign-changes gate"
}

test_sync_refuses_lookalike_rename() {
    local project_dir
    local status_file

    project_dir="$(setup_sync_repo)"
    trap "rm -rf '$project_dir'" EXIT

    # Rename lines carry two paths, so the end-anchored regex matched on the
    # destination and swallowed the whole line. (A rename onto the real
    # top-level haiku.txt trips the gate too: its deleted source still shows.)
    git -C "$project_dir" mv old.txt src_haiku.txt

    run_sync "$project_dir"
    assert_eq "1" "$RUN_STATUS" "a staged rename to a lookalike path should stop the sync"

    status_file="$project_dir/.runtime/last_run.env"
    # shellcheck source=/dev/null
    . "$status_file"
    assert_eq "sync_foreign_changes" "$LAST_RUN_STATUS" "a rename ending in haiku.txt should trip the foreign-changes gate"
}

test_sync_allows_dirty_outputs() {
    local project_dir
    local status_file

    project_dir="$(setup_sync_repo)"
    trap "rm -rf '$project_dir'" EXIT

    # The normal mid-week state: only the automation's own outputs are dirty.
    # The gate must let this through (the run then stops at the fetch, since
    # the throwaway repo has no remote) — otherwise the daily sync never runs.
    printf 'more haiku\n' >> "$project_dir/haiku.txt"
    printf 'more model\n' >> "$project_dir/model.log"

    run_sync "$project_dir"
    assert_eq "1" "$RUN_STATUS" "the remote-less test repo should fail at the fetch"

    status_file="$project_dir/.runtime/last_run.env"
    # shellcheck source=/dev/null
    . "$status_file"
    assert_eq "sync_fetch_failed" "$LAST_RUN_STATUS" "dirty haiku.txt/model.log alone must pass the foreign-changes gate"
}

setup_weekly_repo() {
    local base_dir
    local project_dir
    base_dir="$(mktemp -d)"
    project_dir="$base_dir/clone"

    git init -q --bare "$base_dir/remote.git"
    git -C "$base_dir/remote.git" symbolic-ref HEAD refs/heads/main
    git init -q -b main "$project_dir"
    git -C "$project_dir" config user.email "tests@example.invalid"
    git -C "$project_dir" config user.name "weekly tests"
    git -C "$project_dir" remote add origin "$base_dir/remote.git"

    mkdir -p "$project_dir/scripts" "$project_dir/cron"
    cp "$REPO_DIR/cron/weekly-push.sh" "$project_dir/cron/weekly-push.sh"
    cp "$REPO_DIR/scripts/lib.sh" "$project_dir/scripts/lib.sh"
    printf '2026-01-01 08:00 | first haiku\n' > "$project_dir/haiku.txt"
    printf 'model\n' > "$project_dir/model.log"
    # -f: a global excludes file may ignore *.log; the real repo tracks it.
    git -C "$project_dir" add -f haiku.txt model.log cron scripts > /dev/null
    git -C "$project_dir" commit -qm "init" > /dev/null
    git -C "$project_dir" push -q origin main > /dev/null 2>&1

    printf '%s\n' "$base_dir"
}

run_weekly_push() {
    local project_dir="$1"

    set +e
    RUN_OUTPUT="$(
        env \
            PROJECT_DIR="$project_dir" \
            STATE_DIR="$project_dir/.runtime" \
            STATUS_FILE="$project_dir/.runtime/last_run.env" \
            LOCK_FILE="$project_dir/.runtime/kickstart.lock" \
            NOTIFY_CONFIG_FILE="$project_dir/.notify.env" \
            MAX_RETRIES=1 \
            RETRY_DELAY=0 \
            bash "$project_dir/cron/weekly-push.sh" 2>&1
    )"
    RUN_STATUS=$?
    set -e
}

test_weekly_push_commit_failure_alerts() {
    local base_dir
    local project_dir
    local status_file

    base_dir="$(setup_weekly_repo)"
    project_dir="$base_dir/clone"
    trap "rm -rf '$base_dir'" EXIT
    stub_notify "$project_dir"

    # A refused commit (here a hook; in life a missing identity, a full disk,
    # a stale index.lock) used to exit 0 as "noop" with no alert, and left
    # haiku.txt staged, which then broke the next run's rebase.
    printf '#!/bin/sh\necho "hook says no" >&2\nexit 1\n' > "$project_dir/.git/hooks/pre-commit"
    chmod +x "$project_dir/.git/hooks/pre-commit"
    printf '2026-01-02 08:00 | second haiku\n' >> "$project_dir/haiku.txt"

    run_weekly_push "$project_dir"
    assert_eq "1" "$RUN_STATUS" "a failed commit should fail the run"

    status_file="$project_dir/.runtime/last_run.env"
    # shellcheck source=/dev/null
    . "$status_file"
    assert_eq "commit_failed" "$LAST_RUN_STATUS" "a failed commit must not be reported as a no-op"
    assert_file_exists "$project_dir/notify.calls" "a failed commit should send an alert"
    assert_file_contains "$project_dir/notify.calls" "error|" "the alert should be an error"
    assert_file_contains "$project_dir/notify.calls" "hook says no" "the alert should say why git refused the commit"
    assert_eq "" "$(git -C "$project_dir" diff --cached --name-only)" "a failed commit should leave nothing staged"
    assert_eq " M haiku.txt" "$(git -C "$project_dir" status --porcelain --untracked-files=no)" "the new haiku should stay in the worktree"
}

test_weekly_push_index_lock_alerts() {
    local base_dir
    local project_dir
    local status_file

    base_dir="$(setup_weekly_repo)"
    project_dir="$base_dir/clone"
    trap "rm -rf '$base_dir'" EXIT
    stub_notify "$project_dir"

    # A stale index.lock makes git stash/add fail; under set -e that used to
    # end the run before finish(), with no status and no alert.
    printf '2026-01-02 08:00 | second haiku\n' >> "$project_dir/haiku.txt"
    : > "$project_dir/.git/index.lock"

    run_weekly_push "$project_dir"
    assert_eq "1" "$RUN_STATUS" "a git index failure should fail the run"

    status_file="$project_dir/.runtime/last_run.env"
    # shellcheck source=/dev/null
    . "$status_file"
    assert_eq "stash_failed" "$LAST_RUN_STATUS" "a refused stash should be reported"
    assert_file_exists "$project_dir/notify.calls" "a git index failure should send an alert"
}

test_weekly_push_commits_and_pushes() {
    local base_dir
    local project_dir
    local status_file

    base_dir="$(setup_weekly_repo)"
    project_dir="$base_dir/clone"
    trap "rm -rf '$base_dir'" EXIT
    stub_notify "$project_dir"

    printf '2026-01-02 08:00 | second haiku\n' >> "$project_dir/haiku.txt"

    run_weekly_push "$project_dir"
    assert_eq "0" "$RUN_STATUS" "a normal week should commit and push"

    status_file="$project_dir/.runtime/last_run.env"
    # shellcheck source=/dev/null
    . "$status_file"
    assert_eq "success" "$LAST_RUN_STATUS" "a pushed batch should report success"
    assert_eq "Weekly haiku: 2026-01-02 to 2026-01-02 (1 new)" "$(git -C "$base_dir/remote.git" log -1 --format=%s main)" "the batch should reach the remote"
    assert_file_missing "$project_dir/notify.calls" "a successful push should not alert"
}

run_test() {
    local name="$1"
    local label="${name#test_}"
    label="${label//_/ }"

    if ( "$name" ); then
        pass "$label"
    else
        fail "$label"
    fi
}

main() {
    # `bash tests/run.sh test_a test_b` runs only the named tests.
    if [ "$#" -gt 0 ]; then
        local name
        for name in "$@"; do
            if ! declare -F "$name" > /dev/null || [[ "$name" != test_* ]]; then
                printf 'Unknown test: %s\n' "$name" >&2
                exit 2
            fi
            run_test "$name"
        done
        printf '\nTest summary: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
        [ "$FAIL_COUNT" -eq 0 ]
        return
    fi

    run_test test_missing_prompt_file
    run_test test_invalid_engine
    run_test test_claude_failure
    run_test test_claude_auth_failure
    run_test test_empty_output
    run_test test_null_output
    run_test test_malformed_haiku
    run_test test_successful_generation
    run_test test_agy_successful_generation
    run_test test_agy_random_model_fallback
    run_test test_agy_unauthenticated
    run_test test_trailing_prose_rejected
    run_test test_agy_records_unknown_model
    run_test test_codex_runs_with_lean_context
    run_test test_codex_config_error_drops_agent_fields_first
    run_test test_codex_config_error_falls_back_to_defaults
    run_test test_codex_records_model_that_answered
    run_test test_codex_falls_back_to_pin_without_banner
    run_test test_codex_falls_back_when_pin_retired
    run_test test_codex_unpinned_fallback_records_banner_model
    run_test test_codex_all_models_unavailable
    run_test test_codex_other_failure_skips_fallback
    run_test test_claude_records_default_effort
    run_test test_claude_records_main_model_not_side_call
    run_test test_effort_from_id
    run_test test_write_status_round_trips_values
    run_test test_write_health_state_round_trips_values
    run_test test_health_summary_key_ignores_ages
    run_test test_sync_refuses_lookalike_dirty_path
    run_test test_sync_refuses_lookalike_rename
    run_test test_sync_allows_dirty_outputs
    run_test test_weekly_push_commit_failure_alerts
    run_test test_weekly_push_index_lock_alerts
    run_test test_weekly_push_commits_and_pushes
    run_test test_run_with_timeout_without_gnu_timeout
    run_test test_timed_out_cli_child_does_not_hold_lock
    run_test test_git_child_does_not_hold_lock

    printf '\nTest summary: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"

    if [ "$FAIL_COUNT" -ne 0 ]; then
        exit 1
    fi
}

main "$@"
