#!/usr/bin/env bash
# No-egress evidence: VPC route tables and endpoints, and curl from a plain
# pod (runc) to the internet and to the mirror.
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
export AWS_PROFILE=dind-eval AWS_REGION=us-east-2 KUBECONFIG="$here/kubeconfig"
acct="$(aws sts get-caller-identity --query Account --output text)"
reg="$acct.dkr.ecr.us-east-2.amazonaws.com"
vpc="$(aws ec2 describe-vpcs --filters Name=tag:alpha.eksctl.io/cluster-name,Values=core-872-airgap --query 'Vpcs[0].VpcId' --output text)"
f="$here/out/egress-evidence.txt"
{
	echo "## VPC route tables (every route)"
	aws ec2 describe-route-tables --filters Name=vpc-id,Values="$vpc" \
		--query 'RouteTables[].{assoc:Associations[].SubnetId|join(`,`,@)||`main`,routes:Routes[].join(` via `,[DestinationCidrBlock||DestinationPrefixListId,GatewayId||NatGatewayId||`other`])}' --output json
	echo "## internet and NAT gateways in the VPC"
	echo "igw: $(aws ec2 describe-internet-gateways --filters Name=attachment.vpc-id,Values="$vpc" --query 'InternetGateways[].InternetGatewayId' --output text)"
	echo "nat: $(aws ec2 describe-nat-gateways --filter Name=vpc-id,Values="$vpc" Name=state,Values=available,pending --query 'NatGateways[].NatGatewayId' --output text)"
	echo "## VPC endpoints"
	aws ec2 describe-vpc-endpoints --filters Name=vpc-id,Values="$vpc" --query 'VpcEndpoints[].[ServiceName,VpcEndpointType,State]' --output text
	echo "## cluster endpoint access"
	aws eks describe-cluster --name core-872-airgap --query 'cluster.resourcesVpcConfig.{public:endpointPublicAccess,private:endpointPrivateAccess,publicCidrs:publicAccessCidrs}' --output json
	echo "## from a plain pod (runc) on a node"
	kubectl apply -n dind-eval -f <(sed "s#MIRROR#$reg#g" "$here/k8s/probe-pod.tmpl.yaml") >/dev/null
	kubectl wait -n dind-eval pod/egress-probe --for=condition=Ready --timeout=300s >/dev/null
	for u in https://example.com https://registry-1.docker.io/v2/ https://ghcr.io/v2/ https://quay.io/v2/ https://dl-cdn.alpinelinux.org/ https://registry.npmjs.org/; do
		echo "\$ curl -sS -m 10 -o /dev/null -w '%{http_code}' $u"
		kubectl exec -n dind-eval egress-probe -- sh -c "curl -sS -m 10 -o /dev/null -w 'http %{http_code}\n' $u 2>&1; echo \"exit \$?\""
	done
	echo "\$ getent hosts registry-1.docker.io (DNS works, routing doesn't)"
	kubectl exec -n dind-eval egress-probe -- getent hosts registry-1.docker.io
	echo "\$ curl -sS -m 10 -o /dev/null -w '%{http_code}' https://MIRROR/v2/   (private ECR through the VPC endpoint; 401 means reachable, auth required)"
	kubectl exec -n dind-eval egress-probe -- sh -c "curl -sS -m 10 -o /dev/null -w 'http %{http_code}\n' https://$reg/v2/; echo \"exit \$?\""
	echo "\$ getent hosts MIRROR"
	kubectl exec -n dind-eval egress-probe -- getent hosts "$reg"
	echo "## image pull from the mirror by the kubelet (this pod's image)"
	kubectl get pod -n dind-eval egress-probe -o jsonpath='{.status.containerStatuses[0].imageID}{"\n"}'
	kubectl delete pod -n dind-eval egress-probe --wait=false >/dev/null
} 2>&1 | tee "$f"
