#!/usr/bin/env bash
# gcp-tofu-to-inventory.sh — write both GCP regions' gitignored
# config/ansible/global/envs/gcp_<slot>/inventory.ini from
# `tofu output -json` in config/terraform/gcp, the GCP counterpart of
# scripts/tofu-to-inventory.sh (AWS). Run it after every `tofu apply` that
# creates or recreates nodes.
#
# Per slot (derived from the node keys, e.g. "region-a-0" -> region-a — the
# generic slot name from Terraform's var.regions, not the real GCP region;
# hyphenated there since GCP resource names reject underscores, so it's
# translated to the underscored gcp_<slot> directory name below):
#   - seeds inventory.ini from the tracked inventory.ini.example if missing
#   - rewrites each node line's ansible_host=, node_ip= and the
#     ProxyCommand's --zone=/--project= in place; comments untouched
#   - fills gcp_project_id= from tofu, and ansible_user= (only while it is
#     still CHANGEME) from your OS Login profile
#   - fails if the inventory's node lines and Terraform's nodes disagree,
#     or if any CHANGEME is left
# Then, for every node: removes its known_hosts entry (GCE reuses instance
# names with new host keys, and a recreated node often gets the same
# internal IP, so there is no reliable "did it change" signal) and closes
# any ControlMaster still open to it (ansible.cfg/~/.ssh/config keep one
# for 4h, which would point at the old instance).
#
# Usage:
#   tofu -chdir=config/terraform/gcp apply
#   scripts/gcp-tofu-to-inventory.sh
#
# Needs: tofu, python3, ssh-keygen; gcloud only when seeding ansible_user.
# Test overrides (see scripts/tests/gcp-tofu-to-inventory.test.sh):
#   GCP_TOFU_OUTPUTS_JSON  file with `tofu output -json` content (skips tofu)
#   GCP_ENVS_DIR           instead of config/ansible/global/envs
#   GCP_KNOWN_HOSTS        instead of ~/.ssh/known_hosts
#   GCP_ANSIBLE_USER       instead of asking gcloud for the OS Login user
#   GCP_SKIP_SSH_EXIT=1    don't touch ControlMaster sockets
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export REPO_ROOT

exec python3 -I - <<'PYEOF'
import json, os, re, subprocess, sys

repo_root = os.environ["REPO_ROOT"]
envs_dir = os.environ.get("GCP_ENVS_DIR") or os.path.join(repo_root, "config/ansible/global/envs")
known_hosts = os.path.expanduser(os.environ.get("GCP_KNOWN_HOSTS") or "~/.ssh/known_hosts")


