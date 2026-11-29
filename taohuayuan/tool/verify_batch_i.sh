#!/usr/bin/env bash
# Standard acceptance entrypoint for the external driver shell. No sandbox bypass.
set -uo pipefail
export TMPDIR="$HOME/.flutter-tmp"
mkdir -p "$TMPDIR"
task_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$task_root" || exit 1
task_evidence=${1:-"$TMPDIR/batch-I-standard-$(date -u +%Y%m%dT%H%M%SZ)"}
mkdir -p "$task_evidence"
task_evidence=$(cd "$task_evidence" && pwd)
task_head=$(git rev-parse HEAD)
task_report=0
[[ -s impl-batch-I-report.md ]] && git ls-files --error-unmatch impl-batch-I-report.md >/dev/null 2>&1 && task_report=1
task_commits=$(git rev-list --count dcef0db..HEAD -- lib test)
task_clean=0
git diff --quiet && git diff --cached --quiet && task_clean=1
task_analyze=-1
task_test=-1
task_status=failed
task_exit=1

# Flutter's harness itself needs a loopback listener. EPERM here means no test
# could run, so report an environment block instead of application failures.
if ! python3 - <<'PY' > "$task_evidence/environment.log" 2>&1
import socket
with socket.socket() as listener:
    listener.bind(('127.0.0.1', 0))
print('Loopback binding available for the standard Flutter test harness.')
PY
then
  task_status=blocked_environment
  task_exit=78
else
  "$HOME/flutter/bin/flutter" analyze --no-pub > "$task_evidence/analyze.log" 2>&1
  task_analyze=$?
  "$HOME/flutter/bin/flutter" test --no-pub --reporter expanded > "$task_evidence/test.log" 2>&1
  task_test=$?
  task_end_head=$(git rev-parse HEAD)
  if [[ "$task_report" == 1 && "$task_commits" -gt 0 && "$task_clean" == 1 &&
        "$task_analyze" == 0 && "$task_test" == 0 && "$task_head" == "$task_end_head" ]] &&
      git diff --quiet && git diff --cached --quiet; then
    task_status=passed
    task_exit=0
  fi
fi

python3 - "$task_evidence" "$task_status" "$task_head" "$(git rev-parse HEAD)" \
    "$task_report" "$task_commits" "$task_clean" "$task_analyze" "$task_test" <<'PY'
import json, pathlib, sys
directory, status, head, final_head, report, commits, clean, analyze, tests = sys.argv[1:]
result = {
    'status': status,
    'head': head,
    'final_head': final_head,
    'report_present_and_tracked': report == '1',
    'implementation_commits_since_dcef0db': int(commits),
    'tracked_tree_clean_at_start': clean == '1',
    'analyze_exit_code': None if analyze == '-1' else int(analyze),
    'full_test_exit_code': None if tests == '-1' else int(tests),
    'evidence_directory': directory,
}
path = pathlib.Path(directory) / 'summary.json'
path.write_text(json.dumps(result, ensure_ascii=False, indent=2) + '\n')
print(json.dumps(result, ensure_ascii=False, indent=2))
PY
exit "$task_exit"
