#!/usr/bin/env bash
# Personal fork: merge the latest stable upstream release into a sync branch and open a pull request
# (docs/PERSONAL_FORK.md). Idempotent: Git ancestry is the only state. A release already in main is a
# no-op, an existing sync branch or pull request is reused, and a conflict is reported once and never
# committed. Runs from .github/workflows/fork-upstream-sync.yml, or locally:
#
#   .github/fork/sync-upstream.sh [vX.Y.Z]     # needs git, gh (authenticated) and an 'upstream' remote
set -euo pipefail

UPSTREAM_REPO="ryanbr/noop"
requested="${1:-}"
# Explicit: `gh repo view` prefers a remote named "upstream" and would file issues on ryanbr/noop.
repo="${GITHUB_REPOSITORY:-$(git remote get-url origin | sed -E 's#^(git@github\.com:|https://github\.com/)##; s#\.git$##')}"
[ "$repo" != "$UPSTREAM_REPO" ] || { echo "::error::origin is $UPSTREAM_REPO; run this from the fork." >&2; exit 1; }
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"

say() { echo "$*"; echo "$*" >> "$summary"; }
die() { echo "::error::$*"; echo "**Failed:** $*" >> "$summary"; exit 1; }

git remote get-url upstream >/dev/null 2>&1 || git remote add upstream "https://github.com/$UPSTREAM_REPO.git"
git fetch --quiet origin main

# 1. The release to integrate: newest stable (non-draft, non-prerelease), or an explicit stable tag.
if [ -n "$requested" ]; then
  release="$(gh api "repos/$UPSTREAM_REPO/releases/tags/$requested")" || die "No upstream release named $requested."
  [ "$(jq -r '.prerelease or .draft' <<<"$release")" = false ] || die "$requested is a prerelease or draft; only stable releases are synced."
else
  release="$(gh api "repos/$UPSTREAM_REPO/releases/latest")"
fi
tag="$(jq -r .tag_name <<<"$release")"
release_url="$(jq -r .html_url <<<"$release")"
release_target="$(jq -r .target_commitish <<<"$release")"

# 2. Resolve the tag to its commit, fetching its history into a private namespace.
git fetch --quiet --no-tags upstream "+refs/tags/$tag:refs/upstream-tags/$tag"
sha="$(git rev-parse "refs/upstream-tags/$tag^{commit}")"
say "Upstream release $tag -> $sha"

# A moved tag is reported, never trusted: the release record and every earlier sync recorded the commit.
if [[ "$release_target" =~ ^[0-9a-f]{40}$ ]] && [ "$release_target" != "$sha" ]; then
  die "Upstream tag $tag points to $sha but its release targets $release_target. The tag was moved; check upstream before syncing."
fi
recorded="$(git log origin/main --grep="^Upstream-Release: $tag\$" --format='%(trailers:key=Upstream-Commit,valueonly)' | head -1 | tr -d '[:space:]')"
if [ -n "$recorded" ] && [ "$recorded" != "$sha" ]; then
  die "Upstream tag $tag now points to $sha, but main integrated it as $recorded. The tag was moved after integration."
fi

# 3. The newest stable release main already contains, for the PR description and the downgrade guard.
previous="" previous_sha=""
# tag -> commit, peeling annotated tags ("refs/tags/x^{}" wins over "refs/tags/x").
upstream_tags="$(git ls-remote --tags upstream | awk '{ t = $2; sub("refs/tags/", "", t); p = sub(/\^\{\}$/, "", t)
  if (p || !(t in c)) c[t] = $1 } END { for (t in c) print t, c[t] }')"
while read -r candidate; do
  candidate_sha="$(awk -v t="$candidate" '$1 == t { print $2 }' <<<"$upstream_tags")"
  if [ -n "$candidate_sha" ] && git merge-base --is-ancestor "$candidate_sha" origin/main 2>/dev/null; then
    previous="$candidate" previous_sha="$candidate_sha"
    break
  fi
