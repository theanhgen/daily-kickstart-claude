#!/bin/bash

# Daily Kickstart - CLI Version
# Generates a haiku and appends to haiku.txt (no git operations).
# Commits are handled separately by the weekly push job.
# Supports ENGINE=claude (default), ENGINE=codex, or ENGINE=agy.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/lib.sh"

ENGINE="${ENGINE:-claude}"
HAIKU_OUTPUT=""
HAIKU_ERROR=""
HAIKU_RAW=""
AGY_ERROR_HISTORY=""
CODEX_INSTRUCTIONS=""
# "unknown" (never "default") is the honest record when an engine does not
# report the model it used — see the codex/agy branches below.
HAIKU_MODEL="unknown"
# Reasoning effort, recorded next to the model. "default" means none was
# requested (the provider's default applied); "unknown" means we cannot say.
HAIKU_EFFORT="unknown"

cleanup() {
    [ -n "$HAIKU_OUTPUT" ] && rm -f "$HAIKU_OUTPUT"
    [ -n "$HAIKU_ERROR" ] && rm -f "$HAIKU_ERROR"
    [ -n "$HAIKU_RAW" ] && rm -f "$HAIKU_RAW"
    [ -n "$AGY_ERROR_HISTORY" ] && rm -f "$AGY_ERROR_HISTORY"
    [ -n "$CODEX_INSTRUCTIONS" ] && rm -f "$CODEX_INSTRUCTIONS"
    release_project_lock
}
trap cleanup EXIT

finish() {
    local exit_code="$1"
    local status="$2"
    local message="$3"

    write_status "$status" "kickstart-cli" "$message"
    log "$message"
    exit "$exit_code"
}

ensure_project_dir || finish 1 "project_dir_failed" "ERROR: Cannot access project directory: $PROJECT_DIR"
ensure_state_dir

if ! acquire_project_lock; then
    finish 1 "lock_unavailable" "ERROR: Another instance is already running"
fi

# Generate timestamp
TIMESTAMP="$(timestamp_utc)"
log "Generating haiku at $TIMESTAMP..."

# Create temp files for Claude output
HAIKU_OUTPUT=$(mktemp)
HAIKU_ERROR=$(mktemp)
HAIKU_RAW=$(mktemp)
AGY_ERROR_HISTORY=$(mktemp)

# Read user prompt
PROMPT_FILE="$SCRIPT_DIR/session_prompt.txt"
if [ ! -f "$PROMPT_FILE" ]; then
    finish 1 "prompt_missing" "ERROR: $PROMPT_FILE not found"
fi
USER_PROMPT="$(cat "$PROMPT_FILE")"

