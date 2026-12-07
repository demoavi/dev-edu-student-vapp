# dev-edu-student-vapp

Ansible playbooks that configure the Avi controllers of the student-avi-edu vApp, run from the
`ubuntu-bootstrap` VM. The VM clones this repo at boot (its bootstrap script, see the
vApp-student-edu CR in epc-vapp) and calls `run.sh`; to change the automation, push here and re-run
`run.sh` on the VM - no new VM needed.

## Layout

| Path | Purpose |
|---|---|
| `run.sh` | per site: waits until the controller's API answers, then runs the playbooks against it |
| `ansible/ansible.cfg` | Ansible settings (local inventory, no host key checking) |
| `ansible/*.yaml` | playbooks, run in the order given by the CR (default `base.yaml`) |

## Variables

They come from the CR, from the `ansible` block of the `ubuntu-bootstrap` VM. At first boot the
operator writes it to `/etc/avi-ansible/vars.json` (mode 0600, it holds passwords; run `run.sh` as root):

    ansible:
      repo: https://github.com/demoavi/dev-edu-student-vapp.git
      ref: main                    # optional
      playbooks: [docker.yaml, base.yaml, lsc-hosts.yaml, avi-lsc-cloud.yaml]   # optional, run in this order, relative to ansible/
      shared:                      # given to every site
        avi_username: admin
        avi_password: ...
        avi_old_password: ...
        lsc_private_key: |         # SSH private key (PEM) for the LSC cloud connector user
          -----BEGIN RSA PRIVATE KEY-----
          ...
      sites:                       # one per controller
        - name: dc1
          vm: dc1-avi-ctrl-1       # a VM of the same CR
          hosts: [dc1-ubuntu-01, dc1-ubuntu-02]   # optional: VMs of the same CR that belong to this site
          vars: {}                 # this site only, wins over shared and over the derived values
        - name: dc2
          vm: dc2-avi-ctrl-1
          hosts: [dc2-ubuntu-01, dc2-ubuntu-02]

For each site `run.sh` hands Ansible one extra-vars file: `shared`, overlaid by the site's `vars`,
plus `site`. The operator adds two values to every site, derived from the VM it points at, unless
the site's `vars` set them:

| Variable | Derived from |
|---|---|
| `controller` | the VM's `mgmt-ip` ovfProperty |
| `avi_version` | the first `x.y.z` in the VM's template name (`controller-32.1.3-9105.ova` -> `32.1.3`) |
| `lsc_hosts` | the site's `hosts`: a list of `{name, address}`; each address is the first address of the netplan interface that carries the default route in that VM's `userData` |

## What each playbook waits for

A playbook declares what it needs in a comment line: `# needs: controller`, `# needs: hosts` or
`# needs: controller hosts` (no line means `controller`). `run.sh` waits for the controller's API
and/or for SSH on the site's hosts only before the first playbook that needs it. So `docker.yaml`
(`needs: hosts`) starts as soon as the hosts answer, while the controller is still booting, then
`base.yaml` (`needs: controller`) waits for the controller, and `lsc-hosts.yaml` needs both. `avi-lsc-cloud.yaml` (`needs: controller`) is the Avi side and comes after it.

## Inventory for the hosts

`run.sh` turns each site's `hosts` into an inventory: group `selsc`, child group `selsc_<site>`, one
entry per VM with `ansible_host` set to its derived address. Ansible logs in as `ubuntu`
(`lsc_ssh_user` to change it) with `lsc_private_key`, which `run.sh` writes to a temporary 0600 file
whose path goes into the inventory. A playbook that targets the hosts uses `hosts: "selsc_{{ site }}"`;
before the first playbook that needs the hosts, `run.sh` waits for SSH (port 22) on the site's hosts.

Other variables used by `base.yaml`: `lsc_private_key` (the task that creates the cloud connector
user is skipped when it is empty) and the optional `lsc_user_name` (default `credsLsc`). The matching
public key is put on the Ubuntu VMs through the CR's per-VM `sshAuthorizedKeys`.

