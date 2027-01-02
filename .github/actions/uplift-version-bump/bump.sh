#!/usr/bin/env bash
# Logic of the "Compute release version" step in action.yml, kept in its own file
# so that bump.test.sh can run it. Env: BUMP, PREFIX, TIER, GITHUB_OUTPUT,
# GITHUB_RUN_NUMBER, GITHUB_RUN_ATTEMPT.
set -euo pipefail

# Validate before doing any work: the tier ends up inside a git tag, an image
# version and a release payload. LC_ALL=C so that [a-z] cannot match capitals.
TIER=${TIER:-}
if [ -n "$TIER" ] && ! (LC_ALL=C; [[ "$TIER" =~ ^[a-z0-9]+$ ]]); then
  echo "::error::Invalid tier '$TIER' — expected lowercase letters and digits only ([a-z0-9]+), e.g. dev, uat or prod."
  exit 1
fi

# Needs the full history and tags. actions/checkout defaults to a shallow
# clone with no tags, which silently yields v0.0.1 forever.
git fetch --tags --quiet origin || true
if [ -z "$(git tag --list "${PREFIX}*")" ] && [ "$(git rev-list --count HEAD 2>/dev/null || echo 0)" -le 1 ]; then
  echo "::warning::No tags and a shallow history — did the caller set fetch-depth: 0? Versions will restart from ${PREFIX}0.0.1."
fi

# sort -V gives the global highest semver. `git describe --abbrev=0` is
# topology-NEAREST and can pick a lower base on a merge-heavy history,
# producing a version that goes backwards.
#
# Only real releases count: vX.Y.Z, optionally with +build metadata. Tags such
# as v0.3.13-dev.40 are what non-prod tiers create (see the end of this file);
# counting them would let a dev build push the prod number forward.
PREFIX_RE=$(printf '%s' "$PREFIX" | sed 's/[][\.*^$(){}?+|]/\\&/g')
LATEST=$(git tag --list "${PREFIX}*" \
  | { grep -E "^${PREFIX_RE}[0-9]+\.[0-9]+\.[0-9]+(\+.*)?$" || true; } \
  | sort -V | tail -n1)
LATEST=${LATEST:-${PREFIX}0.0.0}
PREV="$LATEST"

# Strip SemVer build metadata before parsing. A repo may tag
# `v1.2.3+45` to carry a build number (an Android versionCode, say) in
# the tag, and splitting THAT on dots leaves PAT="3+45" — which bash
# then happily evaluates, so `$((PAT + 1))` is 49 and the version
# silently jumps. Everything after the first `+` is metadata by the
# SemVer spec and takes no part in ordering, so dropping it here is
# correct for those repos and a no-op for every repo tagging vX.Y.Z.
CORE=${LATEST%%+*}

IFS='.' read -r MAJ MIN PAT <<< "${CORE#$PREFIX}"
MAJ=${MAJ:-0}; MIN=${MIN:-0}; PAT=${PAT:-0}

# A marker in the PR title lands in the merge/squash commit message.
# Scan everything since the last tag so it is not lost when several PRs
# ship in one deploy.
if git rev-parse -q --verify "refs/tags/$LATEST" >/dev/null 2>&1; then
  RANGE="$LATEST..HEAD"
else
  RANGE="HEAD"
fi
MESSAGES=$(git log --format='%s%n%b' "$RANGE" 2>/dev/null || true)

# A commit that *describes* this convention is not *using* it. Seen for real
# (d-clean-mobile, 2026-09-27): the commit that introduced a release workflow
# explained itself with the line
#
#     [minor]/[major] in a commit message raises it
#
# and a plain `grep -F '[major]'` read that as a request. The release jumped
# 1.0.3 -> 2.0.0, and a version can never be walked back: App Store Connect and
# Play both refuse a number below one they have already seen, so 1.0.x was gone
# for good. It would have fired again on any commit that edits these docs.
#
# Two narrow rules, both aimed at a mention rather than a request:
#   1. a line naming BOTH markers is documentation — nobody asks for both at once
#   2. a marker glued to a slash is part of a phrase like `[minor]/[major]`
# Everything a person would actually type — `feat: rewrite [major]`,
# `[major] drop v1 API`, `fix(auth): [minor] add TOTP` — still matches.
CANDIDATES=$(grep -viE '\[minor\][^[:alnum:]]*\[major\]|\[major\][^[:alnum:]]*\[minor\]' \
  <<< "$MESSAGES" || true)

