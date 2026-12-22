from __future__ import annotations

import json

import pytest

from .conftest import helm_install
from .helpers import (
    assert_login_page,
    curl_from_pod,
    get_first_pod_by_selector,
    install_and_wait_with_retry,
    kubectl,
)

SIMULATED_UID = 1000870000
SIMULATED_FS_GROUP = 1000870000


@pytest.mark.e2e
def test_openshift_style_arbitrary_uid_pods_ready_and_login(installer) -> None:
    """Run the broad OpenShift-path scenario on kind with restricted-v2-style IDs."""
    e2e_config = installer["config"]
    namespace = installer["namespace"]

    install_and_wait_with_retry(
        helm_install_fn=helm_install,
        e2e_config=e2e_config,
        namespace=namespace,
        values_file="/e2e-values/e2e-openshift-uid.yaml",
    )

    pods_result = kubectl(
        [
            "get",
            "pods",
            "-l",
            f"app.kubernetes.io/instance={e2e_config.release_name}",
            "-o",
            "json",
        ],
        namespace=namespace,
    )
    pods = json.loads(pods_result.stdout).get("items", [])
    assert pods, "No release pods found"

    failures: list[str] = []
    for pod in pods:
        name = pod["metadata"]["name"]
        pod_security = pod["spec"].get("securityContext", {})
        if pod_security.get("runAsUser") != SIMULATED_UID:
            failures.append(f"{name}: pod runAsUser={pod_security.get('runAsUser')!r}")
        if pod_security.get("runAsGroup") != 0:
            failures.append(f"{name}: pod runAsGroup={pod_security.get('runAsGroup')!r}")
        if pod_security.get("fsGroup") != SIMULATED_FS_GROUP:
            failures.append(f"{name}: pod fsGroup={pod_security.get('fsGroup')!r}")

        for container in pod["spec"].get("initContainers", []) + pod["spec"].get("containers", []):
            security = container.get("securityContext", {})
            if security.get("runAsUser") != SIMULATED_UID:
                failures.append(
                    f"{name}/{container['name']}: runAsUser={security.get('runAsUser')!r}"
                )
            if security.get("runAsGroup") != 0:
                failures.append(
                    f"{name}/{container['name']}: runAsGroup={security.get('runAsGroup')!r}"
                )

        phase = pod.get("status", {}).get("phase")
        if phase == "Running":
            ready = next(
                (
                    condition.get("status") == "True"
                    for condition in pod.get("status", {}).get("conditions", [])
                    if condition.get("type") == "Ready"
                ),
                False,
            )
            if not ready:
                failures.append(f"{name}: Running but Ready is not True")
        elif phase != "Succeeded":
            failures.append(f"{name}: unexpected phase {phase!r}")

    assert not failures, "Arbitrary UID or readiness failures:\n" + "\n".join(failures)

    proxy_pod = get_first_pod_by_selector(namespace, "app.kubernetes.io/component=proxy")
    status_code, body = curl_from_pod(
        namespace, proxy_pod, "https://localhost:8443/", insecure=True
    )
    assert status_code == 200
    assert_login_page(body)
