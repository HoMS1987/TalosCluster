#!/usr/bin/env bash
# Checks that the Kubernetes version of the tuppr plans is supported by their Talos version
# (based on alfi0812/talos). The supported range comes from the Talos source of that version:
# DefaultKubernetesVersion is the newest minor, SupportedKubernetesVersions the number of minors.
#
# talconfig.yaml is not checked: it is only used for new machine configs and may lag behind.
#
# Usage: talos_k8s_compat.sh   (from the repo root; needs yq and curl)
set -euo pipefail

PLANS="${PLANS_DIR:-clusters/main/kubernetes/system/system-upgrade/tuppr-plans/app}"
TALOS_VERSION="$(yq '.spec.talos.version' "$PLANS/talos.yaml")"
KUBERNETES_VERSION="$(yq '.spec.kubernetes.version' "$PLANS/kubernetes.yaml")"

VERSION_PATTERN='^v([0-9]+)\.([0-9]+)\.[0-9]+'
if [[ ! "$TALOS_VERSION" =~ $VERSION_PATTERN ]]; then
  echo "::error file=$PLANS/talos.yaml::Could not read the Talos version (got '$TALOS_VERSION')"
  exit 1
fi
if [[ ! "$KUBERNETES_VERSION" =~ $VERSION_PATTERN ]]; then
  echo "::error file=$PLANS/kubernetes.yaml::Could not read the Kubernetes version (got '$KUBERNETES_VERSION')"
  exit 1
fi
MAJOR="${BASH_REMATCH[1]}"
MINOR="${BASH_REMATCH[2]}"

CONSTANTS="$(curl -fsSL --retry 5 --retry-all-errors \
  "https://raw.githubusercontent.com/siderolabs/talos/${TALOS_VERSION}/pkg/machinery/constants/constants.go")"
DEFAULT="$(sed -nE 's/^\s*DefaultKubernetesVersion = "([0-9]+\.[0-9]+)\..*/\1/p' <<< "$CONSTANTS")"
SUPPORTED="$(sed -nE 's/^\s*SupportedKubernetesVersions = ([0-9]+).*/\1/p' <<< "$CONSTANTS")"
if [[ -z "$DEFAULT" || -z "$SUPPORTED" ]]; then
  echo "::error::Could not read the supported Kubernetes versions from the Talos $TALOS_VERSION source"
  exit 1
fi

MAX_MINOR="${DEFAULT#*.}"
MIN_MINOR=$((MAX_MINOR - SUPPORTED + 1))
RANGE="${DEFAULT%.*}.${MIN_MINOR} to ${DEFAULT}"

if [[ "$MAJOR" != "${DEFAULT%.*}" ]] || ((MINOR < MIN_MINOR || MINOR > MAX_MINOR)); then
  message="Talos $TALOS_VERSION does not support Kubernetes $KUBERNETES_VERSION (supported: $RANGE)"
  if [[ "$MAJOR" == "${DEFAULT%.*}" ]] && ((MINOR > MAX_MINOR)); then
    message+=". Upgrade Talos first"
  fi
  echo "::error file=$PLANS/kubernetes.yaml::$message"
  echo "❌ $message" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
  exit 1
fi

message="Talos $TALOS_VERSION supports Kubernetes $KUBERNETES_VERSION (supported: $RANGE)"
echo "✅ $message"
echo "✅ $message" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