MARKER=""
if grep -qiE '(^|[^/])\[major\]([^/]|$)' <<< "$CANDIDATES"; then MARKER=major
elif grep -qiE '(^|[^/])\[minor\]([^/]|$)' <<< "$CANDIDATES"; then MARKER=minor
fi

# Say which line did it. The old version raised the number with no clue where
# the marker came from, which is why the false positive above took a release to
# notice instead of a glance at the log.
if [ -n "$MARKER" ]; then
  echo "marker [$MARKER] came from:"
  grep -iE "(^|[^/])\[$MARKER\]([^/]|$)" <<< "$CANDIDATES" | head -3 | sed 's/^/    /'
fi

rank() { case "$1" in major) echo 2 ;; minor) echo 1 ;; *) echo 0 ;; esac; }
LEVEL="${BUMP:-patch}"
if [ -n "$MARKER" ] && [ "$(rank "$MARKER")" -gt "$(rank "$LEVEL")" ]; then
  echo "Found [$MARKER] in a commit message since $LATEST — bumping $MARKER."
  LEVEL="$MARKER"
fi

case "$LEVEL" in
  major) MAJ=$((MAJ + 1)); MIN=0; PAT=0 ;;
  minor) MIN=$((MIN + 1)); PAT=0 ;;
  *)     PAT=$((PAT + 1)) ;;
esac

# Cap every part at 99: carry into the part on the left.
carry() {
  if [ "$PAT" -gt 99 ]; then MIN=$((MIN + 1)); PAT=0; fi
  if [ "$MIN" -gt 99 ]; then MAJ=$((MAJ + 1)); MIN=0; PAT=0; fi
}
carry

TAG="${PREFIX}${MAJ}.${MIN}.${PAT}"
# A tag can already exist when a previous deploy pushed it but the run
# was re-triggered, or when someone tagged by hand. Walk forward rather
# than failing the deploy.
#
# `$TAG+*` is checked as well: a repo that carries a build number in the
# tag has `v1.2.3+45` on the commit, and looking only for the bare
# `v1.2.3` would call that number free and hand it out twice.
taken() { [ -n "$(git tag --list "$TAG" "$TAG+*")" ]; }
while taken; do
  PAT=$((PAT + 1))
  carry
  TAG="${PREFIX}${MAJ}.${MIN}.${PAT}"
done

# Non-prod tiers do not claim a release number. The number is computed when a
# build STARTS but the tag is pushed when its deploy ENDS, so a prod run waiting
# in the queue and a dev run in between were handed the same vX.Y.Z (Web-Magic:
# both got 0.3.14, and v0.3.13-v0.3.15 ended up on dev commits). A dev/uat build
# is therefore a prerelease OF the number prod will get next, made unique by the
# run number.
if [ -n "$TIER" ] && [ "$TIER" != prod ]; then
  TAG="${TAG}-${TIER}.${GITHUB_RUN_NUMBER:-0}"
  # A re-run keeps its run number, so fall back to the attempt number and walk
  # forward from there.
  if taken; then
    STEM="$TAG"
    ATTEMPT=${GITHUB_RUN_ATTEMPT:-1}
    TAG="${STEM}.${ATTEMPT}"
    while taken; do
      ATTEMPT=$((ATTEMPT + 1))
      TAG="${STEM}.${ATTEMPT}"
    done
  fi
fi

{
  echo "tag=$TAG"
  echo "version=${TAG#$PREFIX}"
  echo "previous=$PREV"
} >> "$GITHUB_OUTPUT"
echo "$PREV → $TAG (bump=${BUMP:-patch}, applied=$LEVEL, tier=${TIER:-prod})"
