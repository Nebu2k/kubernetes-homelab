#!/usr/bin/env bash
#
# Validates every manifest and Helm chart in the repo without cluster access.
# Runs locally and in CI (.github/workflows/validate.yml) from the same code.
#
#   .github/scripts/validate.sh            # everything
#   .github/scripts/validate.sh manifests  # kustomize part only
#   .github/scripts/validate.sh helm       # chart part only
#   .github/scripts/validate.sh arch       # only the arm64 test of the images
#   .github/scripts/validate.sh scripts    # only the tests of in-cluster scripts
#
# It lives under .github/ because it belongs to CI, not to the cluster content.
#
# Purpose: the gate for Renovate automerge. It catches broken manifests BEFORE
# they land on main, where ArgoCD rolls them out at once with selfHeal + prune.

set -uo pipefail

cd "$(git rev-parse --show-toplevel)"

# The cluster version validated against, from the tuppr plan that rolls it out.
KUBE_VERSION=$(sed -n 's/^ *version: v//p' manifests/tuppr/kubernetes-upgrade.yaml)
if [ -z "$KUBE_VERSION" ]; then
  echo "no version in manifests/tuppr/kubernetes-upgrade.yaml" >&2
  exit 1
fi

# Charts that query cluster capabilities fail to render otherwise: Traefik's
# servicemonitor template aborts with "You have to deploy
# monitoring.coreos.com/v1 first", because helm template does not know the
# cluster's CRDs. Supply the APIs that actually exist in the cluster.
API_VERSIONS="monitoring.coreos.com/v1"

# Schemas for custom resources. The datreeio catalogue covers ArgoCD, Traefik,
# cert-manager, Longhorn, MetalLB and the Prometheus operator.
CRD_CATALOG='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

# RecurringJob is skipped: the datreeio catalogue trails Longhorn and does not
# know the "system-backup" task, which the live CRD accepts. A pure false
# alarm. Check on the next Longhorn update whether the catalogue caught up.
# TalosUpgrade and KubernetesUpgrade for the same reason: the catalogue lacks
# nodeSelector, maintenance and silences, which the tuppr CRDs and their
# webhooks validate on sync.
SKIP_KINDS="RecurringJob,TalosUpgrade,KubernetesUpgrade"

RED=$'\033[31m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'; RESET=$'\033[0m'
failures=0
retry_out=""

# Upstream hiccups are routine: a chart index lists a version while the release
# asset behind it briefly 404s, or a schema download drops. Only these messages
# are retried. A version that does not exist fails with "not found in ...
# repository" instead and stays red on the first try, so the automerge gate
# keeps its teeth.
TRANSIENT='failed to fetch|failed downloading schema|cannot be reached|connection (reset|refused)|dial tcp|i/o timeout|context deadline exceeded|TLS handshake|unexpected EOF|no such host|server misbehaving|network is unreachable|Service Unavailable|Bad Gateway|Gateway Time|temporarily unavailable|too many requests'

# Runs a command up to three times, output in $retry_out either way.
retry() {
  local attempt=1 delay=3
  while :; do
    retry_out=$("$@" 2>&1) && return 0
    if [ "$attempt" -ge 3 ] || ! printf '%s' "$retry_out" | grep -qEi "$TRANSIENT"; then
      return 1
    fi
    echo "${YELLOW}  transient error, retry $attempt/2 in ${delay}s${RESET}"
    sleep "$delay"
    attempt=$((attempt + 1)); delay=$((delay * 2))
  done
}

repo_update() { retry helm repo update >/dev/null; }

# All rendered YAML collects here so the arm64 image test builds on the same
# pass instead of rendering twice. It needs the rendered CHARTS: half the
# cluster's images appear nowhere in the repo and come from the charts.
RENDERED=$(mktemp)

# Shared by all kubeconform calls: without it each one downloads its schemas
# again, enough requests for raw.githubusercontent.com to start refusing them.
SCHEMA_CACHE=$(mktemp -d)
trap 'rm -rf "$RENDERED" "$SCHEMA_CACHE"' EXIT

# kustomize is installed in CI, locally the built-in kubectl kustomize will do.
if command -v kustomize >/dev/null 2>&1; then
  kbuild() { kustomize build "$1"; }
elif command -v kubectl >/dev/null 2>&1; then
  kbuild() { kubectl kustomize "$1"; }
else
  echo "${RED}Neither kustomize nor kubectl found${RESET}" >&2
  exit 1
fi

for tool in kubeconform helm; do
  command -v "$tool" >/dev/null 2>&1 || { echo "${RED}$tool missing${RESET}" >&2; exit 1; }
done

