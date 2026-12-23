#!/usr/bin/env bash
set -euo pipefail

namespace=${E2E_NAMESPACE:-kasm-e2e}
release=${E2E_RELEASE:-kasm-e2e}
artifacts=${OCP_ARTIFACT_DIR:-artifacts/e2e-openshift}
apps_domain=${OCP_APPS_DOMAIN:-}
ws_hold_seconds=${E2E_WS_HOLD_SECONDS:-0}
keep_namespace=${KEEP_NAMESPACE:-0}
existing_namespace=${E2E_EXISTING_NAMESPACE:-0}
image_pull_policy=${E2E_IMAGE_PULL_POLICY:-IfNotPresent}
chart_dir=${CHART_DIR:-charts/kasm-helm}
trust_wait_seconds=${E2E_TRUST_WAIT_SECONDS:-120}
rollout_wait_seconds=${E2E_ROLLOUT_WAIT_SECONDS:-900}
failures=0
project_created=0
scenario_dir=""
scenario_tls_secret=""
image_pull_rate_limited=0
tls_secret_updated=0

default_scenarios="tests/values/openshift-full.yaml tests/values/openshift-trust.yaml tests/values/openshift-networkpolicy.yaml"
read -r -a scenarios <<<"${E2E_OPENSHIFT_SCENARIOS:-$default_scenarios}"

usage() {
  cat <<'EOF'
Usage: scripts/e2e-openshift.sh [--preflight | --help]

Runs the selected OpenShift Helm scenarios. Supply the kubeconfig path only through KUBECONFIG;
the script never prints its contents or Secret data.

Options:
  --preflight  Read-only access checks and server-side dry-run for every selected scenario
  --help       Show this help

Environment:
  E2E_NAMESPACE              Project name (default: kasm-e2e)
  E2E_EXISTING_NAMESPACE=1   Reuse the project; never create or delete it
  E2E_OPENSHIFT_SCENARIOS    Space-separated values files (run openshift-full.yaml first)
  E2E_IMAGE_PULL_POLICY      Helm imagePullPolicy override (default: IfNotPresent)
  E2E_RELEASE                Helm release name (default: kasm-e2e)
  OCP_APPS_DOMAIN            Apps domain override; otherwise read ingresses.config/cluster
  OCP_ARTIFACT_DIR           Diagnostic output directory
  KEEP_NAMESPACE=1           Keep the release and test objects; skip teardown
  E2E_WS_HOLD_SECONDS        Optional WebSocket probe duration (default: 0)

Recommended constrained-cluster first run:
  E2E_NAMESPACE=kasm-e2e E2E_EXISTING_NAMESPACE=1 \
    E2E_OPENSHIFT_SCENARIOS=tests/values/openshift-full.yaml \
    scripts/e2e-openshift.sh --preflight
EOF
}

value() { yq eval -r "$1" "$2"; }

certificate_sans() {
  local public_address=$1 values_file zone zone_names zone_slug service_name
  shift
  {
    printf 'DNS:%s\n' "$public_address"
    for values_file in "$@"; do
      zone_names=$(yq eval -r '.kasmZones[]?.name' "$values_file")
      [[ -n "$zone_names" ]] || zone_names=default
      while IFS= read -r zone; do
        zone_slug=$(printf '%s' "$zone" | sed -E 's/[^a-zA-Z0-9]+/-/g' | tr '[:upper:]' '[:lower:]')
        service_name=$(printf '%.63s' "${release}-proxy-${zone_slug}")
        service_name=${service_name%-}
        printf 'DNS:%s\n' "$service_name"
        printf 'DNS:%s.%s\n' "$service_name" "$namespace"
        printf 'DNS:%s.%s.svc\n' "$service_name" "$namespace"
        printf 'DNS:%s.%s.svc.cluster.local\n' "$service_name" "$namespace"
      done <<<"$zone_names"
    done
  } | sort -u | paste -sd, -
}

