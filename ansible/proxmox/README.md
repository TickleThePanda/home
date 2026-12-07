# proxmox

Config for `proxmox-01` (`192.168.1.3`), the home hypervisor — Proxmox VE 9
on Debian 13 — and the k3s VMs on it. The source of truth from here on;
anything not covered is unmanaged.

Applied by the `proxmox` job in `.github/workflows/deploy-infra.yaml` on every push
touching `ansible/proxmox/**`. Two access paths in the one play:

- **SSH as `root`** (through the same cloudflared tunnel as `node`/`router`,
  CI key `NODE_SSH_KEY`, already in `/etc/pve/priv/authorized_keys`) — the
  apt repos and the Debian 13 template build (`qm`; the API has no call to
  import a downloaded qcow2 as a VM disk).
- **Proxmox API** (`192.168.1.3:8006`, `delegate_to: localhost`) — the three
  k3s VMs, via `community.proxmox`. Auth is a `root@pam` API token
  (`PROXMOX_API_TOKEN_ID` / `PROXMOX_API_TOKEN_SECRET` in the `prod`
  environment).

## What it manages

| Area | File |
|---|---|
| apt repos — enterprise off, no-subscription on (PVE + Ceph) | `tasks/apt-repos.yml` |
| `/etc/network/interfaces` + the e1000e I219-V offload/EEE workaround | `tasks/host-network.yml`, `templates/interfaces.j2` |
| `nic-watchdog` — recovers `eno1` from an e1000e TX hang, reboots as a last resort | `tasks/nic-watchdog.yml` |
| watchdog-mux on the chipset watchdog (`iTCO_wdt`) instead of `softdog` | `tasks/host-watchdog.yml` |
| Debian 13 `genericcloud` template (VMID 9000) | `tasks/vm-template.yml` |
| the three k3s VMs -- `k3s-vm-control-01` (server) / `-worker-01` / `-worker-02` (agents) | `tasks/vm-provision.yml` |

VM sizing, IPs and VMIDs are in `vars/main.yml` (`k3s_vms`). k3s *on* the VMs
is `ansible/k3s/`'s job, not this one.

`tasks/host-network.yml` only *lands* `/etc/network/interfaces` and pushes the
NIC offload settings to the live device (safe). It never runs `ifreload` — a
bad reload strands the headless host with no remote recovery. Change
addressing or the bridge in `vars/main.yml`, then apply by hand with
`ifreload -a` from a LAN or console session. After the first `host-watchdog`
apply, check `wdctl` from the LAN — Identity must not read `Software
Watchdog`.

Not managed: the subscription key / nag, LXC containers, non-k3s VMs and all
VM/CT storage, the cluster config and `/etc/pve`, `authorized_keys`, and
**VM deletion** — never automated (same principle as `ansible/node/` never owning the
partition table).

## Idempotence

- The template build is skipped once VMID 9000 exists. Rebuild = delete it by
  hand first.
- A VM is cloned + configured only if its VMID does not exist yet.
  `proxmox_kvm`'s update mode does not diff — it always reports changed — so
  reshaping an existing VM's cores / RAM / IP means deleting it and re-running.
  The VMs are disposable by design.
- Startup order and CPU type (`proxmox_vm_cpu`) are reconciled on existing
  VMs. A CPU type change applies at the VM's next stop/start, not a guest
  reboot. `scripts/restart-k3s-vms.sh` does a rolling stop/start of every
  VM under kured's lock.
- Disk resize and power state do diff, so the drift `--check` gate stays
  green in steady state.

## Prerequisites (not in this repo)

- Zero Trust: `192.168.1.3:22` **and** `:8006` on the CI service-token
  network policy.
- `pveum user token add root@pam ci --privsep 0` → set `PROXMOX_API_TOKEN_ID`
  to the token name (`ci`, not `root@pam!ci`) and `PROXMOX_API_TOKEN_SECRET`
  to the printed value. Full-admin token; treat like `NODE_SSH_KEY`.
- Confirm `vars/main.yml`'s `proxmox_vm_storage` / `proxmox_snippet_storage`
  / `proxmox_vm_bridge` / `proxmox_node_name` against `pvesm status`,
  `/etc/network/interfaces` and `pvesh get /nodes`; enable the "Snippets"
  content type on the snippet storage.

## Running it by hand

```sh
cd ansible
ansible-galaxy collection install -r requirements.yml
pip install 'proxmoxer>=2.3.0' requests            # into the ansible venv
export PROXMOX_API_TOKEN_ID=ci
export PROXMOX_API_TOKEN_SECRET=...
ansible-playbook proxmox/proxmox.yml --syntax-check
ansible-playbook proxmox/proxmox.yml --diff --private-key ../deploy_key
ansible-playbook proxmox/proxmox.yml --check --diff --private-key ../deploy_key   # changed=0
```

Everything sensitive goes through the environment, not `-e`: an
`-e key=value` string is split on whitespace and would mangle the SSH key.
Use `--tags apt` / `--tags vm` (`--tags template` / `--tags provision`) to
scope a run.

## Notes

- `known_hosts` pins the host's ed25519 key. After a reinstall regenerates
  it, refresh with `ssh-keyscan -t ed25519 192.168.1.3` and verify the
  fingerprint from the console.
- `vars/main.yml` holds `proxmox_apt_suite` (`trixie`); bump it on a major
  PVE / Debian upgrade.
- `pve-auto-upgrade.timer` runs `apt full-upgrade` every Sunday at 01:30
  (`tasks/auto-upgrade.yml`). It never reboots; it writes
  `/run/reboot-required`, and the `proxmox-reboot` CronJob reboots the host
  at 03:00. That job authenticates as the `kured@pve!reboot` API token,
  which only has `Sys.PowerMgmt` and `Sys.Audit` on this node. Create the
  token by hand: see `k8s/infrastructure/controllers/kured/README.md`. Majors stay manual,
  because `proxmox_apt_suite` pins the suite.
