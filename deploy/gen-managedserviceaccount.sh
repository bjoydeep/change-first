#!/bin/bash
# Generates managedserviceaccount.yaml for the given managed cluster namespaces.
#
# Usage:
#   ./deploy/gen-managedserviceaccount.sh cluster1 cluster2 cluster3 > deploy/managedserviceaccount.yaml
#   oc apply -f deploy/managedserviceaccount.yaml
#
# Each argument is a managed cluster namespace on the hub (same as the cluster name).
# Run once when setting up, and re-run whenever clusters are added or removed.
#
# Example (current test fleet):
#   ./deploy/gen-managedserviceaccount.sh dsf-mc dsf-mc-02 subbarao-hub > deploy/managedserviceaccount.yaml

set -euo pipefail

if [ $# -eq 0 ]; then
    echo "Usage: $0 <cluster1> [cluster2] [cluster3] ..." >&2
    echo "Example: $0 dsf-mc dsf-mc-02 subbarao-hub" >&2
    exit 1
fi

for cluster in "$@"; do
cat <<EOF
---
apiVersion: authentication.open-cluster-management.io/v1beta1
kind: ManagedServiceAccount
metadata:
  name: pr-analyzer
  namespace: ${cluster}
spec:
  rotation:
    enabled: true
    validity: 720h0m0s
---
apiVersion: work.open-cluster-management.io/v1
kind: ManifestWork
metadata:
  name: pr-analyzer-proxy-rbac
  namespace: ${cluster}
spec:
  workload:
    manifests:
      - apiVersion: rbac.authorization.k8s.io/v1
        kind: ClusterRoleBinding
        metadata:
          name: pr-analyzer-proxy-read
        roleRef:
          apiGroup: rbac.authorization.k8s.io
          kind: ClusterRole
          name: view
        subjects:
          - kind: ServiceAccount
            name: pr-analyzer
            namespace: open-cluster-management-agent-addon
EOF
done
