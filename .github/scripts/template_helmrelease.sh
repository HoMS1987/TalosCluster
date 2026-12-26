#!/usr/bin/env bash
# Renders a HelmRelease with `helm template`, without a cluster (based on alfi0812/talos).
# Helm validates the values against the values.schema.json of the chart, so invalid values and
# charts that refuse to render fail here, before the slow install test.
#
# The values are checked as they go to the cluster: ${VAR} placeholders are substituted from the
# environment (dummyEnv in ci/.config.yaml), but neither the CI values (ci/<chart>.yaml) nor the
# CI mutations of deploy_helmrelease.sh are applied.
#
# Usage: template_helmrelease.sh <path/to/helm-release.yaml>
set -euo pipefail

HELMRELEASE_PATH="${1:-}"
if [[ -z "$HELMRELEASE_PATH" ]]; then
  echo "❌ No HelmRelease path provided"
  exit 1
fi

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

# --------------------------------------------------
# Chart reference
# --------------------------------------------------
RELEASE_NAME="$(yq '.metadata.name' "$HELMRELEASE_PATH")"
NAMESPACE="$(yq '.metadata.namespace' "$HELMRELEASE_PATH")"
SOURCE_KIND="$(yq '.spec.chartRef.kind // .spec.chart.spec.sourceRef.kind' "$HELMRELEASE_PATH")"
REPO_NAME="$(yq '.spec.chartRef.name // .spec.chart.spec.sourceRef.name' "$HELMRELEASE_PATH")"
REPO_ARGS=()

case "$SOURCE_KIND" in
  HelmRepository)
    CHART_REF="$(yq '.spec.chart.spec.chart' "$HELMRELEASE_PATH")"
    CHART_VERSION="$(yq '.spec.chart.spec.version' "$HELMRELEASE_PATH")"
    REPO_URL="$(yq '.spec.url' "repositories/helm/${REPO_NAME}.yaml")"
    if [[ "$REPO_URL" == oci://* ]]; then
      CHART_REF="$REPO_URL/$CHART_REF"
    else
      REPO_ARGS=(--repo "$REPO_URL")
    fi
    ;;
  OCIRepository)
    CHART_REF="$(yq '.spec.url' "repositories/oci/${REPO_NAME}.yaml")"
    CHART_VERSION="$(yq '.spec.ref.tag' "repositories/oci/${REPO_NAME}.yaml")"
    ;;
  GitRepository)
    echo "⏭️ $HELMRELEASE_PATH skipped: the chart is in a Git repository that CI cannot read"
    exit 0
    ;;
  *)
    echo "❌ Unsupported chart source kind: $SOURCE_KIND"
    exit 1
    ;;
esac

echo "📦 Chart:    $CHART_REF@$CHART_VERSION"
echo "🏷️ Release:  $RELEASE_NAME ($NAMESPACE)"

# --------------------------------------------------
# Values, substituted like Flux does it
# --------------------------------------------------
RAW_VALUES="$WORK_DIR/raw.yaml"
VALUES_FILE="$WORK_DIR/values.yaml"
yq '.spec.values // {}' "$HELMRELEASE_PATH" > "$RAW_VALUES"

EXISTING_VARS=""
MISSING_VARS=()
while IFS= read -r var; do
  [[ -z "$var" ]] && continue
  if printenv "${var:2:-1}" >/dev/null; then
    EXISTING_VARS+="$var "
  else
    MISSING_VARS+=("$var")
  fi
done < <(grep -o '\${[A-Za-z_][A-Za-z0-9_]*}' "$RAW_VALUES" | sort -u || true)

# $${VAR} is an escape in Flux: it becomes a literal ${VAR}
sed 's/\$\${/__FLUX_ESCAPED_VAR__{/g' "$RAW_VALUES" \
  | envsubst "$EXISTING_VARS" \
  | sed 's/__FLUX_ESCAPED_VAR__{/${/g' > "$VALUES_FILE"

if [[ ${#MISSING_VARS[@]} -gt 0 ]]; then
  echo "⚠️ Unresolved variables (kept as-is, add them to dummyEnv in ci/.config.yaml):"
  printf '     • %s\n' "${MISSING_VARS[@]}"
fi

# --------------------------------------------------
# Render
# --------------------------------------------------
helm pull "$CHART_REF" "${REPO_ARGS[@]}" --version "$CHART_VERSION" \
  --untar --untardir "$WORK_DIR/chart" >/dev/null
CHART_DIR="$(dirname "$(find "$WORK_DIR/chart" -mindepth 2 -maxdepth 2 -name Chart.yaml)")"

# The cluster has the Barman Cloud plugin, TrueCharts requires it for CNPG backups and recovery
if ! helm template "$RELEASE_NAME" "$CHART_DIR" \
  --namespace "$NAMESPACE" \
  --api-versions barmancloud.cnpg.io/v1/ObjectStore \
  --values "$VALUES_FILE" > /dev/null; then
  echo "❌ $HELMRELEASE_PATH does not render"
  exit 1
fi
echo "✅ Renders, and the values match the chart schema"

# --------------------------------------------------
# Top-level values the chart does not know (TrueCharts only)
# --------------------------------------------------
# The TrueCharts common schema allows unknown keys. A section that was renamed or moved (cnpg ->
# dependencies.postgresql in common 2026) still renders, and the chart silently ignores it.
# Known are the keys in values.yaml and values.schema.json of the chart and its subcharts, the
# keys a template or the values themselves read as .Values.<key>, global, and custom <name>Image
# keys (imageSelector).
[[ "$REPO_NAME" == "truecharts" ]] || exit 0

known_keys="$(
  {
    echo global
    for file in "$CHART_DIR"/values.yaml "$CHART_DIR"/charts/*/values.yaml; do
      [[ -f "$file" ]] && yq 'keys | .[]' "$file"
    done
    for file in "$CHART_DIR"/values.schema.json "$CHART_DIR"/charts/*/values.schema.json; do
      [[ -f "$file" ]] && yq -p json -o yaml '.properties // {} | keys | .[]' "$file"
    done
    grep -rhoE '\.Values\.[A-Za-z0-9_]+' "$CHART_DIR" --include='*.tpl' --include='*.yaml' | sed 's/^\.Values\.//'
    grep -oE '\.Values\.[A-Za-z0-9_]+' "$VALUES_FILE" | sed 's/^\.Values\.//' || true
  } | sort -u
)"

unknown=()
while IFS= read -r key; do
  if [[ -n "$key" && "$key" != *Image ]] && ! grep -qxF -- "$key" <<< "$known_keys"; then
    unknown+=("$key")
  fi
done < <(yq 'keys | .[]' "$VALUES_FILE")

if [[ ${#unknown[@]} -gt 0 ]]; then
  printf "❌ The chart ignores the value '%s' (renamed or moved?)\n" "${unknown[@]}"
  exit 1
fi
echo "✅ The chart knows every top-level value"
