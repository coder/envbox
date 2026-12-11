"""Remove the control-plane node requirement from KubeVirt's virt-operator.

KubeVirt v1.10.0's kubevirt-operator.yaml requires virt-operator to run on a
node labeled node-role.kubernetes.io/control-plane (or master). EKS has no
such schedulable nodes. Usage, with the release manifest downloaded from
https://github.com/kubevirt/kubevirt/releases/download/v1.10.0/kubevirt-operator.yaml
(sha256 ad36ebf8aab206c538e1746e9ac295cb7ac473489dc27b99a6225a17915e9bf2):

    python3 patch-operator.py < kubevirt-operator.yaml > kubevirt-operator.eks.yaml
    kubectl apply --server-side -f kubevirt-operator.eks.yaml

Server-side apply is needed because the CRD is larger than the client-side
apply annotation limit.
"""
import sys

import yaml

docs = list(yaml.safe_load_all(sys.stdin))
for d in docs:
    if d and d.get("kind") == "Deployment" and d["metadata"]["name"] == "virt-operator":
        d["spec"]["template"]["spec"]["affinity"]["nodeAffinity"].pop(
            "requiredDuringSchedulingIgnoredDuringExecution"
        )
yaml.safe_dump_all(docs, sys.stdout, sort_keys=False)