`base.yaml` also sets the controller's system configuration with one PATCH of just the fields it
knows (not a PUT of the whole object): `dns_servers` and `ntp_servers` (lists of IPv4 addresses;
default: the controller's own default gateway, `controller_gateway`, which the operator derives from
the controller VM's `default-gw` OVF property), `dns_search_domain` (default none) and `license_tier`
(one of `ENTERPRISE_WITH_CLOUD_SERVICES`, `ENTERPRISE`, `ENTERPRISE_18`, `ENTERPRISE_16`,
`ESSENTIALS`, `BASIC`). Without an explicit `license_tier`, the default tier is set to `ENTERPRISE`
unless both `jwt_token` and `account_id` are given (missing, empty or `<placeholder>` counts as not
given): then it is left alone, i.e. the controller's own default with Cloud Services. It also marks the welcome workflow complete. Put
overrides in the site's `vars` (or `shared`) in the CR.

Playbooks use plain names (`controller`, `avi_version`, `avi_username`, `avi_password`, ...). Values
keep their JSON types, so lists and dictionaries are fine.

## Running by hand

    sudo ./run.sh
    tail -f /var/log/avi-playbooks.log

Other knobs (environment): `AVI_PLAYBOOKS` (override the list), `AVI_READY_PATH` (API path that
answers 200 once a controller is up, default `/api/initial-data`), `READY_RETRIES`/`READY_DELAY`
(controllers, default 270 x 10 s, about 45 min - run.sh starts before the operator has created the controllers), `HOST_READY_RETRIES`/`HOST_READY_DELAY` (SSH on the site's hosts,
default 360 x 15 s, about 90 min - the operator builds a disk-sized template on first use, which
delays the hosts), `FORCE=1` (re-run what already succeeded), `VARS_FILE`, `LOG`, `STATE_DIR`.
A playbook that succeeded for a site leaves a marker in `/var/lib/avi-playbooks/` and is skipped
next time.

## Status

- `docker.yaml` installs Docker on the site's hosts (`docker.io` from Ubuntu; `docker_package` to change).
- `base.yaml` (derived from `dev-avi-edu`'s `sa.yaml`) sets the admin password, the system
  configuration (DNS/NTP servers, welcome workflow, license tier), creates the SSH cloud connector
  user (`credsLsc`) the Linux Server Cloud will use to reach the Ubuntu hosts, and sets the
  configuration backup passphrase (the admin password).
- `avi-lsc-cloud.yaml` creates the Linux server cloud on the controller from the
  site's hosts (`lsc_hosts`: name and address of each host listed under the site in the CR). Optional
  variables: `cloud_name` (`Default-Cloud`), `se_cpu` (1) and `se_memory_gb` (2) per host,
  `se_sys_disk_gb` (10), `se_log_disk_gb` (5), `lsc_user_name` (`credsLsc`). The playbook's success
  marker means changed cloud variables are only re-applied with `FORCE=1`.
- `lsc-hosts.yaml` runs per site against that site's hosts and runs the controller's
  `linux_host_install` script on each. The task is strict: an HTTP error or an answer that is not a
  script fails it and writes no marker (the marker `/var/lib/avi-linux-host-install.ok` guards a re-run). The private key is not copied to the
  hosts: the controller's cloud connector user holds it, and `run.sh` uses it to log in.

None has been run against real controllers/hosts yet.

## Progress and log in the diagnostics repo

The VM is deleted when it succeeds and is not reachable from outside while it runs, so `run.sh` reports to the same private
repo as the vApp gateways. Set three values in the CR's `ansible.shared` (without `diagnostics_repo` nothing happens):

    diagnostics_repo: git@github.com:<org>/<repo>.git
    diagnostics_ssh_key: |      # deploy key with write access
    diagnostics_log_key: "..."  # passphrase that encrypts the log (without it only the status is pushed)

`run.sh` keeps `/var/lib/avi-playbooks/status.json` (state running/failed/done, phase `<site>/<playbook>`), installs
`/etc/cron.d/avi-diag` and calls `diag-upload.sh` at the start and end of each playbook and, before the VM is tagged for
deletion, a last time. `diag-upload.sh` force-pushes one commit to branch `instance/<vApp uuid>` (the uuid comes from VCD,
with the login of `/etc/avi-ansible/vcd.json`): `status.json` and `vcf_bootstrap.log.gz.enc` (this VM's
`/var/log/avi-playbooks.log`, gzip + AES-256, the gws' file name so the same tool reads it). If port 22 does not get out it retries
through `ssh.github.com:443`. Read it from the operator host: `scripts/vapp-diagnostics-ctl.sh list|status|log <uuid>`.
Its own log: `/var/log/avi-diag-upload.log`.