def die(msg):
    print(f"[gcp-tofu-to-inventory] ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


def log(msg):
    print(f"[gcp-tofu-to-inventory] {msg}")


if os.environ.get("GCP_TOFU_OUTPUTS_JSON"):
    with open(os.environ["GCP_TOFU_OUTPUTS_JSON"]) as f:
        raw = json.load(f)
else:
    tf_dir = os.path.join(repo_root, "config/terraform/gcp")
    res = subprocess.run(["tofu", f"-chdir={tf_dir}", "output", "-json"], capture_output=True, text=True)
    if res.returncode != 0:
        die(f"tofu output failed:\n{res.stderr}")
    raw = json.loads(res.stdout)

outputs = {k: v["value"] for k, v in raw.items()}
needed = ["node_internal_ips", "node_zones", "node_names", "project_id"]
missing = [k for k in needed if k not in outputs]
if missing:
    die(f"missing tofu outputs: {', '.join(missing)} (has `tofu apply` run?)")

ips, zones, names = outputs["node_internal_ips"], outputs["node_zones"], outputs["node_names"]
project = outputs["project_id"]
if not ips:
    die("tofu reports no nodes")

# slot -> {instance name: (ip, zone)}
slots = {}
for key, ip in ips.items():
    slot = key.rsplit("-", 1)[0]
    slots.setdefault(slot, {})[names[key]] = (ip, zones[key])

ansible_user = os.environ.get("GCP_ANSIBLE_USER")


def get_ansible_user():
    global ansible_user
    if not ansible_user:
        res = subprocess.run(
            ["gcloud", "compute", "os-login", "describe-profile",
             "--format=value(posixAccounts[0].username)"],
            capture_output=True, text=True)
        ansible_user = res.stdout.strip()
        if res.returncode != 0 or not ansible_user:
            die(f"could not read OS Login username from gcloud:\n{res.stderr}")
    return ansible_user


HOST_LINE = re.compile(r"^(platform-\S+)\s+ansible_host=", re.MULTILINE)
all_hosts = []  # (instance name, ansible_user)

for slot, nodes in sorted(slots.items()):
    env_dir = os.path.join(envs_dir, f"gcp_{slot.replace('-', '_')}")
    real = os.path.join(env_dir, "inventory.ini")
    example = os.path.join(env_dir, "inventory.ini.example")
    if not os.path.isdir(env_dir):
        die(f"no Ansible env for slot {slot}: {env_dir}")

    seeded = not os.path.exists(real)
    with open(example if seeded else real) as f:
        text = f.read()

    # Only node lines in [control_plane]: [control_plane_seed] lists a bare name.
    inv_hosts = set(HOST_LINE.findall(text))
    if inv_hosts != set(nodes):
        die(f"{os.path.relpath(real, repo_root)}: node lines {sorted(inv_hosts)} "
            f"don't match Terraform's {sorted(nodes)}; fix the inventory (or its .example) by hand")

    def node_line(m):
        line = m.group(0)
        name = line.split()[0]
        ip, zone = nodes[name]
        line = re.sub(r"\bansible_host=\S+", f"ansible_host={name}", line)
        line = re.sub(r"\bnode_ip=\S+", f"node_ip={ip}", line)
        line = re.sub(r"--zone=[^\s\"']+", f"--zone={zone}", line)
        line = re.sub(r"--project=[^\s\"']+", f"--project={project}", line)
        return line

    text = re.sub(r"^platform-\S+\s+ansible_host=.*$", node_line, text, flags=re.MULTILINE)
    text = re.sub(r"^gcp_project_id=\S+", f"gcp_project_id={project}", text, flags=re.MULTILINE)
    if re.search(r"^ansible_user=CHANGEME\b", text, re.MULTILINE):
        text = re.sub(r"^ansible_user=CHANGEME\b", f"ansible_user={get_ansible_user()}", text, flags=re.MULTILINE)

    m = re.search(r"^ansible_user=(\S+)", text, re.MULTILINE)
    if not m:
        die(f"{os.path.relpath(real, repo_root)}: no ansible_user= line")
    user = m.group(1)

    leftover = [l for l in text.splitlines() if "CHANGEME" in l and not l.lstrip().startswith("#")]
    if leftover:
        die(f"{os.path.relpath(real, repo_root)}: CHANGEME left after rendering:\n" + "\n".join(leftover))

    tmp = real + ".tmp"
    with open(tmp, "w") as f:
        f.write(text)
    os.replace(tmp, real)
    log(f"{'seeded' if seeded else 'updated'} {os.path.relpath(real, repo_root)}: "
        + ", ".join(f"{n}={nodes[n][0]}" for n in sorted(nodes)))
    all_hosts += [(n, user) for n in sorted(nodes)]

for name, user in all_hosts:
    if os.path.exists(known_hosts):
        subprocess.run(["ssh-keygen", "-R", name, "-f", known_hosts], capture_output=True)
    if os.environ.get("GCP_SKIP_SSH_EXIT") != "1":
        try:
            subprocess.run(["ssh", "-O", "exit", "-l", user, "-o", "BatchMode=yes", name],
                           capture_output=True, timeout=15)
        except subprocess.TimeoutExpired:
            log(f"warning: `ssh -O exit` to {name} timed out; check for a stale /tmp/ssh-cm-* socket")
log(f"cleared known_hosts entries and ControlMaster sockets for {len(all_hosts)} nodes")
PYEOF