conform() {
  printf '%s' "$1" | kubeconform \
    -strict \
    -cache "$SCHEMA_CACHE" \
    -summary \
    -ignore-missing-schemas \
    -skip "$SKIP_KINDS" \
    -kubernetes-version "$KUBE_VERSION" \
    -schema-location default \
    -schema-location "$CRD_CATALOG" \
    -
}

validate_manifests() {
  echo "== Kustomize manifests =="
  for dir in manifests/*/; do
    [ -f "$dir/kustomization.yaml" ] || continue
    name=$(basename "$dir")

    if ! built=$(kbuild "$dir" 2>&1); then
      echo "${RED}✗ $name${RESET} (kustomize build)"
      echo "$built" | head -5 | sed 's/^/    /'
      failures=$((failures + 1))
      continue
    fi

    printf '%s\n---\n' "$built" >> "$RENDERED"

    if retry conform "$built"; then
      echo "${GREEN}✓ $name${RESET} ${retry_out##*- }"
    else
      echo "${RED}✗ $name${RESET}"
      echo "$retry_out" | grep -v '^Summary' | head -5 | sed 's/^/    /'
      failures=$((failures + 1))
    fi
  done
}

validate_helm() {
  echo "== Helm charts from apps/ =="

  # Parse the ArgoCD Applications. Only sources with chart: or an oci:// chart
  # are of interest, the additional self-references to this repo are ignored.
  charts=$(python3 - <<'PY'
import glob, json, yaml
for f in sorted(glob.glob("apps/*.yaml")):
    doc = yaml.safe_load(open(f)) or {}
    if doc.get("kind") != "Application":
        continue
    spec = doc["spec"]
    for src in (spec.get("sources") or [spec.get("source")]):
        if not src or ("chart" not in src and not src.get("repoURL", "").startswith("oci://")):
            continue
        helm = src.get("helm") or {}
        vf = helm.get("valueFiles") or []
        print(json.dumps({
            "name": doc["metadata"]["name"],
            "repo": src["repoURL"],
            "chart": src.get("chart", ""),
            "version": src["targetRevision"],
            # $values/ points at the ref source, i.e. at this repo
            "values": [v.replace("$values/", "") for v in vf],
            "valuesObject": helm.get("valuesObject"),
        }))
PY
  )

  [ -z "$charts" ] && { echo "${YELLOW}no charts found${RESET}"; return; }

  while IFS= read -r line; do
    name=$(printf '%s' "$line" | python3 -c 'import sys,json;print(json.load(sys.stdin)["name"])')
    repo=$(printf '%s' "$line" | python3 -c 'import sys,json;print(json.load(sys.stdin)["repo"])')
    chart=$(printf '%s' "$line" | python3 -c 'import sys,json;print(json.load(sys.stdin)["chart"])')
    version=$(printf '%s' "$line" | python3 -c 'import sys,json;print(json.load(sys.stdin)["version"])')

    # An oci:// source is the chart itself, there is no repository to add.
    # Pulled first: rendering it straight from the registry puts helm's
    # "Pulled:/Digest:" lines into the output, which retry() captures.
    if [[ "$repo" == oci://* ]]; then
      chart=${repo##*/}
      ocidir=$(mktemp -d)
      if ! retry helm pull "$repo" --version "$version" -d "$ocidir"; then
        echo "${RED}✗ $name${RESET} ($repo $version cannot be pulled)"
        failures=$((failures + 1))
        continue
      fi
      chartref="$ocidir/$chart-$version.tgz"
    else
      if ! retry helm repo add "val-$name" "$repo" >/dev/null; then
        echo "${YELLOW}! $name${RESET} (helm repo add failed, trying the cache)"
      fi
      chartref="val-$name/$chart"
    fi

    args=(template "$name" "$chartref" --version "$version"
          --kube-version "$KUBE_VERSION" --api-versions "$API_VERSIONS")

    # pass valueFiles straight through
    while IFS= read -r vf; do
      [ -n "$vf" ] && args+=(-f "$vf")
    done < <(printf '%s' "$line" | python3 -c 'import sys,json;[print(v) for v in json.load(sys.stdin)["values"]]')

    # write valuesObject (inline in the Application) to a temp file
    tmpvals=""
    if printf '%s' "$line" | python3 -c 'import sys,json;sys.exit(0 if json.load(sys.stdin).get("valuesObject") else 1)'; then
      tmpvals=$(mktemp)
      printf '%s' "$line" | python3 -c 'import sys,json,yaml;yaml.safe_dump(json.load(sys.stdin)["valuesObject"],sys.stdout)' > "$tmpvals"
      args+=(-f "$tmpvals")
    fi

    if ! retry helm "${args[@]}"; then
      echo "${RED}✗ $name${RESET} ($chart $version does not render)"
      printf '%s\n' "$retry_out" | grep -m3 -i error | sed 's/^/    /'
      failures=$((failures + 1))
      [ -n "$tmpvals" ] && rm -f "$tmpvals"
      continue
    fi
    rendered=$retry_out
    [ -n "$tmpvals" ] && rm -f "$tmpvals"

    printf '%s\n---\n' "$rendered" >> "$RENDERED"

    if retry conform "$rendered"; then
      echo "${GREEN}✓ $name${RESET} ($version) ${retry_out##*- }"
    else
      echo "${RED}✗ $name${RESET} ($version)"
      echo "$retry_out" | grep -v '^Summary' | head -5 | sed 's/^/    /'
      failures=$((failures + 1))
    fi
  done <<< "$charts"
}

