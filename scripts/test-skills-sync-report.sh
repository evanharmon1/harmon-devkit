#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d "${TMPDIR:-/tmp}/sync-report.XXXXXXXX")"
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/gh" <<'STUB'
#!/usr/bin/env bash
set -eu
case "$*" in
'pr list -R org/red '*) echo '[{"number":8,"isCrossRepository":false,"statusCheckRollup":[{"conclusion":"FAILURE"}]}]' ;;
'pr list '*) echo '[]' ;;
'run list -R org/.github '* | 'run list -R org/-demo '* | 'run list -R org/good '* | 'run list -R org/red '*) echo '[{"databaseId":4,"status":"completed","conclusion":"success"}]' ;;
'run list -R org/bad '*) echo '[{"databaseId":5,"status":"completed","conclusion":"failure"}]' ;;
'run list -R org/missing '*) echo '[]' ;;
'run view 5 -R org/bad --log-failed')
    echo 'unrelated private diagnostic'
    echo 'step timestamp sync-devkit-release: skills-sync-blocked pin=v0.79.1 gate=verify:skills'
    ;;
*) exit 2 ;;
esac
STUB
chmod +x "$tmp/gh"
export PATH="$tmp:$PATH"
scripts/skills-sync-report.sh org/.github org/-demo org/good >"$tmp/good"
grep -Fq $'org/.github\tsuccess' "$tmp/good"
grep -Fq $'org/-demo\tsuccess' "$tmp/good"
if scripts/skills-sync-report.sh org/.. >"$tmp/invalid" 2>&1; then exit 1; fi
grep -Fq 'Expected owner/repo' "$tmp/invalid"
if scripts/skills-sync-report.sh org/bad org/missing org/good >"$tmp/report"; then exit 1; fi
grep -Fq $'org/bad\tfailure\tv0.79.1\tverify:skills\thttps://github.com/org/bad/actions/runs/5' "$tmp/report"
grep -Fq $'org/missing\tunknown' "$tmp/report"
grep -Fq $'org/good\tsuccess' "$tmp/report"
if grep -q 'private diagnostic' "$tmp/report"; then exit 1; fi
if scripts/skills-sync-report.sh org/red >"$tmp/red"; then exit 1; fi
grep -Fq '#8 failing' "$tmp/red"
