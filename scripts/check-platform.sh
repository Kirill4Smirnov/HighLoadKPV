#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
k8s=1.35.0
istio_version="$(awk -F '"' '/istio_version += /{print $2}' infra/platform/main.tf)"
prom_version="$(awk -F '"' '/chart += "kube-prometheus-stack"/{getline; print $2}' infra/platform/main.tf)"
istio_repo=https://istio-release.storage.googleapis.com/charts
prom_repo=https://prometheus-community.github.io/helm-charts
crd_catalog='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
mkdir -p "$work/charts"

terraform version | head -n 1
helm version --short
kubeconform -v
terraform fmt -check -recursive infra

for layer in terraform platform; do
  terraform -chdir="infra/$layer" init -backend=false -no-color
  terraform -chdir="infra/$layer" validate -no-color
done

# console evaluates the tfvars without plan or API calls. Supply dummy values
# only for required inputs normally read from the deployment environment.
for layer in terraform platform; do
  mkdir "$work/vars-$layer"
  cp "infra/$layer/variables.tf" "$work/vars-$layer/"
done
for env in dev prod; do
  TF_VAR_folder_id=offline-validation \
  TF_VAR_database_passwords='{"postgres_owner":"offline","postgres_replication":"offline","clickhouse_admin":"offline","kafka_producer":"offline","kafka_consumer":"offline"}' \
    terraform -chdir="$work/vars-terraform" console -no-color -var-file="$root/infra/terraform/envs/$env.tfvars" \
      <<< 'jsonencode({environment=var.environment, zones=sort(keys(var.subnets)), kubernetes=var.kubernetes_version, nodes=var.nodes, postgres=var.postgres, kafka=var.kafka, clickhouse=var.clickhouse})' \
      > "$work/terraform-$env.json"
  terraform -chdir="$work/vars-platform" console -no-color -var-file="$root/infra/platform/envs/$env.tfvars" \
      <<< 'jsonencode({environment=var.environment, context=var.kube_context, config=var.kubeconfig, monitoring=var.monitoring_values_file})' \
      > "$work/platform-$env.json"
done

base="$work/charts/base-$istio_version.tgz"
pilot="$work/charts/istiod-$istio_version.tgz"
gateway="$work/charts/gateway-$istio_version.tgz"
if [ -n "${CDN_ISTIO_CHARTS:-}" ]; then
  base="$CDN_ISTIO_CHARTS/base"
  pilot="$CDN_ISTIO_CHARTS/istio-control/istio-discovery"
  gateway="$CDN_ISTIO_CHARTS/gateway"
elif ! { helm pull base --repo "$istio_repo" --version "$istio_version" --destination "$work/charts" &&
         helm pull istiod --repo "$istio_repo" --version "$istio_version" --destination "$work/charts" &&
         helm pull gateway --repo "$istio_repo" --version "$istio_version" --destination "$work/charts"; }; then
  # The same official chart sources are shipped in the GitHub release.
  case "$(uname -s)" in Darwin) os=osx ;; Linux) os=linux ;; *) exit 1 ;; esac
  case "$(uname -m)" in arm64|aarch64) processor=arm64 ;; x86_64) processor=amd64 ;; *) exit 1 ;; esac
  bundle="istio-$istio_version-$os-$processor.tar.gz"
  curl -fsSL "https://github.com/istio/istio/releases/download/$istio_version/$bundle" -o "$work/$bundle"
  tar -xzf "$work/$bundle" -C "$work" "istio-$istio_version/manifests/charts"
  charts="$work/istio-$istio_version/manifests/charts"
  base="$charts/base"
  pilot="$charts/istio-control/istio-discovery"
  gateway="$charts/gateway"
fi

prom="${CDN_PROM_CHART:-$work/charts/kube-prometheus-stack-$prom_version.tgz}"
if [ ! -f "$prom" ]; then
  helm pull kube-prometheus-stack --repo "$prom_repo" --version "$prom_version" --destination "$work/charts"
fi

helm template istio-base "$base" --namespace istio-system --kube-version "$k8s" --include-crds > "$work/istio-base.yaml"
for env in dev prod; do
  for chart in edge cloud; do
    helm lint "deploy/$chart" --kube-version "$k8s" -f "deploy/$chart/values-$env.yaml"
    helm template "cdn-$chart" "deploy/$chart" --namespace cdn --kube-version "$k8s" \
      -f "deploy/$chart/values-$env.yaml" > "$work/$chart-$env.yaml"
  done
  helm template istiod "$pilot" --namespace istio-system --kube-version "$k8s" \
    -f "infra/platform/istiod-values-$env.yaml" > "$work/istiod-$env.yaml"
  helm template ingress-gateway "$gateway" --namespace istio-ingress --kube-version "$k8s" \
    -f "infra/platform/gateway-values-$env.yaml" --set-string service.loadBalancerIP=192.0.2.40 > "$work/gateway-$env.yaml"
  helm template monitoring "$prom" --namespace monitoring --kube-version "$k8s" --include-crds \
    -f "infra/platform/monitoring-values-$env.yaml" > "$work/monitoring-$env.yaml"
done

helm lint deploy/cloud --kube-version "$k8s" -f deploy/cloud/values-dr.yaml
helm template cdn-cloud deploy/cloud --namespace cdn --kube-version "$k8s" \
  -f deploy/cloud/values-dr.yaml > "$work/cloud-dr.yaml"

kubeconform -strict -summary -kubernetes-version "$k8s" -schema-location default -schema-location "$crd_catalog" \
  "$work/edge-dev.yaml" "$work/edge-prod.yaml" "$work/cloud-dev.yaml" "$work/cloud-prod.yaml" "$work/cloud-dr.yaml"

ruby scripts/check-platform.rb "$work"
python3 scripts/clickhouse-ddl.py > "$work/clickhouse-dev.sql"
python3 scripts/clickhouse-ddl.py --cluster default > "$work/clickhouse-prod.sql"
bash -n infra/colo/edge-node.sh
bash -n infra/colo/novosibirsk/cdn-pg-backup
