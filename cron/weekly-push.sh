#!/bin/bash
# Weekly commit and push for accumulated haikus
set -euo pipefail

cd "$(dirname "$0")/.."

# shellcheck source=/dev/null
. scripts/lib.sh

MAX_RETRIES="${MAX_RETRIES:-3}"
RETRY_DELAY="${RETRY_DELAY:-5}"

ensure_project_dir
ensure_state_dir
load_notify_config

finish() {
    local exit_code="$1"
    local status="$2"
    local message="$3"

    write_status "$status" "weekly-commit" "$message"
    log "$message"
    if [ "$exit_code" -ne 0 ]; then
        scripts/notify.sh error "$PROJECT_NAME weekly-push failed" "$message" || true
    fi
    exit "$exit_code"
}

if ! acquire_project_lock; then
    finish 1 "lock_unavailable" "ERROR: Another repo job is already running"
fi
trap release_project_lock EXIT

# Stash uncommitted haiku + model-log changes before syncing
STASHED=0
if ! git diff --quiet -- haiku.txt model.log 2>/dev/null; then
    if ! git stash push -q -m "weekly-pre-sync" -- haiku.txt model.log; then
        finish 1 "stash_failed" "ERROR: Git stash failed before sync"
    fi
    STASHED=1
fi

# Fetch and rebase to stay current
log "Fetching latest changes..."
if ! run_with_timeout "$FETCH_TIMEOUT_SECONDS" git fetch "$REMOTE_NAME" "$BRANCH_NAME" > /dev/null 2>&1; then
    if [ "$STASHED" -eq 1 ]; then git stash pop -q 2>/dev/null || true; fi
    finish 1 "fetch_failed" "ERROR: Git fetch failed"
fi

if ! git rebase "$REMOTE_NAME/$BRANCH_NAME" > /dev/null 2>&1; then
    git rebase --abort > /dev/null 2>&1 || true
    if [ "$STASHED" -eq 1 ]; then git stash pop -q 2>/dev/null || true; fi
    finish 1 "rebase_failed" "ERROR: Git rebase failed, manual intervention needed"
fi

# Restore stashed haiku changes. A conflicting pop leaves markers in the
# worktree and slips through '|| true' — never commit those: restore a clean
# tree (the appends survive in the stash entry) and alert.
if [ "$STASHED" -eq 1 ]; then
    git stash pop -q 2>/dev/null || true
    if unmerged_paths_present; then
        git reset --hard HEAD > /dev/null 2>&1 || true
        finish 1 "stash_pop_conflict" "ERROR: Stash pop conflict after rebase; appends kept in git stash, run 'git stash pop' manually"
    fi
fi

# Check if haiku.txt or model.log has uncommitted changes
if git diff --quiet -- haiku.txt model.log 2>/dev/null; then
    finish 0 "noop" "No new haikus to commit"
fi

# Extract date range from new entries (POSIX sed/grep: no GNU-only -P)
NEW_DATES=$(git diff -- haiku.txt | sed -n 's/^+\([0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\}\).*/\1/p')
FIRST_NEW=$(printf '%s\n' "$NEW_DATES" | head -1)
LAST_NEW=$(printf '%s\n' "$NEW_DATES" | tail -1)
NEW_COUNT=$(printf '%s\n' "$NEW_DATES" | grep -c . || true)

if [ -n "$FIRST_NEW" ] && [ -n "$LAST_NEW" ]; then
    COMMIT_MSG="Weekly haiku: $FIRST_NEW to $LAST_NEW ($NEW_COUNT new)"
else
    COMMIT_MSG="Weekly haiku batch ($(date -u '+%Y-%m-%d'))"
fi

if ! git add haiku.txt model.log; then
    finish 1 "add_failed" "ERROR: Git add failed; new haikus left uncommitted in the worktree"
fi
# Decide "nothing to commit" from the index, so a commit git refuses (missing
# identity, a hook, a full disk, a stale index.lock) alerts instead of passing
# as a no-op. Unstage on failure: a staged haiku.txt is invisible to the next
# run's stash check and would make its rebase fail.
if git diff --cached --quiet; then
    finish 0 "noop" "Nothing to commit after staging"
fi
if ! COMMIT_OUTPUT="$(git commit -m "$COMMIT_MSG" 2>&1)"; then
    COMMIT_REASON="$(printf '%s\n' "$COMMIT_OUTPUT" | grep -v '^[[:space:]]*$' | tail -1 || true)"
    COMMIT_REASON="${COMMIT_REASON:-git printed no reason}"
    if git reset -q -- haiku.txt model.log > /dev/null 2>&1; then
        LEFT="new haikus left uncommitted in the worktree"
    else
        LEFT="unstaging also failed, haiku.txt may still be staged"
    fi
    finish 1 "commit_failed" "ERROR: Git commit failed ($COMMIT_REASON); $LEFT"
fi

log "Committed: $COMMIT_MSG"

# Push with retry logic
log "Pushing to GitHub..."
for attempt in $(seq 1 "$MAX_RETRIES"); do
    if run_with_timeout "$PUSH_TIMEOUT_SECONDS" git push "$REMOTE_NAME" "$BRANCH_NAME" > /dev/null 2>&1; then
        finish 0 "success" "Successfully pushed: $COMMIT_MSG"
    else
        if [ "$attempt" -lt "$MAX_RETRIES" ]; then
            log "Push failed (attempt $attempt/$MAX_RETRIES), retrying in ${RETRY_DELAY}s..."
            sleep "$RETRY_DELAY"
        else
            finish 1 "push_failed" "ERROR: Git push failed after $MAX_RETRIES attempts; commit kept locally"
        fi
    fi
done
