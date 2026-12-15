#!/usr/bin/env bash
# Rebase this fork, and the opendbc fork it pins, onto upstream sunnypilot.
#
#   1. rebase the opendbc fork branch onto the opendbc commit upstream sunnypilot pins
#   2. run the Ford car tests on the result
#   3. rebase this fork onto upstream sunnypilot master, pointing opendbc_repo at (1)
#   4. force-push both, opendbc first
#
# Nothing is pushed unless every step before it succeeded.
#
# Required env:
#   SP_DIR    checkout of the sunnypilot fork (full history, branch checked out)
#   ODBC_DIR  checkout of the opendbc fork (full history, branch checked out)
# Optional env: SP_UPSTREAM, ODBC_UPSTREAM, SP_BRANCH, ODBC_BRANCH, RUN_TESTS, DRY_RUN
set -euo pipefail

SP_UPSTREAM=${SP_UPSTREAM:-https://github.com/sunnypilot/sunnypilot.git}
ODBC_UPSTREAM=${ODBC_UPSTREAM:-https://github.com/sunnypilot/opendbc.git}
SP_BRANCH=${SP_BRANCH:-master}
ODBC_BRANCH=${ODBC_BRANCH:-ford-edge-mk2}
RUN_TESTS=${RUN_TESTS:-1}
DRY_RUN=${DRY_RUN:-0}
MAX_FORK_COMMITS=30  # sanity limit on how many commits the fork may carry on top of upstream

log() { echo "==> $*"; }
summary() { echo "$*"; if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then echo "$*" >> "$GITHUB_STEP_SUMMARY"; fi; }
fail() { summary "FAILED: $*"; exit 1; }

rebase_in_progress() {
  [ -d "$(git rev-parse --git-path rebase-merge)" ] || [ -d "$(git rev-parse --git-path rebase-apply)" ]
}

run_ford_tests() {
  (
    set +u
    cd "$ODBC_DIR"
    source ./setup.sh
    uv run --no-sync --with pytest --with hypothesis --with pytest-mock --with pytest-subtests --with parameterized \
      python -m pytest -q -p no:cacheprovider \
      opendbc/car/ford \
      opendbc/car/tests/test_car_interfaces.py \
      opendbc/car/tests/test_docs.py \
      opendbc/car/tests/test_fw_fingerprint.py \
      opendbc/sunnypilot/car/tests/test_car_list.py \
      -k "ford or Ford or FORD or docs or car_list"
  )
}

main() {
  : "${SP_DIR:?}" "${ODBC_DIR:?}"
  SP_DIR=$(cd "$SP_DIR" && pwd)
  ODBC_DIR=$(cd "$ODBC_DIR" && pwd)

  # ---- upstream sunnypilot ----
  cd "$SP_DIR"
  local sp_old pin
  sp_old=$(git rev-parse HEAD)
  git remote get-url upstream >/dev/null 2>&1 || git remote add upstream "$SP_UPSTREAM"
  git remote set-url upstream "$SP_UPSTREAM"
  local filter=()
  if [ "$(git config --get remote.origin.promisor || true)" = "true" ]; then
    # partial clone: let missing upstream blobs be fetched on demand from upstream too
    git config remote.upstream.promisor true
    git config remote.upstream.partialclonefilter blob:none
    filter=(--filter=blob:none)
  fi
  log "fetching upstream sunnypilot"
  git fetch --no-tags --no-recurse-submodules "${filter[@]}" upstream "+refs/heads/master:refs/remotes/upstream/master"
  pin=$(git rev-parse upstream/master:opendbc_repo)
  log "upstream sunnypilot $(git rev-parse --short upstream/master) pins opendbc ${pin:0:8}"

  # ---- opendbc: rebase fork commits onto the pinned commit ----
  cd "$ODBC_DIR"
  local odbc_old odbc_new n
  odbc_old=$(git rev-parse HEAD)
  git fetch --no-tags "$ODBC_UPSTREAM" master
  git cat-file -e "$pin^{commit}" 2>/dev/null || git fetch --no-tags "$ODBC_UPSTREAM" "$pin"
  if ! git rebase "$pin"; then
    git status --short || true
    git rebase --abort || true
    fail "opendbc: $ODBC_BRANCH does not rebase cleanly onto upstream opendbc ${pin:0:8}. Rebase it by hand and push."
  fi
  odbc_new=$(git rev-parse HEAD)
  n=$(git rev-list --count "$pin..HEAD")
  [ "$n" -le "$MAX_FORK_COMMITS" ] || fail "opendbc: $n commits on top of the upstream pin, expected at most $MAX_FORK_COMMITS"
  log "opendbc: $n fork commits on top of ${pin:0:8} (${odbc_old:0:8} -> ${odbc_new:0:8})"

  # ---- sunnypilot: rebase fork commits onto upstream master ----
  cd "$SP_DIR"
  local sp_new unmerged i=0
  git -c submodule.recurse=false rebase upstream/master || true
  while rebase_in_progress; do
    i=$((i + 1))
    [ "$i" -le 50 ] || { git rebase --abort || true; fail "sunnypilot: rebase did not converge"; }
    unmerged=$(git diff --name-only --diff-filter=U)
    if [ "$unmerged" != "opendbc_repo" ]; then
      git status --short || true
      git rebase --abort || true
      fail "sunnypilot: conflict outside the opendbc pointer ($(echo $unmerged)). Rebase by hand and push."
    fi
    # the only conflict is the submodule pointer: it always becomes the rebased opendbc commit
    git update-index --cacheinfo "160000,$odbc_new,opendbc_repo"
    if git diff --cached --quiet HEAD; then
      git -c submodule.recurse=false rebase --skip || true
    else
      GIT_EDITOR=true git -c submodule.recurse=false rebase --continue || true
    fi
  done
  git merge-base --is-ancestor upstream/master HEAD || fail "sunnypilot: rebase onto upstream master did not complete"

  if [ "$(git rev-parse HEAD:opendbc_repo)" != "$odbc_new" ]; then
    git update-index --cacheinfo "160000,$odbc_new,opendbc_repo"
    # reuse an earlier bump commit instead of stacking a new one per sync
    local amend=()
    if [ "$(git rev-list --count upstream/master..HEAD)" -gt 0 ] && [[ "$(git log -1 --format=%s)" == "opendbc: bump $ODBC_BRANCH to "* ]]; then
      amend=(--amend)
    fi
    git commit -q "${amend[@]}" -m "opendbc: bump $ODBC_BRANCH to ${odbc_new:0:8}"
  fi
  sp_new=$(git rev-parse HEAD)
  n=$(git rev-list --count upstream/master..HEAD)
  [ "$n" -le "$MAX_FORK_COMMITS" ] || fail "sunnypilot: $n commits on top of upstream, expected at most $MAX_FORK_COMMITS"
  log "sunnypilot: $n fork commits on top of upstream (${sp_old:0:8} -> ${sp_new:0:8})"
  git diff --stat upstream/master HEAD

  if [ "$odbc_new" = "$odbc_old" ] && [ "$sp_new" = "$sp_old" ]; then
    summary "Already up to date with upstream sunnypilot $(git rev-parse --short upstream/master)."
    return 0
  fi

  # ---- test, then push ----
  if [ "$RUN_TESTS" = "1" ]; then
    log "running Ford car tests"
    run_ford_tests || fail "Ford car tests failed on the rebased opendbc. Nothing was pushed."
  fi

  if [ "$DRY_RUN" = "1" ]; then
    summary "Dry run: would push opendbc $ODBC_BRANCH ${odbc_old:0:8} -> ${odbc_new:0:8} and sunnypilot $SP_BRANCH ${sp_old:0:8} -> ${sp_new:0:8}."
    return 0
  fi

  if [ "$odbc_new" != "$odbc_old" ]; then
    git -C "$ODBC_DIR" push --force-with-lease="$ODBC_BRANCH:$odbc_old" origin "HEAD:refs/heads/$ODBC_BRANCH"
  fi
  if [ "$sp_new" != "$sp_old" ]; then
    git -C "$SP_DIR" push --no-verify --force-with-lease="$SP_BRANCH:$sp_old" origin "HEAD:refs/heads/$SP_BRANCH"
  fi
  summary "Synced to upstream sunnypilot $(git -C "$SP_DIR" rev-parse --short upstream/master): opendbc $ODBC_BRANCH ${odbc_old:0:8} -> ${odbc_new:0:8}, sunnypilot $SP_BRANCH ${sp_old:0:8} -> ${sp_new:0:8}."
}

main "$@"
exit 0