# Generate haiku with proper error separation
case "$ENGINE" in
    claude)
        # JSON output also reveals which model actually answered (modelUsage).
        # Keep the context down to the poem: no tools, no skills, no thinking,
        # the default output style, no side calls, and an empty directory
        # outside the repo and $HOME, so no project memory, CLAUDE.md or git
        # state is loaded either (that context is what made the haikus about
        # the Pi). The model still sees the directory's name, so keep it
        # opaque. Measured 2026-09-19 on the Pi: ~18k -> ~500 input tokens,
        # $0.18 (Opus 5, default) -> $0.0013 (Sonnet 5) a run at list price.
        CLAUDE_EMPTY_DIR="${TMPDIR:-/tmp}/dkc-c"
        mkdir -p "$CLAUDE_EMPTY_DIR" || finish 1 "claude_failed" "ERROR: Cannot create $CLAUDE_EMPTY_DIR"
        CLAUDE_ARGS=(-p --output-format json)
        [ -n "$CLAUDE_MODEL" ] && CLAUDE_ARGS+=(--model "$CLAUDE_MODEL")
        if ! (
            cd "$CLAUDE_EMPTY_DIR" || exit 1
            export CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
            run_with_timeout "$CLAUDE_TIMEOUT_SECONDS" "$CLAUDE_BIN" "${CLAUDE_ARGS[@]}" \
                --tools "" --disable-slash-commands --settings '{"outputStyle":"default","alwaysThinkingEnabled":false}' \
                --system-prompt "Output only the haiku, nothing else. No preamble, no explanation, just three lines." \
                "$USER_PROMPT"
        ) > "$HAIKU_RAW" 2> "$HAIKU_ERROR"; then
            log "ERROR: Claude CLI failed"
            cat "$HAIKU_ERROR" >&2
            # Auth/session failures often exit non-zero with empty stderr and
            # the real reason buried in the JSON on stdout instead — surface
            # it too so cron logs are actually diagnosable.
            cat "$HAIKU_RAW" >&2
            if grep -qiE 'OAuth token has expired|invalid_grant|not authenticated|Please run.*login|Invalid API key|authentication_error|Unauthorized' "$HAIKU_ERROR" "$HAIKU_RAW"; then
                finish 1 "claude_auth_failed" "ERROR: Claude CLI authentication failed — run 'claude /login'"
            fi
            finish 1 "claude_failed" "ERROR: Claude CLI failed or timed out"
        fi
        node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{try{process.stdout.write((JSON.parse(d).result||"")+"\n")}catch{}})' < "$HAIKU_RAW" > "$HAIKU_OUTPUT" 2>/dev/null
        # modelUsage can also list the CLI's own side calls (claude-haiku-4-5
        # on ~900 input tokens, before nonessential traffic was disabled),
        # often first. The model that wrote the haiku is the one that read the
        # harness context, so take the model with the most input tokens, not
        # the first key.
        HAIKU_MODEL="$(node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{try{const u=JSON.parse(d).modelUsage||{};const n=m=>(m.inputTokens||0)+(m.cacheReadInputTokens||0)+(m.cacheCreationInputTokens||0);process.stdout.write(Object.keys(u).sort((a,b)=>n(u[b])-n(u[a]))[0]||"unknown")}catch{process.stdout.write("unknown")}})' < "$HAIKU_RAW" 2>/dev/null || echo unknown)"
        # No --effort is passed, so the CLI's default applies.
        HAIKU_EFFORT="default"
        ;;
    codex)
        # The pin first, then CODEX_FALLBACK_MODELS in order. Only a "model
        # unavailable / CLI too old" rejection moves on to the next model; a
        # timeout or any other failure stops, as it would on every model.
        CODEX_MODEL_QUEUE="${CODEX_MODEL:-__default__}"
        for _model in $CODEX_FALLBACK_MODELS; do
            [ "$_model" != "${CODEX_MODEL:-__default__}" ] && CODEX_MODEL_QUEUE="$CODEX_MODEL_QUEUE $_model"
        done
        # Same idea as the claude branch: keep the context down to the poem.
        # Unflagged, codex sends its full agent harness with a haiku request:
        # a 17.7k-char base prompt, the memories folder guide, the skills list,
        # sandbox and environment notes, and the shell/patch/plan/web tools.
        # Measured 2026-10-19 on the Pi (codex-cli 0.163.0): 15,686 -> 2,377
        # input tokens a run (gpt-5.6-sol, low). What remains is the prompt and
        # the exec/wait/request_user_input tools the model's tool mode brings,
        # which no setting turned off. -C keeps codex out of the repo (no
        # AGENTS.md, no git state) and is a plain CLI flag, so it is always
        # passed. Every other switch goes through -c, never --disable:
        # --disable exits 1 on a feature name the installed CLI does not know,
        # and update-clis.sh can install one that dropped a name. -c ignores
        # an unknown top-level key or feature flag (it just stops trimming),
        # but aborts with "Error loading config.toml" on a known key of the
        # wrong type, or on a field the multi_agent_v2 table does not have.
        # So the switches come in two tiers, and each config error drops the
        # more fragile tier left and retries the same model: a future CLI
        # costs tokens, never the haiku, and says so once.
        CODEX_EMPTY_DIR="${TMPDIR:-/tmp}/dkc-c"
        mkdir -p "$CODEX_EMPTY_DIR" || finish 1 "codex_failed" "ERROR: Cannot create $CODEX_EMPTY_DIR"
        CODEX_INSTRUCTIONS=$(mktemp)
        printf '%s\n' "Output only the haiku, nothing else. No preamble, no explanation, just three lines." > "$CODEX_INSTRUCTIONS"
        CODEX_TRIM_ARGS=(
            -c "model_instructions_file=$CODEX_INSTRUCTIONS"
            -c include_permissions_instructions=false
            -c include_environment_context=false
            -c include_apps_instructions=false
            -c include_collaboration_mode_instructions=false
            -c skills.include_instructions=false
            -c web_search=disabled
        )
        for _feature in memories multi_agent plugins apps tool_suggest skill_search goals \
            image_generation browser_use computer_use shell_tool unified_exec view_image sleep_tool; do
            CODEX_TRIM_ARGS+=(-c "features.$_feature=false")
        done
        # multi_agent_v2 is a table, not a flag: "=false" leaves its ~2.5k-char
        # team preamble and agent tools in place; these fields remove them.
        # They are the fragile tier: one renamed field fails config loading.
        CODEX_AGENT_TRIM_ARGS=()
        for _setting in enabled=false usage_hint_enabled=false wait_agent_enabled=false \
            'usage_hint_text=""' 'root_agent_usage_hint_text=""' 'subagent_usage_hint_text=""' \
            'multi_agent_mode_hint_text=""' disable_direct_message=true disable_native_tools=true; do
            CODEX_AGENT_TRIM_ARGS+=(-c "features.multi_agent_v2.$_setting")
        done
        CODEX_TRIM_DROPPED=""
        codex_attempt() {
            # Not --ephemeral: burnrate's codex collector reads the saved
            # session file, and without one codex haiku never reach the dashboard.
            # The +-guards keep bash 3.2 (macOS) from calling an emptied array unbound.
            CODEX_ARGS=(exec --skip-git-repo-check -C "$CODEX_EMPTY_DIR"
                ${CODEX_TRIM_ARGS[@]+"${CODEX_TRIM_ARGS[@]}"}
                ${CODEX_AGENT_TRIM_ARGS[@]+"${CODEX_AGENT_TRIM_ARGS[@]}"})
            [ "$1" != "__default__" ] && CODEX_ARGS+=(-m "$1")
            [ -n "$CODEX_REASONING" ] && CODEX_ARGS+=(-c "model_reasoning_effort=$CODEX_REASONING")
            CODEX_ARGS+=(-o "$HAIKU_OUTPUT")
            # Each attempt starts clean, as the agy branch does: a failed
            # attempt's partial output must not pass for the next one's.
            : > "$HAIKU_OUTPUT"
            # < /dev/null: codex exec reads stdin and hangs on an open pipe.
            run_with_timeout "$CODEX_TIMEOUT_SECONDS" "$CODEX_BIN" "${CODEX_ARGS[@]}" \
                "Output only a haiku, nothing else. No preamble, no explanation, just three lines. $USER_PROMPT" \
                < /dev/null 2> "$HAIKU_ERROR"
        }
        CODEX_USED_MODEL=""
        for _model in $CODEX_MODEL_QUEUE; do
            if codex_attempt "$_model"; then
                CODEX_USED_MODEL="$_model"
                break
            fi
            while grep -qiE 'Error loading config|unknown configuration field' "$HAIKU_ERROR"; do
                if [ "${#CODEX_AGENT_TRIM_ARGS[@]}" -gt 0 ]; then
                    CODEX_AGENT_TRIM_ARGS=()
                    CODEX_TRIM_DROPPED="the multi_agent_v2 fields"
                elif [ "${#CODEX_TRIM_ARGS[@]}" -gt 0 ]; then
                    CODEX_TRIM_ARGS=()
                    CODEX_TRIM_DROPPED="every -c trimming switch"
                else
                    break
                fi
                log "WARNING: codex rejected a context-trimming switch; retrying without $CODEX_TRIM_DROPPED"
                cat "$HAIKU_ERROR" >&2
                if codex_attempt "$_model"; then
                    CODEX_USED_MODEL="$_model"
                    break 2
                fi
            done
            log "ERROR: Codex CLI failed (model $_model)"
            cat "$HAIKU_ERROR" >&2
            # Distinguish "the CLI is out of date / model unavailable" (needs
            # an upgrade or a CODEX_MODEL pin) from a plain timeout, so the
            # operator alert is actionable.
            if ! grep -qiE 'requires a newer version|not supported|please upgrade|does not exist or you do not have access' "$HAIKU_ERROR"; then
                finish 1 "codex_failed" "ERROR: Codex CLI failed or timed out"
            fi
            log "WARNING: codex model $_model unavailable — trying next fallback"
        done
        if [ -z "$CODEX_USED_MODEL" ]; then
            finish 1 "codex_needs_upgrade" "ERROR: Codex CLI out of date or model unavailable — run 'codex update' or set CODEX_MODEL"
        fi
        # Warn once per broken pin, not every cycle: the state file remembers
        # which pin was reported and is cleared when the pin works again.
        CODEX_FALLBACK_STATE="$STATE_DIR/codex_fallback"
        if [ "$CODEX_USED_MODEL" = "${CODEX_MODEL:-__default__}" ]; then
            rm -f "$CODEX_FALLBACK_STATE"
        elif [ "$(cat "$CODEX_FALLBACK_STATE" 2>/dev/null)" != "${CODEX_MODEL:-__default__}" ]; then
            "$SCRIPT_DIR/notify.sh" warning "$PROJECT_NAME codex fell back" \
                "Pin ${CODEX_MODEL:-__default__} is unavailable; this haiku came from $CODEX_USED_MODEL. Update CODEX_MODEL in scripts/lib.sh." || true
            printf '%s\n' "${CODEX_MODEL:-__default__}" > "$CODEX_FALLBACK_STATE"
        fi
        # Same once-only rule for lost trimming: it costs tokens every cycle
        # but fails nothing, so without an alert nobody would notice.
        CODEX_TRIM_STATE="$STATE_DIR/codex_trim_fallback"
        if [ -z "$CODEX_TRIM_DROPPED" ]; then
            rm -f "$CODEX_TRIM_STATE"
        elif [ "$(cat "$CODEX_TRIM_STATE" 2>/dev/null)" != "$CODEX_TRIM_DROPPED" ]; then
            "$SCRIPT_DIR/notify.sh" warning "$PROJECT_NAME codex lost its context trimming" \
                "The installed codex rejected $CODEX_TRIM_DROPPED, so haiku run without them and cost more tokens. Check the -c switches in scripts/generate.sh against 'codex features list'." || true
            printf '%s\n' "$CODEX_TRIM_DROPPED" > "$CODEX_TRIM_STATE"
        fi
        # codex exec prints a startup banner to stderr ("model: gpt-5.6-sol")
        # naming the model that actually answered. Record that, not the
        # configured pin: an unpinned run silently rolls to the provider
        # default (verified: gpt-5.5), and catching that roll is the whole
        # reason model.log exists. Fall back to the pin, then to "unknown" —
        # never "default", which would imply a reading we did not take.
        HAIKU_MODEL="$(awk '/^model:/ { print $2; exit }' "$HAIKU_ERROR" 2>/dev/null || true)"
        _codex_pin="${CODEX_USED_MODEL#__default__}"
        HAIKU_MODEL="${HAIKU_MODEL:-${_codex_pin:-unknown}}"
        # Same banner, same rule: "reasoning effort: low" is what ran, the
        # configured CODEX_REASONING only the fallback.
        HAIKU_EFFORT="$(awk '/^reasoning effort:/ { print $3; exit }' "$HAIKU_ERROR" 2>/dev/null || true)"
        HAIKU_EFFORT="${HAIKU_EFFORT:-${CODEX_REASONING:-unknown}}"
        ;;
    agy)
        # agy -p reads stdin until EOF; without </dev/null it hangs on the
        # inherited pipe under cron until the timeout fires.
        # --dangerously-skip-permissions: since v1.1.28, agy asks before
        # fetching URLs or calling tools — a permission prompt blocks forever
        # without a TTY. Safe here because the task is a one-line haiku prompt.

        # Build model list: primary first, then fallbacks in random order so
        # quota pressure is spread across providers rather than always hitting
        # Claude before GPT-OSS (or vice versa).
        _shuffled_fallbacks=""
        if [ -n "$AGY_FALLBACK_MODELS" ]; then
            _fallback_models=()
            read -r -a _fallback_models <<< "$AGY_FALLBACK_MODELS"
            while [ "${#_fallback_models[@]}" -gt 0 ]; do
                _fallback_index=$((RANDOM % ${#_fallback_models[@]}))
                if [ "${_fallback_models[$_fallback_index]}" != "$AGY_MODEL" ]; then
                    _shuffled_fallbacks="$_shuffled_fallbacks ${_fallback_models[$_fallback_index]}"
                fi
                _fallback_models=(
                    "${_fallback_models[@]:0:_fallback_index}"
                    "${_fallback_models[@]:_fallback_index+1}"
                )
            done
        fi
        AGY_MODEL_QUEUE="${AGY_MODEL:-__default__} $_shuffled_fallbacks"

        _agy_quota_re='quota|rate.?limit|resource.?exhausted|429|503|unavailable|model.*not.*available|no model'
        _agy_upgrade_re='requires a newer version|not supported|please upgrade|no longer supported'

        AGY_SUCCESS=0
        HAIKU_MODEL="unknown"
        for _model in $AGY_MODEL_QUEUE; do
            # Build --model flag; omit it entirely for the agy default so we
            # don't pin to whatever "gemini-3.8-flash" is called today.
            _agy_args=(--dangerously-skip-permissions)
            _model_label="default"
            if [ "$_model" != "__default__" ]; then
                _agy_args+=(--model "$_model")
                _model_label="$_model"
            fi
            _agy_args+=(-p "Output only the haiku, nothing else. No preamble, no explanation, just three lines. $USER_PROMPT")

            log "Trying agy model: $_model_label"
            # Reset temp files for each attempt.
            : > "$HAIKU_OUTPUT"; : > "$HAIKU_ERROR"

            if run_with_timeout "$AGY_TIMEOUT_SECONDS" "$AGY_BIN" \
                    "${_agy_args[@]}" \
                    < /dev/null > "$HAIKU_OUTPUT" 2> "$HAIKU_ERROR"; then
                AGY_SUCCESS=1
                if [ "$_model" = "__default__" ]; then
                    HAIKU_MODEL="unknown"
                    HAIKU_EFFORT="unknown"
                else
                    HAIKU_MODEL="$_model_label"
                    # agy takes no --effort here; a pinned id may name one.
                    HAIKU_EFFORT="$(effort_from_id "$_model_label")"
                fi
                break
            fi

            # Surface the error for diagnostics.
            cat "$HAIKU_ERROR" >&2
            cat "$HAIKU_ERROR" >> "$AGY_ERROR_HISTORY"

            # Check for quota / availability errors that warrant trying the next model.
            # This runs before the upgrade check: a 429 says "Please upgrade your
            # subscription", which is a quota problem, not an outdated CLI.
            if grep -qiE "$_agy_quota_re" "$HAIKU_ERROR"; then
                log "WARNING: agy model $_model_label quota/availability error — trying next fallback"
                continue
            fi

            # Check for hard errors that mean fallback won't help.
            if grep -qiE "$_agy_upgrade_re" "$HAIKU_ERROR"; then
                finish 1 "agy_needs_upgrade" "ERROR: Antigravity CLI out of date or tier unsupported — run 'agy update'"
            fi

            # Any other error (timeout / auth / unknown): stop immediately, no fallback.
            log "ERROR: Antigravity CLI failed on model $_model_label (non-quota error)"
            finish 1 "agy_failed" "ERROR: Antigravity CLI failed or timed out"
        done

        if [ "$AGY_SUCCESS" -eq 0 ]; then
            # Quota lines are dropped first so their "please upgrade" wording
            # doesn't pass for an outdated CLI.
            if grep -viE "$_agy_quota_re" "$AGY_ERROR_HISTORY" | grep -qiE "$_agy_upgrade_re"; then
                finish 1 "agy_needs_upgrade" "ERROR: Antigravity CLI out of date or tier unsupported — run 'agy update'"
            fi
            log "ERROR: All agy models exhausted (tried: $AGY_MODEL_QUEUE)"
            finish 1 "agy_all_models_failed" "ERROR: All agy models hit quota/availability limits — wait for the reset, 'agy update' won't help"
        fi

        # agy prints an OAuth login blob to stdout and still exits 0 when
        # unauthenticated; guard so we never append that to haiku.txt.
        if grep -qiE 'Authentication required|authentication timed out' "$HAIKU_OUTPUT"; then
            log "ERROR: Antigravity CLI not authenticated"
            cat "$HAIKU_OUTPUT" >&2
            finish 1 "agy_unauthenticated" "ERROR: Antigravity CLI not authenticated (run 'agy -p test' to log in)"
        fi
        # agy JSON output (conversation_id/status/response/usage) does not expose
        # the model id, so we record whatever model we pinned — or "unknown" for
        # the agy default — rather than implying a reading we never took.
        ;;

    omniroute)
        # OpenAI-compatible chat call against local OmniRoute or the tailnet proxy.
        _omni_url="${OMNIROUTE_BASE_URL%/}/chat/completions"
        _omni_payload="$(python3 -c '
import json, sys
print(json.dumps({
    "model": sys.argv[1],
    "max_tokens": 4096,
    "messages": [
        {"role": "system", "content": "Output only the haiku, nothing else. No preamble, no explanation, just three lines."},
        {"role": "user", "content": sys.argv[2]},
    ],
}))
' "$OMNIROUTE_MODEL" "$USER_PROMPT")"
        _omni_curl_args=(-sS --fail-with-body --max-time "$OMNIROUTE_TIMEOUT_SECONDS"
            -H "Content-Type: application/json")
        [ -n "$OMNIROUTE_API_KEY" ] && _omni_curl_args+=(-H "Authorization: Bearer $OMNIROUTE_API_KEY")
        if ! curl "${_omni_curl_args[@]}" -d "$_omni_payload" "$_omni_url" > "$HAIKU_RAW" 2> "$HAIKU_ERROR"; then
            log "ERROR: OmniRoute request failed (model $OMNIROUTE_MODEL)"
            cat "$HAIKU_ERROR" >&2
            cat "$HAIKU_RAW" >&2
            finish 1 "omniroute_failed" "ERROR: OmniRoute request failed for $OMNIROUTE_MODEL"
        fi
        python3 -c '
import json, re, sys
d = json.load(sys.stdin)
txt = ((d.get("choices") or [{}])[0].get("message") or {}).get("content") or ""
txt = re.sub(r"<think>.*?</think>", "", txt, flags=re.S | re.I).strip()
txt = re.sub(r"^```[^\n]*\n|\n```$", "", txt).strip()
sys.stdout.write(txt + "\n")
' < "$HAIKU_RAW" > "$HAIKU_OUTPUT" 2> "$HAIKU_ERROR"
        HAIKU_MODEL="$(python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    print(d.get("model") or sys.argv[1])
except Exception:
    print(sys.argv[1])
' "$OMNIROUTE_MODEL" < "$HAIKU_RAW" 2>/dev/null || echo "$OMNIROUTE_MODEL")"
        HAIKU_EFFORT="$(effort_from_id "$HAIKU_MODEL")"
        ;;

    *)
        finish 1 "invalid_engine" "ERROR: Unknown ENGINE=$ENGINE (use claude, codex, agy, or omniroute)"
        ;;
esac

# Extract and validate haiku (exactly 3 non-empty lines). Take *every*
# non-empty line: slicing here (the old `tail -3`) silently dropped the
# haiku's first line whenever an engine added a sign-off, and committed the
# prose in its place — the count stayed 3, so the guard below never fired.
HAIKU=$(awk 'NF' "$HAIKU_OUTPUT")
LINE_COUNT=$(printf '%s\n' "$HAIKU" | awk 'NF { count++ } END { print count + 0 }')

if [ -z "$HAIKU" ] || [ "$HAIKU" = "null" ]; then
    log "ERROR: $ENGINE returned empty or null output"
    cat "$HAIKU_OUTPUT" >&2
    finish 1 "haiku_empty" "ERROR: $ENGINE returned empty or null output"
fi

# A non-3-line entry corrupts haiku.txt parsing downstream (build-site.py
# reads exactly three body lines per entry) — better to lose one cycle.
if [ "$LINE_COUNT" -ne 3 ]; then
    log "ERROR: $ENGINE returned $LINE_COUNT lines (expected 3)"
    cat "$HAIKU_OUTPUT" >&2
    finish 1 "haiku_malformed" "ERROR: $ENGINE returned $LINE_COUNT lines (expected 3)"
fi

# Record which model wrote this haiku in the persistent model.log (never
# rotated, not in haiku.txt) so a future mood/sentiment trend can be
# attributed to model changes over time.
printf '%s engine=%s model=%s effort=%s\n' "$TIMESTAMP" "$ENGINE" "${HAIKU_MODEL:-unknown}" \
    "${HAIKU_EFFORT:-unknown}" >> "$MODEL_LOG"

# Append to haiku.txt with clean format
{
    echo ""
    echo "$TIMESTAMP [$ENGINE]"
    echo "$HAIKU"
} >> haiku.txt

finish 0 "success" "Haiku [$ENGINE] appended to haiku.txt"
