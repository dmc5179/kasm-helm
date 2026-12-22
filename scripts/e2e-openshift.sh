#!/usr/bin/env bash
set -euo pipefail

namespace=${E2E_NAMESPACE:-kasm-e2e}
release=${E2E_RELEASE:-kasm-e2e}
artifacts=${OCP_ARTIFACT_DIR:-artifacts/e2e-openshift}
apps_domain=${OCP_APPS_DOMAIN:-}
ws_hold_seconds=${E2E_WS_HOLD_SECONDS:-0}
keep_namespace=${KEEP_NAMESPACE:-0}
chart_dir=${CHART_DIR:-charts/kasm-helm}
trust_wait_seconds=${E2E_TRUST_WAIT_SECONDS:-120}
failures=0
project_created=0
scenario_dir=""

default_scenarios="tests/values/openshift-full.yaml tests/values/openshift-trust.yaml tests/values/openshift-networkpolicy.yaml"
read -r -a scenarios <<<"${E2E_OPENSHIFT_SCENARIOS:-$default_scenarios}"

value() {
  local expression=$1
  local values_file=$2
  yq eval -r "$expression" "$values_file"
}

build_helm_args() {
  local values_file=$1
  local public_address=$2
  local cert_file=$3
  local route_enabled_set cert_manager_enabled destination_ca trusted_enabled trust_inject trust_certs

  helm_args=(-f "$values_file" --set-string "publicAddr=$public_address")
  route_enabled_set=$(value '.route != null and (.route | has("enabled"))' "$values_file")
  if [[ "$route_enabled_set" != "true" ]]; then
    helm_args+=(--set ingress.enabled=false --set route.enabled=true)
  fi

  # The chart's workloads mount certificate.secretName unless cert-manager creates it.
  cert_manager_enabled=$(value '.certificate.certManager.enabled // false' "$values_file")
  scenario_tls_secret=""
  if [[ "$cert_manager_enabled" != "true" ]]; then
    scenario_tls_secret=$(value '.certificate.secretName // ""' "$values_file")
    if [[ -z "$scenario_tls_secret" ]]; then
      scenario_tls_secret=kasm-e2e-tls
      helm_args+=(--set-string "certificate.secretName=$scenario_tls_secret")
    fi
  fi

  destination_ca=$(value '.route.tls.destinationCACertificate // ""' "$values_file")
  if [[ -n "$destination_ca" ]]; then
    helm_args+=(--set-file "route.tls.destinationCACertificate=$cert_file")
  fi

  trusted_enabled=$(value '.trustedCaBundle.enabled // false' "$values_file")
  trust_inject=$(value '.trustedCaBundle.openshiftInject // false' "$values_file")
  trust_certs=$(value '(.trustedCaBundle.caCerts // {}) | length' "$values_file")
  if [[ "$trusted_enabled" == "true" && "$trust_inject" != "true" && "$trust_certs" == "0" ]]; then
    helm_args+=(--set-file "trustedCaBundle.caCerts.ca-bundle\\.crt=$cert_file")
  fi
}