done < <(gh api "repos/$UPSTREAM_REPO/releases?per_page=100" --jq '.[] | select(.prerelease|not) | select(.draft|not) | .tag_name' | sort -rV)

if git merge-base --is-ancestor "$sha" origin/main; then
  say "Already integrated: $tag is in main. Nothing to do."
  exit 0
fi
if [ -n "$previous" ] && [ "$(printf '%s\n%s\n' "$tag" "$previous" | sort -V | tail -1)" != "$tag" ]; then
  say "$tag is older than the integrated $previous. Not downgrading."
  exit 0
fi

branch="sync/upstream-$tag"
issue_title="Upstream sync conflict: $tag"

close_conflict_issue() {
  local n
  n="$(gh issue list --repo "$repo" --state open --search "\"$issue_title\" in:title" --json number,title \
       --jq ".[] | select(.title == \"$issue_title\") | .number" | head -1)"
  [ -z "$n" ] || gh issue close "$n" --repo "$repo" --comment "Resolved: $branch now contains $sha."
}

report_conflict() {
  local files="$1" existing
  gh label create upstream-sync --repo "$repo" --color 0E8A16 --description "Upstream synchronization" --force >/dev/null
  existing="$(gh issue list --repo "$repo" --state open --search "\"$issue_title\" in:title" --json number,title \
              --jq ".[] | select(.title == \"$issue_title\") | .number" | head -1)"
  if [ -n "$existing" ]; then
    say "Merge conflict for $tag is already reported in #$existing. Waiting for manual resolution."
    exit 0
  fi
  gh issue create --repo "$repo" --label upstream-sync --title "$issue_title" --body-file - <<EOF
