#!/usr/bin/env bash
# Copies every source in sources.tsv into private ECR by digest, then the two
# locally built images. Images are copied for linux/amd64 only; OCI
# artifacts (Feature, Helm chart) are copied as they are. Writes images.tsv.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
export AWS_PROFILE=dind-eval AWS_REGION=us-east-2
acct="$(aws sts get-caller-identity --query Account --output text)"
reg="$acct.dkr.ecr.us-east-2.amazonaws.com"
crane="$here/bin/crane"
aws ecr get-login-password | "$crane" auth login "$reg" -u AWS --password-stdin >/dev/null
tags="Key=project,Value=proj-dind-evaluation Key=ticket,Value=CORE-872"
mkrepo() {
	aws ecr describe-repositories --repository-names "$1" >/dev/null 2>&1 ||
		aws ecr create-repository --repository-name "$1" --tags $tags >/dev/null
	echo "$1" >>"$here/out/ecr-repos.txt"
}
out="$here/out/images.tsv"
printf 'source_ref\tsource_digest\tkind\tused_by\tmirrored_digest\tmirror_ref\n' >"$out"
grep -v '^#' "$here/sources.tsv" | while IFS=$'\t' read -r src dig kind used; do
	repo="${src%:*}"; tag="${src##*:}"
	mkrepo "$repo"
	dst="$reg/$repo:$tag"
	if [ "$kind" = image ]; then
		"$crane" copy --platform linux/amd64 "$repo@$dig" "$dst" 2>&1 | tail -1
	else
		"$crane" copy "$repo@$dig" "$dst" 2>&1 | tail -1
	fi
	md="$("$crane" digest "$dst")"
	printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$src" "$dig" "$kind" "$used" "$md" "MIRROR/$repo:$tag@$md" >>"$out"
done
# Locally built images.
aws ecr get-login-password | docker login "$reg" -u AWS --password-stdin >/dev/null 2>&1
for pair in "core-872-airgap/dind-suite:29.9.2|kata" "core-872-airgap/alpine-apkmirror:3.20|suite-apk-mirror"; do
	img="${pair%|*}"; used="${pair#*|}"; repo="${img%:*}"; tag="${img##*:}"
	mkrepo "$repo"
	docker tag "$img" "$reg/$img"
	docker push -q "$reg/$img" >/dev/null
	md="$("$crane" digest "$reg/$img")"
	printf '%s\t%s\t%s\t%s\t%s\t%s\n' "local build: $img" "-" "image" "$used" "$md" "MIRROR/$img@$md" >>"$out"
done
sort -u "$here/out/ecr-repos.txt" -o "$here/out/ecr-repos.txt"
column -t -s $'\t' "$out" | cut -c1-200