# raspi5 is arm64, the other two nodes are amd64, and all three carry the
# worker label. An image without arm64 therefore does not fail reliably, only
# when the scheduler happens to place the pod there, and exactly that kind of
# fault would slip onto main through Renovate automerge.
#
# The script receives the rendered YAML as a whole, not just the image names:
# whether an amd64-only image is acceptable depends on the workload's
# nodeSelector, which only appears there.
validate_arch() {
  echo "== arm64 capability of the images =="

  if [ ! -s "$RENDERED" ]; then
    echo "${YELLOW}nothing rendered, skipped${RESET}"
    return
  fi

  if ! python3 .github/scripts/check-image-arch.py "$RENDERED"; then
    failures=$((failures + 1))
  fi
}

# Scripts that run in the cluster from a ConfigMap and carry their own tests.
# Each test runs in the image its CronJob uses, read from the manifest, so a
# Renovate bump of that image is tested before it reaches main.
#
# zahlen: fetch_test.rb guards that the Apple Ads key, which could also change
# campaigns and budgets, is only ever used to read.
validate_scripts() {
  echo "== tests of in-cluster scripts =="

  local image
  image=$(sed -n 's/^ *image: *\(ruby:[^ ]*\).*/\1/p' manifests/zahlen/cronjob.yaml | head -1)
  if [ -z "$image" ]; then
    echo "${RED}✗ zahlen${RESET}: no ruby image in manifests/zahlen/cronjob.yaml"
    failures=$((failures + 1))
    return
  fi
  if ! retry docker pull --quiet "$image"; then
    echo "${RED}✗ zahlen${RESET}: cannot pull $image"
    echo "$retry_out" | tail -3 | sed 's/^/    /'
    failures=$((failures + 1))
    return
  fi
  if out=$(docker run --rm --network none -v "$PWD/manifests/zahlen:/app:ro" "$image" ruby /app/fetch_test.rb 2>&1); then
    echo "${GREEN}✓ zahlen/fetch_test.rb${RESET} ($image) $(printf '%s' "$out" | grep -E '^[0-9]+ runs')"
  else
    echo "${RED}✗ zahlen/fetch_test.rb${RESET} ($image)"
    printf '%s\n' "$out" | grep -E -A4 'Failure:|Error:|runs,' | head -40 | sed 's/^/    /'
    failures=$((failures + 1))
  fi

  # zahlen: alerts_test.mjs guards the page's Apple Ads profit check, the only
  # warning about ad losses since the guard on the Mac was retired. The check
  # runs in the browser, so any current Node will do (the runner brings one).
  if ! command -v node >/dev/null; then
    echo "${RED}✗ zahlen/alerts_test.mjs${RESET}: node not found"
    failures=$((failures + 1))
  elif out=$(node --test manifests/zahlen/alerts_test.mjs 2>&1); then
    echo "${GREEN}✓ zahlen/alerts_test.mjs${RESET} (node $(node --version)) $(printf '%s' "$out" | grep -E '^ℹ pass' | sed 's/ℹ //')"
  else
    echo "${RED}✗ zahlen/alerts_test.mjs${RESET}"
    printf '%s\n' "$out" | grep -E -B2 -A6 '✖' | head -40 | sed 's/^/    /'
    failures=$((failures + 1))
  fi
}

case "${1:-all}" in
  manifests) validate_manifests ;;
  helm)      repo_update; validate_helm ;;
  arch)      validate_manifests >/dev/null; repo_update
             validate_helm >/dev/null; validate_arch ;;
  scripts)   validate_scripts ;;
  all)       validate_manifests; echo; echo; repo_update
             validate_helm; echo; echo; validate_arch; echo; echo
             validate_scripts ;;
  *)         echo "usage: $0 [all|manifests|helm|arch|scripts]" >&2; exit 2 ;;
esac

echo
if [ "$failures" -gt 0 ]; then
  echo "${RED}$failures error(s)${RESET}"
  exit 1
fi
echo "${GREEN}All valid${RESET}"
