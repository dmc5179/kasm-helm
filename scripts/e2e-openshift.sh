#!/usr/bin/env bash
set -euo pipefail

namespace=${E2E_NAMESPACE:-kasm-e2e}
release=${E2E_RELEASE:-kasm-e2e}
artifacts=${OCP_ARTIFACT_DIR:-artifacts/e2e-openshift}
apps_domain=${OCP_APPS_DOMAIN:-}
ws_hold_seconds=${E2E_WS_HOLD_SECONDS:-0}
keep_namespace=${KEEP_NAMESPACE:-0}
chart_dir=${CHART_DIR:-charts/kasm-helm}
failures=0
project_created=0
scenario_dir=""

scenarios=(
  tests/values/openshift-full.yaml
  tests/values/openshift-trust.yaml
  tests/values/openshift-networkpolicy.yaml
)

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

for command in oc helm curl jq openssl column; do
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
oc create secret tls kasm-e2e-tls --cert="$tls_cert" --key="$tls_key" -n "$namespace" \
  >"$artifacts/tls-secret.log"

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
  scenario=$(basename "$values_file" .yaml)
  scenario_dir="$artifacts/$scenario"
  mkdir -p "$scenario_dir"
  printf 'CHECK\tRESULT\tDETAIL\n' >"$scenario_dir/checks.tsv"
  start_failures=$failures

  if helm upgrade --install "$release" "$chart_dir" -n "$namespace" --timeout 20m \
    -f "$values_file" \
    --set-string publicAddr="$public_addr" \
    --set-string certificate.secretName=kasm-e2e-tls \
    --set ingress.enabled=false \
    --set route.enabled=true \
    --set-string route.backendProtocol=http \
    --set-string route.tls.termination=edge \
    --set-string route.tls.destinationCACertificate= \
    --set dbManagement.initialize=true \
    --set dbManagement.backupCron.enabled=true \
    --set trustedCaBundle.enabled=true \
    --set-string trustedCaBundle.configMapName=kasm-e2e-trust \
    --set-file 'trustedCaBundle.caCerts.ca-bundle\.crt'="$tls_cert" \
    >"$scenario_dir/helm.log" 2>&1; then
    record "Helm install" PASS
  else
    record "Helm install" FAIL "see helm.log"
    dump_scenario_diagnostics
    printf '%s\tFAIL\t%s\n' "$scenario" "$((failures - start_failures))" >>"$summary"
    return
  fi

  if oc wait -n "$namespace" --for=condition=Complete \
    "job/${release}-db-init" --timeout=10m >"$scenario_dir/db-init-wait.log" 2>&1; then
    record "database init job Completed" PASS
  else
    record "database init job Completed" FAIL "see db-init-wait.log"
  fi

  if oc create job -n "$namespace" "${release}-backup-e2e" \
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
    record "Route HTTPS login page returns 200" PASS
  else
    record "Route HTTPS login page returns 200" FAIL "HTTP ${http_code:-none}"
  fi

  resolver=$(oc get configmap -n "$namespace" -l \
    "app.kubernetes.io/instance=${release},app.kubernetes.io/component=proxy-settings" \
    -o jsonpath='{.items[0].data.resolver\.conf}' | sed -n 's/^resolver \([^ ]*\).*/\1/p')
  if [[ "$resolver" == "$dns_ip" ]]; then
    record "nginx resolver equals openshift-dns Service IP" PASS "$resolver"
  else
    record "nginx resolver equals openshift-dns Service IP" FAIL "got ${resolver:-empty}; want $dns_ip"
  fi

  configmap_name=$(oc get configmap -n "$namespace" -l \
    "app.kubernetes.io/instance=${release},app.kubernetes.io/component=ca-bundle-cert" \
    -o jsonpath='{.items[0].metadata.name}')
  if [[ -n "$configmap_name" ]] && [[ -n $(oc get configmap "$configmap_name" -n "$namespace" \
    -o jsonpath='{.data.ca-bundle\.crt}') ]]; then
    record "trust ConfigMap contains ca-bundle.crt" PASS "$configmap_name"
  else
    record "trust ConfigMap contains ca-bundle.crt" FAIL "${configmap_name:-ConfigMap not found}"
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
