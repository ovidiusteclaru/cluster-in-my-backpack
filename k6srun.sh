#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
kubectl create namespace k6 --dry-run=client -o yaml | kubectl apply -f -
kubectl create configmap brewqueue-load-test -n k6 --from-file="$script_dir/load-test.js" --dry-run=client -o yaml | kubectl apply -f -

kubectl delete testrun brewqueue-load -n k6 --ignore-not-found --wait=true
kubectl apply -f "$script_dir/k6-testrun.yaml"
kubectl get testrun -n k6 -w