Merging upstream [$tag]($release_url) (\`$sha\`) into \`main\` conflicts. Nothing was pushed and \`main\` is unchanged.

Conflicting files:
$(sed 's/^/- `/; s/$/`/' <<<"$files")

Resolve locally, keeping both upstream's change and the personal modification:

\`\`\`sh
git fetch origin && git fetch upstream tag $tag
git switch -c $branch origin/main
git merge --no-ff $sha -m "chore(sync): merge upstream $tag" -m "Upstream-Release: $tag
Upstream-Commit: $sha"
# fix the files above, then:
git add -A && git commit --no-edit
git push origin $branch
\`\`\`

Then run the **Fork upstream sync** workflow (or wait for its daily run): it finds the branch, opens the pull request and closes this issue.
EOF
  die "Merge conflict integrating $tag. Reported as an issue; main is unchanged."
}

# 4. Create the sync branch, or reuse one that already holds the release (e.g. a manual resolution).
if git ls-remote --exit-code --heads origin "$branch" >/dev/null; then
  git fetch --quiet origin "$branch"
  git merge-base --is-ancestor "$sha" "origin/$branch" \
    || die "$branch exists but does not contain $sha. Finish or delete it; it is never overwritten."
  say "Reusing $branch, which already contains $tag."
else
  git switch --quiet -c "$branch" origin/main
  if ! git merge --no-ff --quiet -m "chore(sync): merge upstream $tag" \
       -m "Upstream-Release: $tag"$'\n'"Upstream-Commit: $sha" "$sha"; then
    conflicts="$(git diff --name-only --diff-filter=U)"
    git merge --abort
    report_conflict "$conflicts"
  fi
  git push --quiet origin "$branch"
  say "Pushed $branch."
fi
close_conflict_issue

# Opt-in (repository variable SYNC_AUTO_MERGE=true): GitHub merges the pull request with a merge commit
# once the required checks pass, which deploys it to TestFlight. Conflicts still stop for a human.
enable_auto_merge() {
  [ "${SYNC_AUTO_MERGE:-false}" = true ] || return 0
  gh pr merge "$1" --repo "$repo" --auto --merge
  say "Auto-merge enabled for $1: it merges and deploys once the required checks pass."
}

# 5. One pull request per release. A closed one is respected, not reopened.
existing_pr="$(gh pr list --repo "$repo" --head "$branch" --state all --json number,state --jq '.[0] | select(. != null) | "\(.number) \(.state)"')"
if [ -n "$existing_pr" ]; then
  say "Pull request #${existing_pr% *} for $tag already exists (${existing_pr#* }). Not creating another."
  [ "${existing_pr#* }" != OPEN ] || enable_auto_merge "${existing_pr% *}"
  exit 0
fi

base="${previous_sha:-$(git merge-base origin/main "$sha")}"
upstream_files="$(git diff --name-only "$base" "$sha")"
personal_files="$(git diff --name-only "$base" origin/main)"
section() { # title, grep -E pattern over changed files
  local hits
  hits="$(grep -E "$2" <<<"$upstream_files" || true)"
  echo "**$1:** $([ -z "$hits" ] && echo none || echo "$(wc -l <<<"$hits" | tr -d ' ') file(s)")"
  [ -z "$hits" ] || { echo '<details><summary>files</summary>'; echo; sed 's/^/- `/; s/$/`/' <<<"$hits" | head -60; echo; echo '</details>'; }
  echo
}
body="$(mktemp)"
{
  echo "Merges upstream **[$tag]($release_url)** into \`main\`."
  echo
  echo "| | |"
  echo "|---|---|"
  echo "| Previous integrated release | ${previous:-unknown} \`${previous_sha:-n/a}\` |"
  echo "| New release | [$tag]($release_url) |"
  echo "| Upstream commit | \`$sha\` |"
  echo "| Commits | $(git rev-list --count "$base..$sha") ($(git diff --shortstat "$base" "$sha" | sed 's/^ //')) |"
  echo
  echo "## Review before merging"
  echo
  echo "This description is generated from Git history and the upstream release notes. **No security review has been performed.** Check the areas below. It is merged with a merge commit (ancestry records the integration): by you, or by auto-merge when SYNC_AUTO_MERGE is on. Merging deploys to TestFlight."
  echo
  section "Database and storage (migrations, backups)" '^Packages/WhoopStore/|Migration|Backup|/data/.*(Dao|Database)'
  section "Entitlements, permissions, capabilities, identifiers" '^project\.yml$|\.entitlements$|Info\.plist$|AndroidManifest\.xml$|^Config/'
  section "Dependencies" 'Package\.swift$|Package\.resolved$|\.gradle(\.kts)?$|libs\.versions\.toml$'
  section "Bluetooth and protocol" '^Strand/BLE/|^Strand/Collect/|^Packages/(WhoopProtocol|OuraProtocol|PolarProtocol)/'
  section "HealthKit" '^StrandiOS/Health/'
  section "CI workflows (run on this branch; secrets stay in main-only environments)" '^\.github/'
  network="$(git diff "$base" "$sha" -- '*.swift' | grep -E '^\+.*(URLSession|URLRequest|https?://)' | grep -vE '^\+\s*//' | head -20 || true)"
  echo "**New networking code (added Swift lines):** $([ -z "$network" ] && echo none || echo 'see below')"
  [ -z "$network" ] || { echo; echo '```diff'; echo "$network"; echo '```'; }
  echo
  overlap="$(comm -12 <(sort <<<"$upstream_files") <(sort <<<"$personal_files"))"
  echo "**Files also changed by this fork (possible semantic conflicts):** $([ -z "$overlap" ] && echo none || echo)"
  [ -z "$overlap" ] || sed 's/^/- `/; s/$/`/' <<<"$overlap"
  echo
  echo "## Validation"
  echo
  echo "See the checks on this pull request: **Fork CI / gate** (required: the iOS app built with this fork's identifiers) plus upstream's own workflows for the paths this release touches."
  echo
  echo "## Upstream release notes"
  echo
  jq -r '.body // "(none)"' <<<"$release" | head -c 30000
} > "$body"

pr_url="$(gh pr create --repo "$repo" --base main --head "$branch" --title "chore(sync): merge upstream $tag" --body-file "$body")"
say "Opened $pr_url for $tag."
enable_auto_merge "$pr_url"
