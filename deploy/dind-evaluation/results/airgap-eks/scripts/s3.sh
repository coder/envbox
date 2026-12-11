#!/usr/bin/env bash
# Private S3 bucket with the Ubuntu cloud image and the VM tools bundle.
# Writes presigned GET URLs (6 hours) to out/urls.env, which stays local.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
export AWS_PROFILE=dind-eval AWS_REGION=us-east-2
acct="$(aws sts get-caller-identity --query Account --output text)"
b="$(cat "$here/out/bucket.txt" 2>/dev/null || echo "core-872-airgap-$acct-$(date +%s)")"
echo "$b" >"$here/out/bucket.txt"
aws s3api head-bucket --bucket "$b" 2>/dev/null || {
	aws s3api create-bucket --bucket "$b" --create-bucket-configuration LocationConstraint=us-east-2 >/dev/null
	aws s3api put-public-access-block --bucket "$b" --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
	aws s3api put-bucket-tagging --bucket "$b" --tagging 'TagSet=[{Key=project,Value=proj-dind-evaluation},{Key=ticket,Value=CORE-872}]'
}
aws s3 cp --only-show-errors "$here/dl/ubuntu-24.04-server-cloudimg-amd64.img" "s3://$b/ubuntu-24.04-server-cloudimg-amd64-20261017.img"
aws s3 cp --only-show-errors "$here/dl/vmtools.tgz" "s3://$b/vmtools.tgz"
{
	echo "IMAGE_URL='$(aws s3 presign "s3://$b/ubuntu-24.04-server-cloudimg-amd64-20261017.img" --expires-in 21600)'"
	echo "TOOLS_URL='$(aws s3 presign "s3://$b/vmtools.tgz" --expires-in 21600)'"
	echo "TOOLS_SHA256=$(cut -d' ' -f1 "$here/dl/vmtools.tgz.sha256")"
} >"$here/out/urls.env"
chmod 600 "$here/out/urls.env"
echo "uploaded to bucket; presigned URLs in out/urls.env"