build_helm_args() {
  local values_file=$1 public_address=$2 cert_file=$3 resolver_override=${4:-}
  local route_set cert_manager destination_ca trusted inject cert_count
  helm_args=(-f "$values_file" --set-string "publicAddr=$public_address"
    --set-string "imagePullPolicy=$image_pull_policy"
    --set dbManagement.initJobTTLSecondsAfterFinished=3600)
  [[ -z "$resolver_override" ]] || helm_args+=(--set-string "nginxResolver=$resolver_override")
  route_set=$(value '.route != null and (.route | has("enabled"))' "$values_file")
  [[ "$route_set" == true ]] || helm_args+=(--set ingress.enabled=false --set route.enabled=true)
  cert_manager=$(value '.certificate.certManager.enabled // false' "$values_file")
  scenario_tls_secret=""
  if [[ "$cert_manager" != true ]]; then
    scenario_tls_secret=$(value '.certificate.secretName // ""' "$values_file")
    if [[ -z "$scenario_tls_secret" ]]; then
      scenario_tls_secret=kasm-e2e-tls
      helm_args+=(--set-string "certificate.secretName=$scenario_tls_secret")
    fi
  fi
  destination_ca=$(value '.route.tls.destinationCACertificate // ""' "$values_file")
  [[ -z "$destination_ca" ]] || helm_args+=(--set-file "route.tls.destinationCACertificate=$cert_file")
  trusted=$(value '.trustedCaBundle.enabled // false' "$values_file")
  inject=$(value '.trustedCaBundle.openshiftInject // false' "$values_file")
  cert_count=$(value '(.trustedCaBundle.caCerts // {}) | length' "$values_file")
  if [[ "$trusted" == true && "$inject" != true && "$cert_count" == 0 ]]; then
    helm_args+=(--set-file "trustedCaBundle.caCerts.ca-bundle\\.crt=$cert_file")
  fi
}

case ${1:-} in
  --help|-h) usage; exit 0 ;;
  --print-helm-args)
    [[ $# -eq 2 ]] || { printf 'Usage: %s --print-helm-args <values-file>\n' "$0" >&2; exit 2; }
    command -v yq >/dev/null || { printf 'Required command not found: yq\n' >&2; exit 2; }
    build_helm_args "$2" "${OCP_APPS_DOMAIN:-kasm-e2e.apps.example.test}" \
      "${E2E_TLS_CERT_FILE:-/tmp/kasm-e2e-dummy-ca.pem}"
    printf '%q ' "${helm_args[@]}"; printf '\n'; exit 0 ;;
  --print-certificate-sans)
    [[ $# -ge 3 ]] || { printf 'Usage: %s --print-certificate-sans <public-address> <values-file>...\n' "$0" >&2; exit 2; }
    command -v yq >/dev/null || { printf 'Required command not found: yq\n' >&2; exit 2; }
    certificate_sans "$2" "${@:3}"
    exit 0 ;;
  --preflight|'') ;;
  *) usage >&2; exit 2 ;;
esac
preflight=${1:-}

commands=(oc helm yq)
[[ "$preflight" == --preflight ]] || commands+=(curl jq openssl column)
for command in "${commands[@]}"; do
  command -v "$command" >/dev/null || { printf 'Required command not found: %s\n' "$command" >&2; exit 2; }
done

run_preflight() {
  local domain dns_ip sa resource values_file scenario row
  local tmp_dir cert_file
  local -a rows=()
  tmp_dir=$(mktemp -d)
  # shellcheck disable=SC2064 # expand now: tmp_dir is local and gone when the EXIT trap fires
  trap "rm -rf '$tmp_dir'" EXIT
  cert_file="$tmp_dir/ca.crt"
  printf '%s\n' '-----BEGIN CERTIFICATE-----' preflight-placeholder '-----END CERTIFICATE-----' >"$cert_file"
  if sa=$(oc whoami 2>"$tmp_dir/whoami.err"); then
    printf 'Authenticated as %s\n' "$sa"
    rows+=("oc whoami"$'\t'PASS$'\t'"$sa")
  else rows+=("oc whoami"$'\t'FAIL$'\t'"authentication failed"); fi
  if domain=$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}' 2>"$tmp_dir/domain.err") && [[ -n "$domain" ]]; then
    rows+=("get ingresses.config/cluster"$'\t'PASS$'\t'"$domain")
  else rows+=("get ingresses.config/cluster"$'\t'FAIL$'\t'"cannot read apps domain"); domain=""; fi
  [[ -z "$apps_domain" ]] || domain=$apps_domain
  if dns_ip=$(oc get svc dns-default -n openshift-dns -o jsonpath='{.spec.clusterIP}' 2>"$tmp_dir/dns.err") && [[ -n "$dns_ip" ]]; then
    rows+=("get openshift-dns/dns-default"$'\t'PASS$'\t'"$dns_ip")
  else rows+=("get openshift-dns/dns-default"$'\t'FAIL$'\t'"cannot read ClusterIP"); dns_ip=""; fi
  for resource in deployments statefulsets jobs routes roles rolebindings networkpolicies pvc; do
    if [[ $(oc auth can-i create "$resource" -n "$namespace" 2>/dev/null) == yes ]]; then
      rows+=("create $resource"$'\t'PASS$'\t'"$namespace")
    else rows+=("create $resource"$'\t'FAIL$'\t'"denied in $namespace"); fi
  done
  if oc get sc gp3-csi >/dev/null 2>"$tmp_dir/sc.err"; then
    rows+=("get storageclass/gp3-csi"$'\t'PASS$'\t'present)
  else rows+=("get storageclass/gp3-csi"$'\t'INFO$'\t'"not visible (allowed)"); fi
  for values_file in "${scenarios[@]}"; do
    scenario=$(basename "$values_file")
    if [[ -z "$domain" || -z "$dns_ip" ]]; then
      rows+=("server dry-run $scenario"$'\t'FAIL$'\t'"apps domain or DNS IP unavailable")
      continue
    fi
    build_helm_args "$values_file" "kasm-e2e.${domain}" "$cert_file" "$dns_ip"
    if helm template "$release" "$chart_dir" -n "$namespace" "${helm_args[@]}" |
      oc apply --dry-run=server -n "$namespace" -f - >"$tmp_dir/$scenario.out" 2>"$tmp_dir/$scenario.err"; then
      rows+=("server dry-run $scenario"$'\t'PASS$'\t'"admission accepted")
    else rows+=("server dry-run $scenario"$'\t'FAIL$'\t'"render or admission rejected"); fi
  done
  printf '\nCHECK\tRESULT\tDETAIL\n'; printf '%s\n' "${rows[@]}"
  printf '\nServer dry-run checks API admission for workload controllers. SCC admission occurs when Pods\n'
  printf 'are created, not when Deployments/StatefulSets are admitted, so this does not prove SCC assignment.\n'
  for row in "${rows[@]}"; do [[ $row != *$'\tFAIL\t'* ]] || return 1; done
}

