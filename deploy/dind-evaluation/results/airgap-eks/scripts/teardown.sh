#!/usr/bin/env bash
# Deletes everything the air-gap check created: the eksctl cluster, then the
# launch template, ECR repositories, S3 bucket and any VPC endpoint left in
# the cluster VPC. Safe to re-run. Never touches core-872-vm2.
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
export AWS_PROFILE=dind-eval AWS_REGION=us-east-2
c=core-872-airgap
export KUBECONFIG="$here/kubeconfig"
log="$here/out/teardown-$(date -u +%H%M%S).log"
exec > >(tee -a "$log") 2>&1
date -u +"start %FT%TZ"
vpc="$(aws ec2 describe-vpcs --filters "Name=tag:alpha.eksctl.io/cluster-name,Values=$c" --query 'Vpcs[0].VpcId' --output text 2>/dev/null)"
echo "vpc: $vpc"
# Delete workloads with volumes first so EBS CSI removes their disks.
if kubectl get ns dind-eval >/dev/null 2>&1; then
	kubectl delete ns dind-eval --wait=true --timeout=300s || true
fi
for attempt in 1 2 3; do
	aws eks describe-cluster --name "$c" >/dev/null 2>&1 || break
	echo "eksctl delete attempt $attempt"
	eksctl delete cluster --name "$c" --region us-east-2 --wait --force --disable-nodegroup-eviction || sleep 120
done
# Endpoints, if any survived the stack.
if [ -n "$vpc" ] && [ "$vpc" != None ]; then
	eps="$(aws ec2 describe-vpc-endpoints --filters Name=vpc-id,Values="$vpc" --query 'VpcEndpoints[].VpcEndpointId' --output text)"
	[ -n "$eps" ] && aws ec2 delete-vpc-endpoints --vpc-endpoint-ids $eps
fi
if [ -f "$here/out/lt-id.txt" ]; then
	aws ec2 delete-launch-template --launch-template-id "$(cat "$here/out/lt-id.txt")" --query LaunchTemplate.LaunchTemplateName --output text || true
fi
if [ -f "$here/out/ecr-repos.txt" ]; then
	while read -r r; do
		aws ecr delete-repository --repository-name "$r" --force --query repository.repositoryName --output text 2>&1 | grep -v RepositoryNotFound
	done <"$here/out/ecr-repos.txt"
fi
if [ -f "$here/out/bucket.txt" ]; then
	b="$(cat "$here/out/bucket.txt")"
	aws s3 rm "s3://$b" --recursive && aws s3api delete-bucket --bucket "$b" && echo "bucket deleted"
fi
rm -f "$KUBECONFIG"
echo "remaining: cluster=$(aws eks list-clusters --query "clusters[?@=='$c']" --output text) vpc=$(aws ec2 describe-vpcs --filters "Name=tag:alpha.eksctl.io/cluster-name,Values=$c" --query 'Vpcs[].VpcId' --output text) repos=$(aws ecr describe-repositories --query 'repositories[].repositoryName' --output text)"
date -u +"end %FT%TZ"
