#!/bin/bash

# @file submodule-update/submodule-update.sh
#
# Copyright (c) 2014-2026 Simon Fraser University
# Copyright (c) 2010-2026 John Willinsky
# Distributed under the GNU GPL v3. For full terms see the file docs/COPYING.
#
# Script to move an application's lib/pkp and lib/ui-library submodule pointers
# to the tips of the same branch of pkp-lib and ui-library, and to bring the
# application's package-lock.json in line with ui-library's, all in one commit.
# The application's main follows the libraries' main, its stable-3_5_0 their
# stable-3_5_0, and so on.
#
# Usage: submodule-update.sh <owner/app> <branch>
#   GH_TOKEN    token with contents:write on the application repository
#   PUSH_TOKEN  token the branch is moved to the new commit with; GH_TOKEN
#               unless given
#   SUBMODULES  space separated "path=owner/repo" pairs (optional)
#   DRY_RUN     when set, report what would be committed without writing
#
# Needs gh and jq, and npm 10.9 or newer for the lockfile.
#
# In a workflow GH_TOKEN is the workflow's own token, and a branch moved with
# that token starts no workflows. PUSH_TOKEN is then the token of a GitHub App or an account
# that can push to the branch: moving the branch with it is a push like any
# other and starts the workflows of the application. It is used for that one
# request only.
#
# Works through the GitHub API: nothing is cloned, and the commit is made
# without force, so when the branch moved in the meantime the update is
# refused and tried again from the new head. The lockfile is written by the
# application's own `npm run sync-lock`, in a folder that holds only the files
# it reads. It installs nothing and runs no package scripts.

set -euo pipefail

app=$1
branch=$2
SUBMODULES=${SUBMODULES:-"lib/pkp=pkp/pkp-lib lib/ui-library=pkp/ui-library"}
ui_library=lib/ui-library

if [[ ! $branch =~ ^[A-Za-z0-9._-]+$ ]]; then
	echo "::error::Unexpected branch name: $branch"
	exit 1
fi

report() {
	echo "$1"
	if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then echo "- $1" >> "$GITHUB_STEP_SUMMARY"; fi
}

# fetch <owner/repo> <commit> <path> <file>: one file of a commit
fetch() {
	mkdir -p "$(dirname "$4")"
	gh api "repos/$1/contents/$3?ref=$2" -H 'Accept: application/vnd.github.raw' > "$4"
}

# Whether the commit a pointer is at was merged into the branch by a pull
# request. A squashed or rebased pull request leaves the application pointing
# at a commit that is not on the branch, while its changes are.
merged_by_pull_request() {
	local merged
	merged=$(gh api "repos/$1/commits/$2/pulls" \
		--jq "[.[] | select(.merged_at != null and .base.ref == \"$branch\")] | length" 2>/dev/null) || return 1
	[[ $merged -gt 0 ]]
}

# Writes the package-lock.json that `npm run sync-lock` gives for the
# application at commit $1 with ui-library at commit $2 of $3, into folder $4.
sync_lock() {
	local head=$1 ui_sha=$2 ui_repo=$3 dir=$4 workspace
	fetch "$app" "$head" package-lock.json "$dir/package-lock.json"
	fetch "$ui_repo" "$ui_sha" package.json "$dir/$ui_library/package.json"
	fetch "$ui_repo" "$ui_sha" package-lock.json "$dir/$ui_library/package-lock.json"
	fetch "$ui_repo" "$ui_sha" tools/syncAppLock.cjs "$dir/$ui_library/tools/syncAppLock.cjs"
	# The other npm workspaces of the application, such as a theme
	for workspace in $(jq -r '.workspaces // [] | .[]' "$dir/package.json"); do
		if [[ $workspace != "$ui_library" ]]; then
			fetch "$app" "$head" "$workspace/package.json" "$dir/$workspace/package.json"
		fi
	done
	(cd "$dir" && env -u GH_TOKEN -u GITHUB_TOKEN -u PUSH_TOKEN npm run sync-lock > npm.log 2>&1) || {
		cat "$dir/npm.log"
		return 1
	}
}

# The branch has to exist in the application and in each library
for repo in "$app" $(for pair in $SUBMODULES; do echo "${pair#*=}"; done); do
	if ! gh api "repos/$repo/git/ref/heads/$branch" > /dev/null 2>&1; then
		echo "::error::$repo has no branch $branch, nothing is done"
		exit 1
	fi
done

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

