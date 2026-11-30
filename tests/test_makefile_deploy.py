"""Tests for Makefile OpenShell and Agent Sandbox deployment logic."""

import importlib.util
import os
import re
import subprocess

import pytest

REPO_ROOT = os.path.join(os.path.dirname(__file__), "..")
MAKEFILE_PATH = os.path.join(REPO_ROOT, "Makefile")
E2E_SCRIPT_PATH = os.path.join(REPO_ROOT, "scripts", "e2e_kind_deploy.py")
E2E_WORKFLOW_PATH = os.path.join(REPO_ROOT, ".github", "workflows", "e2e-kind.yml")


def _load_e2e_script():
    spec = importlib.util.spec_from_file_location("e2e_kind_deploy", E2E_SCRIPT_PATH)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def test_makefile_agent_sandbox_version_default():
    """Ensure default Agent Sandbox and OpenShell versions meet supported minimums."""
    with open(MAKEFILE_PATH, "r", encoding="utf-8") as f:
        content = f.read()

    as_match = re.search(r"^AGENT_SANDBOX_VERSION\s*\?=\s*(v[0-9]+\.[0-9]+\.[0-9]+)", content, re.MULTILINE)
    assert as_match, "AGENT_SANDBOX_VERSION not found in Makefile"
    assert as_match.group(1) == "v1.0.8"

    os_match = re.search(r"^OPENSHELL_VERSION\s*\?=\s*([0-9]+\.[0-9]+\.[0-9]+)", content, re.MULTILINE)
    assert os_match, "OPENSHELL_VERSION not found in Makefile"
    assert os_match.group(1) == "0.1.10"


def test_makefile_installs_only_pinned_agent_sandbox_manifest():
    """Every deploy reconciles Agent Sandbox to the pinned release first."""
    with open(MAKEFILE_PATH, "r", encoding="utf-8") as f:
        content = f.read()

    assert "sandbox.yaml" in content
    assert "manifest.yaml" not in content
    assert "AGENT_SANDBOX_VERSION    ?= v1.0.8" in content
    assert "Agent Sandbox v1alpha1 storage must be migrated" in content
    assert "Follow the upstream v1alpha1 → v1beta1 migration guide" in content
    assert content.index('kubectl apply -f "$$MANIFEST_URL"') < content.index('if ! helm status openshell')
    assert "rollout status deployment/agent-sandbox-controller --timeout=5m" in content


def test_openshell_upgrade_recreates_statefulset_for_immutable_service_name():
    """Recreate the gateway StatefulSet only when chart serviceName changes."""
    with open(MAKEFILE_PATH, "r", encoding="utf-8") as f:
        content = f.read()

    assert "helm template openshell" in content
    assert "CURRENT_SERVICE_NAME" in content
    assert "DESIRED_SERVICE_NAME" in content
    assert "PVC retention policy is Delete" in content
    assert "--cascade=foreground --wait=true" in content


def test_makefile_kind_destroy_alias_and_e2e_target():
    """The lifecycle smoke test has a stable destroy alias and Make target."""
    with open(MAKEFILE_PATH, "r", encoding="utf-8") as f:
        content = f.read()

    assert "kind-destroy: kind-delete" in content
    assert "test-e2e-kind:" in content
    assert "scripts/e2e_kind_deploy.py" in content
    assert "--cluster-name $(KIND_CLUSTER)" in content
    assert "--namespace $(NAMESPACE)" in content


def test_kind_deploy_uses_isolated_cluster_kubeconfig():
    """KinD deployment must not inherit a different active kubectl context."""
    with open(MAKEFILE_PATH, "r", encoding="utf-8") as f:
        content = f.read()

    assert 'kind export kubeconfig --name "$(KIND_CLUSTER)" --kubeconfig' in content
    assert 'test "$$CONTEXT" = "kind-$(KIND_CLUSTER)"' in content
    assert 'KUBECONFIG="$$KUBECONFIG_FILE" $(MAKE)' in content
    assert "_kind-deploy-cluster-resolved" in content


def test_kind_e2e_workflow_sets_namespace():
    """The KinD workflow must provide the namespace used by the E2E script."""
    with open(E2E_WORKFLOW_PATH, "r", encoding="utf-8") as f:
        content = f.read()

    job = re.search(r"(?ms)^  kind-lifecycle:\n(.*?)(?=^  [\w-]+:|\Z)", content)
    assert job, "KinD E2E job not found in workflow"
    job_env = re.search(r"(?m)^    env:\n((?:^      .*\n)+)", job.group(1))
    assert job_env, "KinD E2E job-level environment not found"
    assert re.search(r"(?m)^      NAMESPACE: swarmer$", job_env.group(1))