if [[ "$preflight" == --preflight ]]; then run_preflight; exit $?; fi

mkdir -p "$artifacts"
summary="$artifacts/summary.tsv"
printf 'SCENARIO\tRESULT\tFAILURES\n' >"$summary"

teardown_release() {
  local output_dir=${1:-$artifacts} resource object
  local -a objects=()
  if [[ "$keep_namespace" == 1 ]]; then
    printf 'KEEP_NAMESPACE=1; skipped release teardown in %s\n' "$namespace"; return
  fi
  mkdir -p "$output_dir"
  if helm status "$release" -n "$namespace" >/dev/null 2>&1; then
    printf 'Deleting helm release/%s from %s\n' "$release" "$namespace"
    helm uninstall "$release" -n "$namespace" >"$output_dir/helm-uninstall.log" 2>&1 || true
  fi
  for resource in pvc jobs pods configmaps secrets serviceaccounts roles rolebindings networkpolicies cronjobs deployments statefulsets services routes; do
    while IFS= read -r object; do [[ -z "$object" ]] || objects+=("$object"); done < <(
      oc get "$resource" -n "$namespace" -l "app.kubernetes.io/instance=${release}" -o name 2>/dev/null || true)
  done
  [[ -z "$scenario_tls_secret" ]] || objects+=("secret/$scenario_tls_secret")
  objects+=("job/${release}-backup-e2e")
  if (( ${#objects[@]} )); then
    printf '%s\n' "${objects[@]}" | sort -u >"$output_dir/deleted-objects.txt"
    printf 'Deleting from %s:\n' "$namespace"; sed 's/^/  /' "$output_dir/deleted-objects.txt"
    while IFS= read -r object; do
      oc delete -n "$namespace" "$object" --ignore-not-found --wait=true >>"$output_dir/object-delete.log" 2>&1 || true
    done <"$output_dir/deleted-objects.txt"
  else printf 'No release-labelled or script-created objects to delete from %s.\n' "$namespace"; fi
}

cleanup() {
  if (( project_created == 1 )); then
    if [[ "$keep_namespace" == 1 ]]; then
      printf 'KEEP_NAMESPACE=1; retained project %s\n' "$namespace" >"$artifacts/project-retained.txt"
    else oc delete project "$namespace" --wait=false >"$artifacts/project-delete.log" 2>&1 || true; fi
  elif [[ "$existing_namespace" == 1 ]]; then teardown_release "${scenario_dir:-$artifacts}"; fi
}
trap cleanup EXIT

if [[ "$existing_namespace" == 1 ]]; then
  [[ $(oc auth can-i create deployments -n "$namespace" 2>/dev/null) == yes ]] || {
    printf 'Cannot create deployments in existing project %s; check the ServiceAccount role.\n' "$namespace" >&2; exit 2; }
else
  if oc get project "$namespace" >/dev/null 2>&1; then
    printf 'Project %s already exists. Set E2E_EXISTING_NAMESPACE=1 to reuse it safely.\n' "$namespace" >&2; exit 2
  fi
  oc new-project "$namespace" >"$artifacts/project-create.log"; project_created=1
fi

[[ -n "$apps_domain" ]] || apps_domain=$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}')
[[ -n "$apps_domain" ]] || { printf 'Could not determine the OpenShift apps domain.\n' >&2; exit 2; }
public_addr="kasm-e2e.${apps_domain}"
dns_ip=$(oc get svc dns-default -n openshift-dns -o jsonpath='{.spec.clusterIP}')

record() {
  local name=$1 result=$2 detail=${3:-}
  printf '%s\t%s\t%s\n' "$name" "$result" "$detail" >>"$scenario_dir/checks.tsv"
  printf '[%s] %s: %s%s\n' "$(basename "$scenario_dir")" "$result" "$name" "${detail:+ ($detail)}"
  [[ "$result" != FAIL ]] || failures=$((failures + 1))
}

certificate_is_reusable() {
  local cert_file=$1 san
  openssl x509 -in "$cert_file" -noout -checkend 86400 >/dev/null 2>&1 || return 1
  while IFS= read -r san; do
    openssl x509 -in "$cert_file" -noout -checkhost "$san" >/dev/null 2>&1 || return 1
  done < <(certificate_sans "$public_addr" "${scenarios[@]}" | tr ',' '\n' | sed 's/^DNS://')
}

prepare_tls_certificate() {
  local secret_name=$1
  tls_cert="$scenario_dir/tls.crt"
  tls_key="$scenario_dir/tls.key"
  tls_secret_updated=0

  if oc get secret "$secret_name" -n "$namespace" >/dev/null 2>&1 &&
    oc get secret "$secret_name" -n "$namespace" -o jsonpath='{.data.tls\.crt}' |
      base64 -d >"$tls_cert" && certificate_is_reusable "$tls_cert"; then
    printf 'Reusing certificate from secret/%s; required SANs are present and it is valid for more than 24 hours.\n' \
      "$secret_name"
    return
  fi

  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=${public_addr}" \
    -addext "subjectAltName=$(certificate_sans "$public_addr" "${scenarios[@]}")" \
    -keyout "$tls_key" -out "$tls_cert" >"$scenario_dir/openssl.log" 2>&1
  oc create secret tls "$secret_name" --cert="$tls_cert" --key="$tls_key" -n "$namespace" \
    --dry-run=client -o yaml | oc apply -f - >"$scenario_dir/tls-secret.log"
  tls_secret_updated=1
}

restart_tls_secret_mounts() {
  local secret_name=$1 workload failed=0
  local -a workloads=()
  oc get deploy,sts -n "$namespace" -l "app.kubernetes.io/instance=${release}" \
    -o json >"$scenario_dir/tls-secret-workloads.json"
  mapfile -t workloads < <(jq -r --arg secret "$secret_name" '.items[]
    | select(any(.spec.template.spec.volumes[]?; .secret.secretName == $secret))
    | ((.kind | ascii_downcase) + "/" + .metadata.name)' "$scenario_dir/tls-secret-workloads.json")
  if (( ${#workloads[@]} == 0 )); then
    record "proxy restarted to load new TLS secret" FAIL "no Deployment or StatefulSet mounts secret/$secret_name"
    return
  fi
  : >"$scenario_dir/tls-secret-rollout.log"
  for workload in "${workloads[@]}"; do
    if ! oc rollout restart "$workload" -n "$namespace" >>"$scenario_dir/tls-secret-rollout.log" 2>&1 ||
      ! oc rollout status "$workload" -n "$namespace" --timeout="${rollout_wait_seconds}s" \
        >>"$scenario_dir/tls-secret-rollout.log" 2>&1; then
      failed=1
    fi
  done
  if (( failed == 0 )); then
    record "proxy restarted to load new TLS secret" PASS "${workloads[*]}"
  else
    record "proxy restarted to load new TLS secret" FAIL "see tls-secret-rollout.log"
  fi
}

dump_scenario_diagnostics() {
  local pod
  oc get all -n "$namespace" -o wide >"$scenario_dir/resources.txt" 2>&1 || true
  oc get events -n "$namespace" --sort-by=.lastTimestamp >"$scenario_dir/events.txt" 2>&1 || true
  while IFS= read -r pod; do
    [[ -n "$pod" ]] || continue
    oc logs -n "$namespace" "$pod" --all-containers --tail=2000 >"$scenario_dir/$pod.log" 2>&1 || true
    oc logs -n "$namespace" "$pod" --all-containers --previous --tail=2000 >"$scenario_dir/$pod.previous.log" 2>&1 || true
  done < <(oc get pods -n "$namespace" -l "app.kubernetes.io/instance=${release}" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)
}

detect_image_pull_failure() {
  local pods_json=$1 pull_failures pod message
  pull_failures=$(jq -r '.items[] as $p
    | (($p.status.initContainerStatuses // []) + ($p.status.containerStatuses // []))[]?
    | select(.state.waiting.reason == "ErrImagePull" or .state.waiting.reason == "ImagePullBackOff")
    | [$p.metadata.name, .name, .state.waiting.reason, (.state.waiting.message // "")] | @tsv' "$pods_json")
  [[ -n "$pull_failures" ]] || return 1
  printf '%s\n' "$pull_failures" >"$scenario_dir/image-pull-failures.tsv"
  oc get events -n "$namespace" --field-selector reason=Failed >"$scenario_dir/image-pull-events.txt" 2>&1 || true
  while IFS=$'\t' read -r pod _ _ message; do
    oc describe pod "$pod" -n "$namespace" >"$scenario_dir/$pod.describe.txt" 2>&1 || true
    [[ ${message,,} != *toomanyrequests* && ${message,,} != *rate\ limit* ]] || image_pull_rate_limited=1
  done <<<"$pull_failures"
  grep -Eqi 'toomanyrequests|rate.?limit' "$scenario_dir/image-pull-events.txt" && image_pull_rate_limited=1 || true
}

wait_for_rollouts() {
  local elapsed=0 pods_json="$scenario_dir/rollout-pods.json" workload all_complete
  local -a workloads=()
  while (( elapsed < rollout_wait_seconds )); do
    oc get pods -n "$namespace" -l "app.kubernetes.io/instance=${release}" -o json >"$pods_json"
    capture_db_init_status
    if detect_image_pull_failure "$pods_json"; then
      record "image pull" FAIL "ErrImagePull/ImagePullBackOff; run stopped"; return 3
    fi
    workloads=()
    if oc get deployment,statefulset -n "$namespace" -l "app.kubernetes.io/instance=${release}" \
      -o name >"$scenario_dir/workloads.txt" 2>"$scenario_dir/workloads.err"; then
      mapfile -t workloads <"$scenario_dir/workloads.txt"
    fi
    : >"$scenario_dir/workload-rollout.log"
    all_complete=true
    for workload in "${workloads[@]}"; do
      [[ -n "$workload" ]] || continue
      if ! oc rollout status "$workload" -n "$namespace" --timeout=1s \
        >>"$scenario_dir/workload-rollout.log" 2>&1; then
        all_complete=false
      fi
    done
    if (( ${#workloads[@]} > 0 )) && [[ "$all_complete" == true ]]; then
      record "workload rollouts complete" PASS; return 0
    fi
    sleep 5; elapsed=$((elapsed + 5))
  done
  record "workload rollouts complete" FAIL "timed out after ${rollout_wait_seconds}s"; return 1
}

capture_db_init_status() {
  local job_json="$scenario_dir/db-init-job.json"
  if oc get "job/${release}-db-init" -n "$namespace" -o json >"${job_json}.tmp" 2>/dev/null; then
    mv "${job_json}.tmp" "$job_json"
    jq -c . "$job_json" >>"$scenario_dir/db-init-job-status.jsonl"
    if jq -e '(.status.succeeded // 0) > 0 or
      any(.status.conditions[]?; .type == "Complete" and .status == "True")' "$job_json" >/dev/null; then
      : >"$scenario_dir/db-init-complete"
    fi
  else
    rm -f "${job_json}.tmp"
  fi
}

api_ready_after_db_init() {
  local api_pods="$scenario_dir/db-init-api-pods.json"
  oc get pods -n "$namespace" \
    -l "app.kubernetes.io/instance=${release},app.kubernetes.io/component=api" \
    -o json >"$api_pods" 2>/dev/null &&
    jq -e 'any(.items[]?;
      any(.status.conditions[]?; .type == "Ready" and .status == "True") and
      any(.status.initContainerStatuses[]?;
        .name == "db-is-ready" and (.state.terminated.exitCode // -1) == 0))' "$api_pods" >/dev/null
}

db_init_has_completion_evidence() {
  [[ -f "$scenario_dir/db-init-complete" ]] ||
    { [[ -s "$scenario_dir/db-init-job.json" ]] &&
      jq -e '(.status.succeeded // 0) > 0 or
        any(.status.conditions[]?; .type == "Complete" and .status == "True")' \
        "$scenario_dir/db-init-job.json" >/dev/null; } ||
    api_ready_after_db_init
}

wait_for_db_init_job() {
  local elapsed=0 job_json="$scenario_dir/db-init-check.json"
  : >"$scenario_dir/db-init-wait.log"
  while (( elapsed < 600 )); do
    if ! oc get "job/${release}-db-init" -n "$namespace" -o json >"$job_json" \
      2>>"$scenario_dir/db-init-wait.log"; then
      return 2
    fi
    if jq -e 'any(.status.conditions[]?; .type == "Failed" and .status == "True")' "$job_json" >/dev/null; then
      printf 'db-init Job has Failed=True\n' >>"$scenario_dir/db-init-wait.log"
      return 3
    fi
    if jq -e '(.status.succeeded // 0) > 0 or
      any(.status.conditions[]?; .type == "Complete" and .status == "True")' "$job_json" >/dev/null; then
      cp "$job_json" "$scenario_dir/db-init-job.json"
      : >"$scenario_dir/db-init-complete"
      return 0
    fi
    sleep 5
    elapsed=$((elapsed + 5))
  done
  printf 'timed out after 600s\n' >>"$scenario_dir/db-init-wait.log"
  return 1
}

check_db_init() {
  local job_json="$scenario_dir/db-init-check.json" wait_rc=0
  capture_db_init_status
  if oc get "job/${release}-db-init" -n "$namespace" -o json >"$job_json" 2>"$scenario_dir/db-init-get.err"; then
    if jq -e 'any(.status.conditions[]?; .type == "Failed" and .status == "True")' "$job_json" >/dev/null; then
      record "database init job Completed" FAIL "Job has Failed condition; see db-init-check.json"
    elif wait_for_db_init_job; then
      record "database init job Completed" PASS
    else
      wait_rc=$?
      if (( wait_rc == 3 )); then
        record "database init job Completed" FAIL "Job has Failed condition; see db-init-check.json"
      elif db_init_has_completion_evidence; then
        record "database init job Completed" PASS "Job removed after success; completion evidence retained"
      else
        record "database init job Completed" FAIL "wait failed without completion evidence; see db-init-wait.log"
      fi
    fi
  elif db_init_has_completion_evidence; then
    record "database init job Completed" PASS "Job removed after success; completion evidence retained"
  else
    record "database init job Completed" FAIL "Job not found and no completion evidence"
  fi
}

check_pods() {
  local pods_json=$1 bad_scc bad_ready
  bad_scc=$(jq -r '.items[] | select(.metadata.annotations["openshift.io/scc"] != "restricted-v2")
    | "\(.metadata.name)=\(.metadata.annotations["openshift.io/scc"] // "missing")"' "$pods_json")
  if [[ -n "$bad_scc" ]]; then
    record "all pods use restricted-v2 SCC" FAIL "$bad_scc"
  else
    record "all pods use restricted-v2 SCC" PASS
  fi
  bad_ready=$(jq -r '.items[] | select((.status.phase == "Running" and
    ([.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length) == 0)
    or (.status.phase != "Running" and .status.phase != "Succeeded"))
    | "\(.metadata.name)=\(.status.phase)"' "$pods_json")
  if [[ -n "$bad_ready" ]]; then
    record "all running pods Ready; job pods Succeeded" FAIL "$bad_ready"
  else
    record "all running pods Ready; job pods Succeeded" PASS
  fi
}

run_scenario() {
  local values_file=$1 scenario start_failures route_name route_host http_code resolver configmap_name
  local db_initialize backup_enabled trusted inject service_ca termination rollout_rc=0 elapsed
  local service_ca_errors service_name secret_name
  scenario=$(basename "$values_file" .yaml); scenario_dir="$artifacts/$scenario"; mkdir -p "$scenario_dir"
  printf 'CHECK\tRESULT\tDETAIL\n' >"$scenario_dir/checks.tsv"; start_failures=$failures
  tls_cert="$scenario_dir/tls.crt"
  build_helm_args "$values_file" "$public_addr" "$tls_cert"
  if [[ -n "$scenario_tls_secret" ]]; then
    prepare_tls_certificate "$scenario_tls_secret"
    build_helm_args "$values_file" "$public_addr" "$tls_cert"
  else
    tls_secret_updated=0
  fi
  printf 'helm arguments: '; printf '%q ' "${helm_args[@]}"; printf '\n'
  db_initialize=$(value '.dbManagement.initialize // true' "$values_file")
  backup_enabled=$(value '.dbManagement.backupCron.enabled // false' "$values_file")
  trusted=$(value '.trustedCaBundle.enabled // false' "$values_file")
  inject=$(value '.trustedCaBundle.openshiftInject // false' "$values_file")
  service_ca=$(value '.serviceCa.enabled // false' "$values_file")
  termination=$(value '.route.tls.termination // "edge"' "$values_file")
  if helm upgrade --install "$release" "$chart_dir" -n "$namespace" --timeout 20m "${helm_args[@]}" >"$scenario_dir/helm.log" 2>&1; then
    record "Helm install" PASS
  else
    record "Helm install" FAIL "see helm.log"; dump_scenario_diagnostics
    printf '%s\tFAIL\t%s\n' "$scenario" "$((failures - start_failures))" >>"$summary"; return
  fi
  if [[ -z "$scenario_tls_secret" ]]; then
    record "proxy restarted to load new TLS secret" SKIP "certificate Secret is managed externally"
  elif (( tls_secret_updated == 1 )); then
    restart_tls_secret_mounts "$scenario_tls_secret"
  else
    record "proxy restarted to load new TLS secret" SKIP "existing certificate reused"
  fi
  wait_for_rollouts || rollout_rc=$?
  if (( rollout_rc == 3 )); then printf '%s\tFAIL\timage pull\n' "$scenario" >>"$summary"; return 3; fi
  if [[ "$db_initialize" != true ]]; then record "database init job Completed" SKIP "dbManagement.initialize=false"
  else check_db_init; fi
  if [[ "$backup_enabled" != true ]]; then record "database backup job Completed" SKIP "dbManagement.backupCron.enabled=false"
  elif oc create job -n "$namespace" "${release}-backup-e2e" --from="cronjob/${release}-db-backup" >"$scenario_dir/backup-create.log" 2>&1 &&
    oc wait -n "$namespace" --for=condition=Complete "job/${release}-backup-e2e" --timeout=10m >"$scenario_dir/backup-wait.log" 2>&1; then
    record "database backup job Completed" PASS
  else record "database backup job Completed" FAIL "see backup-create.log and backup-wait.log"; fi
  oc get pods -n "$namespace" -l "app.kubernetes.io/instance=${release}" -o json >"$scenario_dir/pods.json"
  check_pods "$scenario_dir/pods.json"
  route_name=$(oc get route -n "$namespace" -l "app.kubernetes.io/instance=${release}" -o jsonpath='{.items[0].metadata.name}')
  if [[ -n "$route_name" && $(oc get route "$route_name" -n "$namespace" -o jsonpath='{.status.ingress[0].conditions[?(@.type=="Admitted")].status}') == True ]]; then
    record "Route admitted" PASS "$route_name"
  else record "Route admitted" FAIL "${route_name:-route not found}"; fi
  route_host=$(oc get route "$route_name" -n "$namespace" -o jsonpath='{.spec.host}' 2>/dev/null || true)
  http_code=$(curl --silent --show-error --insecure --output "$scenario_dir/login.html" --write-out '%{http_code}' "https://${route_host}/" 2>"$scenario_dir/curl.err" || true)
  if [[ "$http_code" == 200 ]] && grep -q "api/basemanifest" "$scenario_dir/login.html"; then record "$termination Route HTTPS login page returns 200" PASS
  else record "$termination Route HTTPS login page returns 200" FAIL "HTTP ${http_code:-none}"; fi
  resolver=$(oc get configmap -n "$namespace" -l "app.kubernetes.io/instance=${release},app.kubernetes.io/component=proxy-settings" \
    -o jsonpath='{.items[0].data.resolver\.conf}' | sed -n 's/^resolver \([^ ]*\).*/\1/p')
  if [[ "$resolver" == "$dns_ip" ]]; then
    record "nginx resolver equals openshift-dns Service IP" PASS "$resolver"
  else
    record "nginx resolver equals openshift-dns Service IP" FAIL "got ${resolver:-empty}; want $dns_ip"
  fi
  if [[ "$trusted" != true ]]; then record "trust ConfigMap contains ca-bundle.crt" SKIP "trustedCaBundle.enabled=false"
  else
    if [[ "$inject" == true ]]; then
      configmap_name=$(oc get configmap -n "$namespace" -l "config.openshift.io/inject-trusted-cabundle=true,app.kubernetes.io/instance=${release}" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
      elapsed=0
      while [[ -z "$configmap_name" || -z $(oc get configmap "$configmap_name" -n "$namespace" -o jsonpath='{.data.ca-bundle\.crt}' 2>/dev/null) ]]; do
        (( elapsed >= trust_wait_seconds )) && break; sleep 2; elapsed=$((elapsed + 2))
        configmap_name=$(oc get configmap -n "$namespace" -l "config.openshift.io/inject-trusted-cabundle=true,app.kubernetes.io/instance=${release}" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
      done
    else configmap_name=$(oc get configmap -n "$namespace" -l "app.kubernetes.io/instance=${release},app.kubernetes.io/component=ca-bundle-cert" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true); fi
    if [[ -n "$configmap_name" && -n $(oc get configmap "$configmap_name" -n "$namespace" -o jsonpath='{.data.ca-bundle\.crt}' 2>/dev/null) ]]; then
      record "trust ConfigMap contains ca-bundle.crt" PASS "$configmap_name"
    else record "trust ConfigMap contains ca-bundle.crt" FAIL "${configmap_name:-ConfigMap not found}"; fi
  fi
  if [[ "$service_ca" == true ]]; then
    service_ca_errors=$(oc get service -n "$namespace" -l "app.kubernetes.io/instance=${release},app.kubernetes.io/component=proxy" -o json |
      jq -r '.items[] | [.metadata.name, .metadata.annotations["service.beta.openshift.io/serving-cert-secret-name"]] | @tsv' |
      while IFS=$'\t' read -r service_name secret_name; do
        [[ -n "$secret_name" ]] || { printf '%s: annotation missing\n' "$service_name"; continue; }
        oc get secret "$secret_name" -n "$namespace" >/dev/null 2>&1 || printf '%s: Secret %s not found\n' "$service_name" "$secret_name"
      done)
    if [[ -n "$service_ca_errors" ]]; then
      record "proxy Services have service-ca certificate Secrets" FAIL "$service_ca_errors"
    else
      record "proxy Services have service-ca certificate Secrets" PASS
    fi
  fi
  if (( ws_hold_seconds > 0 )); then
    if timeout "${ws_hold_seconds}s" curl --silent --show-error --insecure --include --no-buffer -H 'Connection: Upgrade' -H 'Upgrade: websocket' \
      "https://${route_host}/desktop/e2e/vnc/websockify" >"$scenario_dir/websocket-probe.txt" 2>&1; then
      record "optional WebSocket hold probe" FAIL "connection ended before ${ws_hold_seconds}s"
    elif grep -q ' 101 ' "$scenario_dir/websocket-probe.txt"; then record "optional WebSocket hold probe" PASS "held ${ws_hold_seconds}s"
    else record "optional WebSocket hold probe" FAIL "no authenticated 101 upgrade; see websocket-probe.txt"; fi
  else record "optional WebSocket hold probe" SKIP "E2E_WS_HOLD_SECONDS=0"; fi
  if (( failures > start_failures )); then
    dump_scenario_diagnostics; printf '%s\tFAIL\t%s\n' "$scenario" "$((failures - start_failures))" >>"$summary"
  else printf '%s\tPASS\t0\n' "$scenario" >>"$summary"; fi
  teardown_release "$scenario_dir"
}

for scenario_values in "${scenarios[@]}"; do
  scenario_rc=0; run_scenario "$scenario_values" || scenario_rc=$?
  if (( scenario_rc == 3 )); then
    column -t -s $'\t' "$summary"
    if (( image_pull_rate_limited )); then printf 'Image pull failed because Docker Hub reported a rate limit; stopping immediately.\n' >&2
    else printf 'Image pull failed; stopping immediately.\n' >&2; fi
    exit 3
  fi
  if [[ "$keep_namespace" == 1 ]]; then printf 'KEEP_NAMESPACE=1; stopping after the first scenario to preserve its release.\n'; break; fi
done
column -t -s $'\t' "$summary"
if (( failures )); then printf '%s check(s) failed; artifacts: %s\n' "$failures" "$artifacts" >&2; exit 1; fi
printf 'All OpenShift e2e checks passed; artifacts: %s\n' "$artifacts"
