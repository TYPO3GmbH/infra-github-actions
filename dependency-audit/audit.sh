#!/usr/bin/env bash
#
# Audits the Composer (composer.lock) and npm (package-lock.json) dependencies in the current directory for known
# vulnerabilities. Findings and audit errors are sent to the Slack webhook in SLACK_WEBHOOK_URL and fail the step.
# Nothing is sent when the audit is clean.

set -euo pipefail

# Findings per package manager listed in the Slack message, the job log always contains all of them
max_lines=30

# Escapes the characters Slack treats as control characters in message text
jq_lib='def esc: tostring | gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;");'

if [[ -z "${SLACK_WEBHOOK_URL:-}" ]]; then
    echo "::error::The input slack-webhook-url is empty, pass the webhook URL from a secret."
    exit 1
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

report=''
errors=()
found=0
audited=0

# Adds a heading and the first max_lines lines of a finding list to the Slack report, prints all of them to the log
add_section() {
    local heading=$1 lines=$2 total
    echo "::group::$heading"
    printf '%s\n' "$lines"
    echo "::endgroup::"
    total=$(printf '%s\n' "$lines" | wc -l)
    report+="*$heading*"$'\n'"$(printf '%s\n' "$lines" | sed -n "1,${max_lines}p")"$'\n'
    if ((total > max_lines)); then
        report+="… and $((total - max_lines)) more, see the job log"$'\n'
    fi
}

if [[ -f composer.lock ]]; then
    audited=1
    # The exit code also signals findings and abandoned packages, so the JSON output decides whether the audit worked
    composer audit --locked --format=json --no-interaction >"$tmp/composer.json" 2>"$tmp/composer.err" || true
    if jq -e 'has("advisories")' "$tmp/composer.json" >/dev/null 2>&1; then
        count=$(jq '[.advisories[][]] | length' "$tmp/composer.json")
        if ((count > 0)); then
            found=$((found + count))
            lines=$(jq -r "$jq_lib"' .advisories[][]
                | (.cve // .advisoryId) as $id
                | "• `\(.packageName)` \(.affectedVersions | esc): "
                  + (if .link then "<\(.link)|\($id | esc)>" else ($id | esc) end)
                  + " \(.title // "" | esc)"' "$tmp/composer.json")
            add_section "Composer: $count advisories" "$lines"
        fi
    else
        cat "$tmp/composer.err" >&2
        errors+=("composer audit failed, see the job log")
    fi
fi

if [[ -f package-lock.json ]]; then
    audited=1
    # The exit code also signals findings, so the JSON output decides whether the audit worked
    npm audit --json --package-lock-only >"$tmp/npm.json" 2>"$tmp/npm.err" || true
    if jq -e '.metadata.vulnerabilities.total | numbers' "$tmp/npm.json" >/dev/null 2>&1; then
        count=$(jq '.metadata.vulnerabilities.total' "$tmp/npm.json")
        if ((count > 0)); then
            found=$((found + count))
            lines=$(jq -r "$jq_lib"' .vulnerabilities | to_entries[]
                | "• `\(.key)` \(.value.severity) \(.value.range | esc): "
                  + ([.value.via[]
                      | if type != "object" then "via `\(.)`"
                        elif .url then "<\(.url)|\(.title | esc)>"
                        else (.title | esc) end]
                     | unique | join(", "))' "$tmp/npm.json")
            add_section "npm: $count vulnerable packages" "$lines"
        fi
    else
        cat "$tmp/npm.json" "$tmp/npm.err" >&2
        errors+=("npm audit failed, see the job log")
    fi
elif [[ -f package.json ]]; then
    echo "::warning::package.json without package-lock.json, the npm dependencies are not audited."
fi

if ((audited == 0)); then
    errors+=("Neither composer.lock nor package-lock.json found in $PWD")
fi

if ((found == 0 && ${#errors[@]} == 0)); then
    echo "No known vulnerabilities found."
    exit 0
fi

for error in "${errors[@]}"; do
    echo "::error::$error"
    report+=":x: $error"$'\n'
done

repo_url="$GITHUB_SERVER_URL/$GITHUB_REPOSITORY"
run_url="$repo_url/actions/runs/$GITHUB_RUN_ID"
text=":rotating_light: *Dependency audit of <$repo_url|$GITHUB_REPOSITORY>* (<$run_url|run>)"$'\n'"$report"

jq -n --arg text "$text" '{text: $text}' >"$tmp/payload.json"
curl -fsS --retry 3 -o /dev/null -H 'Content-Type: application/json' --data @"$tmp/payload.json" "$SLACK_WEBHOOK_URL"

if ((found > 0)); then
    echo "::error::$found known vulnerabilities found, reported to Slack."
fi
exit 1