def test_e2e_existing_cluster_is_not_destroyed(monkeypatch, capsys):
    """A pre-existing cluster must not be treated as test-owned cleanup."""
    e2e = _load_e2e_script()
    commands = []
    monkeypatch.setattr(e2e, "require_commands", lambda commands: None)
    monkeypatch.setattr(e2e, "assert_port_available", lambda port: None)
    monkeypatch.setattr(e2e, "cluster_exists", lambda cluster: True)
    monkeypatch.setattr(e2e, "run", lambda command, timeout: commands.append(command))
    monkeypatch.setattr(e2e.sys, "argv", ["e2e_kind_deploy.py"])

    assert e2e.main() == 1
    assert not any("kind-destroy" in command for command in commands)
    assert "already exists" in capsys.readouterr().out


def test_e2e_uses_namespace_for_deploy_and_rollout(monkeypatch):
    """The configured namespace must be passed to Make and kubectl."""
    e2e = _load_e2e_script()
    commands = []
    cluster_checks = iter([False, False])

    def fake_run(command, timeout, env=None):
        commands.append(command)
        if "kind-deploy" in command:
            return subprocess.CompletedProcess(command, 0, "", "")
        if command[:2] == ["kubectl", "rollout"]:
            return subprocess.CompletedProcess(command, 1, "", "rollout failed")
        return subprocess.CompletedProcess(command, 0, "", "")

    monkeypatch.setattr(e2e, "require_commands", lambda commands: None)
    monkeypatch.setattr(e2e, "assert_port_available", lambda port: None)
    monkeypatch.setattr(e2e, "cluster_exists", lambda cluster: next(cluster_checks))
    monkeypatch.setattr(e2e, "run", fake_run)
    monkeypatch.setattr(e2e.sys, "argv", ["e2e_kind_deploy.py", "--namespace", "custom-ns"])

    assert e2e.main() == 1
    assert ["KIND_CLUSTER=swarmer", "NAMESPACE=custom-ns"] == commands[0][1:3]
    rollout = next(command for command in commands if command[:2] == ["kubectl", "rollout"])
    assert rollout[rollout.index("-n") + 1] == "custom-ns"
    assert rollout[rollout.index("--context") + 1] == "kind-swarmer"
    assert any(command[:3] == ["kind", "export", "kubeconfig"] for command in commands)
    assert any("kind-destroy" in command for command in commands)


def test_e2e_uses_validated_published_image_digest(monkeypatch):
    """A release E2E deploys the immutable digest passed by the publisher."""
    e2e = _load_e2e_script()
    image_ref = "quay.io/example/swarmer@sha256:" + "a" * 64
    assert e2e.validate_image_ref(image_ref) == image_ref
    with pytest.raises(ValueError):
        e2e.validate_image_ref("quay.io/example/swarmer:latest")

    commands = []
    cluster_checks = iter([False, False])

    def fake_run(command, timeout, env=None):
        commands.append(command)
        if "kind-deploy" in command:
            return subprocess.CompletedProcess(command, 0, "", "")
        if command[:2] == ["kubectl", "rollout"]:
            return subprocess.CompletedProcess(command, 1, "", "rollout failed")
        return subprocess.CompletedProcess(command, 0, "", "")

    monkeypatch.setattr(e2e, "require_commands", lambda commands: None)
    monkeypatch.setattr(e2e, "assert_port_available", lambda port: None)
    monkeypatch.setattr(e2e, "cluster_exists", lambda cluster: next(cluster_checks))
    monkeypatch.setattr(e2e, "run", fake_run)
    monkeypatch.setattr(e2e.sys, "argv", ["e2e_kind_deploy.py", "--image-ref", image_ref])

    assert e2e.main() == 1
    assert f"KIND_IMAGE_REF={image_ref}" in commands[0]


def test_makefile_openshift_scc_includes_agent_sandbox_and_openshell():
    """Verify OpenShift SCC grants include agent-sandbox-controller, openshell, and openshell-sandbox."""
    with open(MAKEFILE_PATH, "r", encoding="utf-8") as f:
        content = f.read()

    assert "oc adm policy add-scc-to-user anyuid    -z agent-sandbox-controller -n agent-sandbox-system" in content
    assert "oc adm policy add-scc-to-user anyuid    -z openshell         -n $(OPENSHELL_NAMESPACE)" in content
    assert "oc adm policy add-scc-to-user anyuid    -z openshell-sandbox -n $(OPENSHELL_NAMESPACE)" in content
    assert "oc adm policy add-scc-to-user privileged -z openshell         -n $(OPENSHELL_NAMESPACE)" in content
    assert "oc adm policy add-scc-to-user privileged -z openshell-sandbox -n $(OPENSHELL_NAMESPACE)" in content


def test_agent_sandbox_manifest_is_versioned_v1_0_4():
    content = open(MAKEFILE_PATH, encoding="utf-8").read()
    assert "releases/download/$(AGENT_SANDBOX_VERSION)/sandbox.yaml" in content
    assert "releases/download/$(AGENT_SANDBOX_VERSION)/manifest.yaml" not in content