if [[ "${1:-}" == "--print-helm-args" ]]; then
  [[ $# -eq 2 ]] || { printf 'Usage: %s --print-helm-args <values-file>\n' "$0" >&2; exit 2; }
  command -v yq >/dev/null 2>&1 || { printf 'Required command not found: yq\n' >&2; exit 2; }
  build_helm_args "$2" "${OCP_APPS_DOMAIN:-kasm-e2e.apps.example.test}" \
    "${E2E_TLS_CERT_FILE:-/tmp/kasm-e2e-dummy-ca.pem}"
  printf '%q ' "${helm_args[@]}"
  printf '\n'
  exit 0
fi

mkdir -p "$artifacts"
summary="$artifacts/summary.tsv"
printf 'SCENARIO\tRESULT\tFAILURES\n' >"$summary"

cleanup() {
  if (( project_created == 1 )) && [[ "$keep_namespace" != "1" ]]; then
    oc delete project "$namespace" --wait=false >"$artifacts/project-delete.log" 2>&1 || true
  elif (( project_created == 1 )); then
    printf 'KEEP_NAMESPACE=1; retained project %s\n' "$namespace" \
      >"$artifacts/project-retained.txt"
  fi
}
trap cleanup EXIT

for command in oc helm curl jq openssl column yq; do
  if ! command -v "$command" >/dev/null 2>&1; then
    printf 'Required command not found: %s\n' "$command" >&2
    exit 2
  fi
done

if oc get project "$namespace" >/dev/null 2>&1; then
  printf 'Project %s already exists; refusing to reuse or delete it. Choose a fresh E2E_NAMESPACE.\n' \
    "$namespace" >&2
  exit 2
fi

oc new-project "$namespace" >"$artifacts/project-create.log"
project_created=1

if [[ -z "$apps_domain" ]]; then
  apps_domain=$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}')
fi
if [[ -z "$apps_domain" ]]; then
  printf 'Could not determine the OpenShift apps domain.\n' >&2
  exit 2
fi
public_addr="kasm-e2e.${apps_domain}"
dns_ip=$(oc get svc dns-default -n openshift-dns -o jsonpath='{.spec.clusterIP}')

tls_key="$artifacts/tls.key"
tls_cert="$artifacts/tls.crt"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 \
  -subj "/CN=${public_addr}" -addext "subjectAltName=DNS:${public_addr}" \
  -keyout "$tls_key" -out "$tls_cert" >"$artifacts/openssl.log" 2>&1
record() {
  local name=$1
  local result=$2
  local detail=${3:-}
  printf '%s\t%s\t%s\n' "$name" "$result" "$detail" >>"$scenario_dir/checks.tsv"
  printf '[%s] %s: %s%s\n' "$(basename "$scenario_dir")" "$result" "$name" \
    "${detail:+ ($detail)}"
  if [[ "$result" == "FAIL" ]]; then
    failures=$((failures + 1))
  fi
}

check_pods() {
  local pods_json=$1
  local bad_scc bad_ready
  bad_scc=$(jq -r '
    .items[]
    | select(.metadata.annotations["openshift.io/scc"] != "restricted-v2")
    | "\(.metadata.name)=\(.metadata.annotations["openshift.io/scc"] // "missing")"
  ' "$pods_json")
  if [[ -z "$bad_scc" ]]; then
    record "all pods use restricted-v2 SCC" PASS
  else
    record "all pods use restricted-v2 SCC" FAIL "$bad_scc"
  fi

  bad_ready=$(jq -r '
    .items[]
    | select(
        (.status.phase == "Running" and
          ([.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length) == 0)
        or (.status.phase != "Running" and .status.phase != "Succeeded")
      )
    | "\(.metadata.name)=\(.status.phase)"
  ' "$pods_json")
  if [[ -z "$bad_ready" ]]; then
    record "all running pods Ready; job pods Succeeded" PASS
  else
    record "all running pods Ready; job pods Succeeded" FAIL "$bad_ready"
  fi
}

dump_scenario_diagnostics() {
  oc get all -n "$namespace" -o wide >"$scenario_dir/resources.txt" 2>&1 || true
  oc get events -n "$namespace" --sort-by=.lastTimestamp >"$scenario_dir/events.txt" 2>&1 || true
  while IFS= read -r pod; do
    [[ -n "$pod" ]] || continue
    oc logs -n "$namespace" "$pod" --all-containers --tail=2000 \
      >"$scenario_dir/${pod}.log" 2>&1 || true
    oc logs -n "$namespace" "$pod" --all-containers --previous --tail=2000 \
      >"$scenario_dir/${pod}.previous.log" 2>&1 || true
  done < <(oc get pods -n "$namespace" -l "app.kubernetes.io/instance=${release}" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)
}

run_scenario() {
  local values_file=$1
  local scenario start_failures route_name route_host http_code resolver configmap_name
  local db_initialize backup_enabled trusted_enabled trust_inject service_ca route_termination
  scenario=$(basename "$values_file" .yaml)
  scenario_dir="$artifacts/$scenario"
  mkdir -p "$scenario_dir"
  printf 'CHECK\tRESULT\tDETAIL\n' >"$scenario_dir/checks.tsv"
  start_failures=$failures

  build_helm_args "$values_file" "$public_addr" "$tls_cert"
  printf 'helm arguments: '; printf '%q ' "${helm_args[@]}"; printf '\n'
  if [[ -n "$scenario_tls_secret" ]]; then
    oc create secret tls "$scenario_tls_secret" --cert="$tls_cert" --key="$tls_key" -n "$namespace" \
      --dry-run=client -o yaml | oc apply -f - >"$scenario_dir/tls-secret.log"
  fi

  db_initialize=$(value '.dbManagement.initialize // true' "$values_file")
  backup_enabled=$(value '.dbManagement.backupCron.enabled // false' "$values_file")
  trusted_enabled=$(value '.trustedCaBundle.enabled // false' "$values_file")
  trust_inject=$(value '.trustedCaBundle.openshiftInject // false' "$values_file")
  service_ca=$(value '.serviceCa.enabled // false' "$values_file")
  route_termination=$(value '.route.tls.termination // "edge"' "$values_file")

  if helm upgrade --install "$release" "$chart_dir" -n "$namespace" --timeout 20m \
    "${helm_args[@]}" \
    >"$scenario_dir/helm.log" 2>&1; then
    record "Helm install" PASS
  else
    record "Helm install" FAIL "see helm.log"
    dump_scenario_diagnostics
    printf '%s\tFAIL\t%s\n' "$scenario" "$((failures - start_failures))" >>"$summary"
    return
  fi

  if [[ "$db_initialize" != "true" ]]; then
    record "database init job Completed" SKIP "dbManagement.initialize=false"
  elif oc wait -n "$namespace" --for=condition=Complete \
    "job/${release}-db-init" --timeout=10m >"$scenario_dir/db-init-wait.log" 2>&1; then
    record "database init job Completed" PASS
  else
    record "database init job Completed" FAIL "see db-init-wait.log"
  fi

  if [[ "$backup_enabled" != "true" ]]; then
    record "database backup job Completed" SKIP "dbManagement.backupCron.enabled=false"
  elif oc create job -n "$namespace" "${release}-backup-e2e" \
    --from="cronjob/${release}-db-backup" >"$scenario_dir/backup-create.log" 2>&1 && \
    oc wait -n "$namespace" --for=condition=Complete "job/${release}-backup-e2e" \
      --timeout=10m >"$scenario_dir/backup-wait.log" 2>&1; then
    record "database backup job Completed" PASS
  else
    record "database backup job Completed" FAIL "see backup-create.log and backup-wait.log"
  fi

  if oc rollout status -n "$namespace" deployment --all --timeout=15m \
    >"$scenario_dir/deployment-rollout.log" 2>&1 && \
    oc rollout status -n "$namespace" statefulset --all --timeout=15m \
      >"$scenario_dir/statefulset-rollout.log" 2>&1; then
    record "workload rollouts complete" PASS
  else
    record "workload rollouts complete" FAIL "see rollout logs"
  fi

  oc get pods -n "$namespace" -l "app.kubernetes.io/instance=${release}" -o json \
    >"$scenario_dir/pods.json"
  check_pods "$scenario_dir/pods.json"

  route_name=$(oc get route -n "$namespace" -l "app.kubernetes.io/instance=${release}" \
    -o jsonpath='{.items[0].metadata.name}')
  if [[ -n "$route_name" ]] && [[ $(oc get route "$route_name" -n "$namespace" \
    -o jsonpath='{.status.ingress[0].conditions[?(@.type=="Admitted")].status}') == "True" ]]; then
    record "Route admitted" PASS "$route_name"
  else
    record "Route admitted" FAIL "${route_name:-route not found}"
  fi

  route_host=$(oc get route "$route_name" -n "$namespace" -o jsonpath='{.spec.host}' 2>/dev/null || true)
  http_code=$(curl --silent --show-error --insecure --output "$scenario_dir/login.html" \
    --write-out '%{http_code}' "https://${route_host}/" 2>"$scenario_dir/curl.err" || true)
  if [[ "$http_code" == "200" ]] && grep -qi 'kasm' "$scenario_dir/login.html"; then
    record "${route_termination} Route HTTPS login page returns 200" PASS
  else
    record "${route_termination} Route HTTPS login page returns 200" FAIL "HTTP ${http_code:-none}"
  fi

  resolver=$(oc get configmap -n "$namespace" -l \
    "app.kubernetes.io/instance=${release},app.kubernetes.io/component=proxy-settings" \
    -o jsonpath='{.items[0].data.resolver\.conf}' | sed -n 's/^resolver \([^ ]*\).*/\1/p')
  if [[ "$resolver" == "$dns_ip" ]]; then
    record "nginx resolver equals openshift-dns Service IP" PASS "$resolver"
  else
    record "nginx resolver equals openshift-dns Service IP" FAIL "got ${resolver:-empty}; want $dns_ip"
  fi

  if [[ "$trusted_enabled" != "true" ]]; then
    record "trust ConfigMap contains ca-bundle.crt" SKIP "trustedCaBundle.enabled=false"
  else
    if [[ "$trust_inject" == "true" ]]; then
      configmap_name=$(oc get configmap -n "$namespace" \
        -l "config.openshift.io/inject-trusted-cabundle=true,app.kubernetes.io/instance=${release}" \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
      elapsed=0
      while [[ -z "$configmap_name" || -z $(oc get configmap "$configmap_name" -n "$namespace" \
        -o jsonpath='{.data.ca-bundle\.crt}' 2>/dev/null) ]]; do
        if (( elapsed >= trust_wait_seconds )); then break; fi
        sleep 2
        elapsed=$((elapsed + 2))
        configmap_name=$(oc get configmap -n "$namespace" \
          -l "config.openshift.io/inject-trusted-cabundle=true,app.kubernetes.io/instance=${release}" \
          -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
      done
    else
      configmap_name=$(oc get configmap -n "$namespace" -l \
        "app.kubernetes.io/instance=${release},app.kubernetes.io/component=ca-bundle-cert" \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
    fi
    if [[ -n "$configmap_name" ]] && [[ -n $(oc get configmap "$configmap_name" -n "$namespace" \
      -o jsonpath='{.data.ca-bundle\.crt}' 2>/dev/null) ]]; then
      record "trust ConfigMap contains ca-bundle.crt" PASS "$configmap_name"
    else
      record "trust ConfigMap contains ca-bundle.crt" FAIL "${configmap_name:-ConfigMap not found}"
    fi
  fi

  if [[ "$service_ca" == "true" ]]; then
    service_ca_errors=$(oc get service -n "$namespace" -l \
      "app.kubernetes.io/instance=${release},app.kubernetes.io/component=proxy" -o json | jq -r \
      '.items[] | [.metadata.name, .metadata.annotations["service.beta.openshift.io/serving-cert-secret-name"]] | @tsv' |
      while IFS=$'\t' read -r service_name secret_name; do
        if [[ -z "$secret_name" ]]; then
          printf '%s: annotation missing\n' "$service_name"
        elif [[ -z $(oc get secret "$secret_name" -n "$namespace" -o jsonpath='{.data.tls\.crt}' 2>/dev/null) ]]; then
          printf '%s: Secret %s missing tls.crt\n' "$service_name" "$secret_name"
        fi
      done)
    if [[ -z "$service_ca_errors" ]]; then
      record "proxy Services have service-ca certificate Secrets" PASS
    else
      record "proxy Services have service-ca certificate Secrets" FAIL "$service_ca_errors"
    fi
  fi

  if (( ws_hold_seconds > 0 )); then
    # This generic probe cannot authenticate or create a Kasm session. It validates a 101 only when
    # the configured endpoint accepts an unauthenticated upgrade; otherwise the artifact preserves
    # the response so a cluster-specific authenticated endpoint can be supplied in a future harness.
    if timeout "${ws_hold_seconds}s" curl --silent --show-error --insecure --include --no-buffer \
      -H 'Connection: Upgrade' -H 'Upgrade: websocket' \
      "https://${route_host}/desktop/e2e/vnc/websockify" \
      >"$scenario_dir/websocket-probe.txt" 2>&1; then
      record "optional WebSocket hold probe" FAIL "connection ended before ${ws_hold_seconds}s"
    elif grep -q ' 101 ' "$scenario_dir/websocket-probe.txt"; then
      record "optional WebSocket hold probe" PASS "held ${ws_hold_seconds}s"
    else
      record "optional WebSocket hold probe" FAIL "no authenticated 101 upgrade; see websocket-probe.txt"
    fi
  else
    record "optional WebSocket hold probe" SKIP "E2E_WS_HOLD_SECONDS=0"
  fi

  if (( failures > start_failures )); then
    dump_scenario_diagnostics
    printf '%s\tFAIL\t%s\n' "$scenario" "$((failures - start_failures))" >>"$summary"
  else
    printf '%s\tPASS\t0\n' "$scenario" >>"$summary"
  fi

  helm uninstall "$release" -n "$namespace" >"$scenario_dir/helm-uninstall.log" 2>&1 || true
  oc delete pvc -n "$namespace" -l "app.kubernetes.io/instance=${release}" --wait=true \
    >"$scenario_dir/pvc-delete.log" 2>&1 || true
  oc delete job "${release}-backup-e2e" -n "$namespace" --ignore-not-found \
    >"$scenario_dir/backup-delete.log" 2>&1 || true
}

for scenario_values in "${scenarios[@]}"; do
  run_scenario "$scenario_values"
done

column -t -s $'\t' "$summary"
if (( failures > 0 )); then
  printf '%s check(s) failed; artifacts: %s\n' "$failures" "$artifacts" >&2
  exit 1
fi
printf 'All OpenShift e2e checks passed; artifacts: %s\n' "$artifacts"