for attempt in 1 2 3 4 5; do
	head=$(gh api "repos/$app/git/ref/heads/$branch" --jq .object.sha)
	entries='[]'
	body=''
	ui_repo=''
	ui_sha=''

	for pair in $SUBMODULES; do
		path=${pair%%=*}
		lib=${pair#*=}
		tip=$(gh api "repos/$lib/git/ref/heads/$branch" --jq .object.sha)
		current=$(gh api "repos/$app/contents/$path?ref=$head" --jq .sha)
		target=$current

		if [[ $current == "$tip" ]]; then
			report "$app $path: up to date (${tip:0:10})"
		else
			# How the branch tip relates to the commit the application is at
			status=$(gh api "repos/$lib/compare/$current...$tip" --jq .status 2>/dev/null) || status=unknown
			if [[ $status == behind ]]; then
				report "$app $path: ${current:0:10} is ahead of $lib $branch, left alone"
			else
				target=$tip
				entries=$(jq -c --arg path "$path" --arg sha "$tip" \
					'. + [{path: $path, mode: "160000", type: "commit", sha: $sha}]' <<< "$entries")
				body+="$path: https://github.com/$lib/compare/${current:0:10}...${tip:0:10}"
				report "$app $path: ${current:0:10} -> ${tip:0:10}"
				# The application was at a commit that never reached the branch. It is
				# brought to the branch all the same, and the commit says so.
				if [[ $status != ahead ]] && ! merged_by_pull_request "$lib" "$current"; then
					body+=" (${current:0:10} was not on $branch)"
					echo "::warning::$app $path was at ${current:0:10}, which is not on $lib $branch. What only that commit had is no longer in $app."
				fi
				body+=$'\n'
			fi
		fi

		if [[ $path == "$ui_library" ]]; then
			ui_repo=$lib
			ui_sha=$target
		fi
	done

	# The lockfile, for an application that takes its dependencies from ui-library
	lock=''
	rm -rf "$work/app"
	fetch "$app" "$head" package.json "$work/app/package.json"
	if [[ -n $ui_repo ]] && jq -e '.scripts["sync-lock"]' "$work/app/package.json" > /dev/null; then
		cp "$work/app/package.json" "$work/package.json.before"
		fetch "$app" "$head" package-lock.json "$work/package-lock.json.before"
		sync_lock "$head" "$ui_sha" "$ui_repo" "$work/app"
		if ! cmp -s "$work/app/package.json" "$work/package.json.before"; then
			echo "::error::npm run sync-lock changed package.json of $app"
			exit 1
		fi
		if cmp -s "$work/app/package-lock.json" "$work/package-lock.json.before"; then
			report "$app package-lock.json: up to date"
		else
			lock=$work/app/package-lock.json
			body+="package-lock.json: npm run sync-lock"$'\n'
			report "$app package-lock.json: updated from $ui_library (${ui_sha:0:10})"
		fi
	fi

	if [[ $entries == '[]' && -z $lock ]]; then
		exit 0
	fi

	if [[ $entries == '[]' ]]; then
		message="Update package-lock.json from $ui_library"
	else
		message="Submodule update"$'\n\n'"$body"
	fi

	if [[ -n ${DRY_RUN:-} ]]; then
		echo "Dry run, would commit on $app $branch (${head:0:10}):"
		echo "$message"
		if [[ -n $lock ]]; then
			{ diff "$work/package-lock.json.before" "$lock" || true; } | grep -c '^[<>]' | sed 's/^/package-lock.json lines changed: /'
		fi
		exit 0
	fi

	if [[ -n $lock ]]; then
		blob=$(jq -n --rawfile content "$lock" '{content: $content, encoding: "utf-8"}' \
			| gh api "repos/$app/git/blobs" --input - --jq .sha)
		entries=$(jq -c --arg sha "$blob" \
			'. + [{path: "package-lock.json", mode: "100644", type: "blob", sha: $sha}]' <<< "$entries")
	fi
	base_tree=$(gh api "repos/$app/git/commits/$head" --jq .tree.sha)
	tree=$(jq -n --arg base "$base_tree" --argjson tree "$entries" '{base_tree: $base, tree: $tree}' \
		| gh api "repos/$app/git/trees" --input - --jq .sha)
	commit=$(jq -n --arg message "$message" --arg tree "$tree" --arg parent "$head" \
		'{message: $message, tree: $tree, parents: [$parent]}' \
		| gh api "repos/$app/git/commits" --input - --jq .sha)

	if refused=$(GH_TOKEN=${PUSH_TOKEN:-$GH_TOKEN} gh api -X PATCH "repos/$app/git/refs/heads/$branch" \
		-f sha="$commit" -F force=false --jq .object.sha 2>&1); then
		report "$app $branch: ${head:0:10} -> ${commit:0:10}"
		exit 0
	fi
	# Only a branch that moved is worth another try: a token that may not push
	# to the branch, or a rule of the branch, would refuse the next one as well.
	if ! grep -qi 'not a fast forward' <<< "$refused"; then
		echo "::error::$app $branch could not be moved to ${commit:0:10}: ${refused##*gh: }"
		exit 1
	fi
	echo "$app $branch moved during the update, trying again ($attempt)"
done

echo "::error::$app $branch kept moving, giving up"
exit 1
