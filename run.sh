#!/bin/bash
# Waits for each Avi controller, then runs the playbooks in ansible/ against it - once per site.
# Meant to be started on ubuntu-bootstrap after the Ansible install; safe to re-run by hand
# (as root: the vars file holds passwords): a playbook that already succeeded for a site is
# skipped, FORCE=1 runs it again.
#
# Variables come from /etc/avi-ansible/vars.json, written at first boot from the `ansible` block
# of the vApp-student-edu CR: for every site the shared variables overlaid by the site's own vars
# (which already include the derived `controller`, `avi_version` and `lsc_hosts`). They reach Ansible
# through a temporary 0600 extra-vars file, so the playbooks just use plain names.
# The site's `hosts` become an inventory (group selsc, with one child group selsc_<site>) for the
# playbooks that target the hosts: Ansible logs in as ${lsc_ssh_user:-ubuntu} with `lsc_private_key`
# (written to a temporary 0600 file).
#
# What to wait for: each playbook says what it needs in a comment line, `# needs: controller`,
# `# needs: hosts` or `# needs: controller hosts` (no line = controller). run.sh waits for the
# controller's API and/or SSH on the site's hosts only before the first playbook that needs it, so a
# playbook that needs only the hosts (docker.yaml) can run while the controller is still booting.
#   VARS_FILE         default /etc/avi-ansible/vars.json
#   AVI_PLAYBOOKS     overrides the playbook list of the vars file (space separated, relative to ansible/)
#   AVI_READY_PATH    API path that answers 200 once a controller is up (default /api/initial-data)
#   READY_RETRIES / READY_DELAY   readiness polling for controllers (default 270 x 10s, ~45 min)
#   HOST_READY_RETRIES / HOST_READY_DELAY   same for the SSH port of the site's hosts (default
#                     360 x 15s, ~90 min): the operator creates the hosts after building their
#                     disk-sized template on first use (a ~600 MB upload, ~30 min and more on a slow
#                     link), so they can appear long after this VM booted
#   HOST_SSH_PORT     default 22
#   LOG, STATE_DIR    log file and per-site success markers
#   VCD_FILE          default /etc/avi-ansible/vcd.json (only on a destroyWhenDone VM): when every playbook
#                     succeeded, run.sh sets a VM metadata key on this VM and the operator then deletes it
: "${VARS_FILE:=/etc/avi-ansible/vars.json}"
: "${AVI_READY_PATH:=/api/initial-data}"
: "${READY_RETRIES:=270}"
: "${READY_DELAY:=10}"
: "${HOST_READY_RETRIES:=360}"
: "${HOST_READY_DELAY:=15}"
: "${HOST_SSH_PORT:=22}"
: "${LOG:=/var/log/avi-playbooks.log}"
: "${STATE_DIR:=/var/lib/avi-playbooks}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
mkdir -p "${STATE_DIR}"
exec >> "${LOG}" 2>&1
log() { echo "$(date '+%F %T') avi-playbooks: $*"; }

[ -r "${VARS_FILE}" ] || { log "cannot read ${VARS_FILE}"; exit 1; }

# Progress for the diagnostics repo (diag-upload.sh): STATUS_FILE says where this run is; diag_kick pushes it now.
# Only when the CR's ansible.shared has diagnostics_repo (see diag-upload.sh); without it all of this is a no-op.
STATUS_FILE="${STATE_DIR}/status.json"
: "${DIAG_LOG:=/var/log/avi-diag-upload.log}"
DIAG_ON="$(python3 -c 'import json,sys; print("1" if json.load(open(sys.argv[1])).get("shared", {}).get("diagnostics_repo") else "")' "${VARS_FILE}" 2>/dev/null)"
# status_set <state: running|failed|done> <phase> [exit code]
status_set() {
  [ -n "${DIAG_ON}" ] || return 0
  python3 - "${STATUS_FILE}" "$1" "$2" "${3:-0}" "${SITES:-}" "${PLAYBOOKS:-}" <<'PY'
import json, os, sys, time
path, state, phase, code, sites, playbooks = sys.argv[1:7]
try:
    d = json.load(open(path))
except Exception:
    d = {}
now = time.strftime("%Y-%m-%dT%H:%M:%S%z")
d.setdefault("started_at", now)
d.update({"state": state, "phase": phase, "phase_exit_code": int(code), "last_updated": now, "sites": sites.split(), "playbooks": playbooks.split()})
json.dump(d, open(path + ".tmp", "w"), indent=2)
os.replace(path + ".tmp", path)
PY
}
# diag_kick [wait]: push now (in the background; with "wait" in the foreground, after any upload already running)
diag_kick() {
  [ -n "${DIAG_ON}" ] && [ -r "${HERE}/diag-upload.sh" ] || return 0
  if [ "${1:-}" = "wait" ]; then timeout 300 bash "${HERE}/diag-upload.sh" --force --wait >> ${DIAG_LOG} 2>&1 || true
  else ( setsid nohup bash "${HERE}/diag-upload.sh" --force >> ${DIAG_LOG} 2>&1 < /dev/null & ); fi
}
# cron: look every 5 minutes (the script decides whether anything changed), so a stuck wait still shows up
[ -n "${DIAG_ON}" ] && [ -w /etc/cron.d ] && echo "*/5 * * * * root /bin/bash ${HERE}/diag-upload.sh >> ${DIAG_LOG} 2>&1" > /etc/cron.d/avi-diag

# playbook_needs <playbook>: the words after "# needs:" in the playbook (default: controller)
playbook_needs() {
  local needs
  needs="$(sed -n 's/^# needs: *//p' "${HERE}/ansible/$1" 2>/dev/null | head -1)"
  echo "${needs:-controller}"
}

# json_get <python expression on d (the parsed vars file)>
json_get() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "${VARS_FILE}" "$1"; }

# site_vars <site> <out-file>: shared overlaid by the site's vars, plus the site key
site_vars() {
  python3 - "${VARS_FILE}" "$1" "$2" <<'PY'
import json, os, sys
d = json.load(open(sys.argv[1])); site = sys.argv[2]
merged = {**d.get("shared", {}), **d["sites"][site]["vars"], "site": site}
fd = os.open(sys.argv[3], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump(merged, f)
PY
}

# site_inventory <site> <extra-vars-file> <inventory-out> <key-out>
# Writes the Ansible inventory (JSON) for the site's hosts and, if lsc_private_key is set, the key file.
site_inventory() {
  python3 - "${VARS_FILE}" "$1" "$2" "$3" "$4" <<'PY'
import json, os, sys
d = json.load(open(sys.argv[1])); site = sys.argv[2]
extra = json.load(open(sys.argv[3])); inventory_path, key_path = sys.argv[4], sys.argv[5]
common = {"ansible_user": extra.get("lsc_ssh_user", "ubuntu"),
          "ansible_ssh_common_args": "-o UserKnownHostsFile=/dev/null"}
if extra.get("lsc_private_key"):
    fd = os.open(key_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(extra["lsc_private_key"].rstrip("\n") + "\n")
    common["ansible_ssh_private_key_file"] = key_path
hosts = {name: {"ansible_host": address} for name, address in d["sites"][site].get("hosts", {}).items()}
inventory = {"all": {"children": {"selsc": {"vars": common, "children": {f"selsc_{site}": {"hosts": hosts}}}}}}
fd = os.open(inventory_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump(inventory, f)
PY
}

# site_host_addresses <site>: one "name address" line per host
site_host_addresses() {
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); [print(n, a) for n, a in d["sites"][sys.argv[2]].get("hosts", {}).items()]' "${VARS_FILE}" "$1"
}

controller_ready() {
  [ "$(curl -ksS -o /dev/null -w '%{http_code}' --max-time 8 "https://${1}${AVI_READY_PATH}" 2>/dev/null)" = "200" ]
}

wait_ready() {
  local site=$1 controller=$2 n=1
  until controller_ready "${controller}"; do
    if [ "${n}" -ge "${READY_RETRIES}" ]; then log "${site}: ${controller} not ready after ${READY_RETRIES} checks"; return 1; fi
    log "${site}: ${controller} not ready yet (check ${n}/${READY_RETRIES})"
    n=$((n + 1))
    sleep "${READY_DELAY}"
  done
  log "${site}: ${controller} ready"
}

# check_inventory <site> <inventory-file>: ask Ansible itself which hosts the group selsc_<site> has and
# compare with the hosts the vars file lists. Guards against an inventory that fails to load, in which case
# a play targeting the group is just "skipped: no hosts matched" and would otherwise be reported as OK.
check_inventory() {
  local site=$1 inv=$2 expected seen
  expected="$(site_host_addresses "${site}" | wc -l)"
  seen="$(ansible-inventory -i "${inv}" --list 2>/dev/null | python3 -c 'import json,sys
try:
    d = json.load(sys.stdin)
except ValueError:
    print(-1); sys.exit()
print(len(d.get(sys.argv[1], {}).get("hosts", [])))' "selsc_${site}")"
  if [ "${seen}" != "${expected}" ]; then
    log "${site}: the inventory does not load as expected: group selsc_${site} has ${seen} host(s) for Ansible, ${expected} listed in the CR"
    return 1
  fi
}

host_ssh_ready() { timeout 5 bash -c "exec 3<>/dev/tcp/${1}/${HOST_SSH_PORT}" 2>/dev/null; }

# wait_hosts <site>: SSH port of every host of the site answers
wait_hosts() {
  local site=$1 name address n
  while read -r name address; do
    [ -n "${name}" ] || continue
    n=1
    start=${SECONDS}
    until host_ssh_ready "${address}"; do
      if [ "${n}" -ge "${HOST_READY_RETRIES}" ]; then log "${site}: host ${name} (${address}) not reachable on port ${HOST_SSH_PORT} after ${HOST_READY_RETRIES} checks ($(( (SECONDS - start) / 60 )) min)"; return 1; fi
      # first check, then every 10th: a wait can last an hour and more
      if [ "${n}" -eq 1 ] || [ $((n % 10)) -eq 0 ]; then
        log "${site}: host ${name} (${address}) not reachable yet (check ${n}/${HOST_READY_RETRIES}, $(( (SECONDS - start) / 60 )) min so far)"
      fi
      n=$((n + 1))
      sleep "${HOST_READY_DELAY}"
    done
    log "${site}: host ${name} (${address}) reachable after $(( (SECONDS - start) / 60 )) min"
  done < <(site_host_addresses "${site}")
}

# tag_vm_done: when the operator gave this VM the VCD login (/etc/avi-ansible/vcd.json, written by
# cloud-init from the CR's VCD connection; CR field destroyWhenDone), set the VM metadata key on the VM
# itself. The operator sees it within ~2 minutes and deletes this VM - it only exists to run these
# playbooks. Same relay as the gw's vcfi_machineId. The POST is checked by reading the key back and
# retried: VCD drops a metadata write now and then (optimistic locking), and a silent miss would leave
# the VM around forever. No file = nothing to do (a VM that is not meant to disappear). No credential
# lives in this script: everything comes from that file.
VCD_FILE="${VCD_FILE:-/etc/avi-ansible/vcd.json}"
tag_vm_done() {
  [ -r "${VCD_FILE}" ] || return 0
  local host user password org api vm_href key token n=1
  vcd_field() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "${VCD_FILE}" "$1"; }
  host="$(vcd_field host)" && user="$(vcd_field user)" && password="$(vcd_field password)" && org="$(vcd_field org)" &&
  api="$(vcd_field apiVersion)" && vm_href="$(vcd_field vm_href)" && key="$(vcd_field key)" ||
    { log "cannot read ${VCD_FILE}, the VM is not tagged"; return 1; }
  while [ "${n}" -le 5 ]; do
    token="$(curl -ksS -X POST "https://${host}/cloudapi/1.0.0/sessions" \
      -H "Authorization: Basic $(printf '%s' "${user}@${org}:${password}" | base64 -w0)" \
      -H "Accept: application/json;version=${api}" \
      -D - -o /dev/null | tr -d '\r' | awk -F': ' 'tolower($1) == "x-vmware-vcloud-access-token" {print $2}')"
    if [ -n "${token}" ]; then
      curl -ksS -o /dev/null -X POST "${vm_href}/metadata" \
        -H "Authorization: Bearer ${token}" -H "Accept: application/*+xml;version=${api}" \
        -H "Content-Type: application/vnd.vmware.vcloud.metadata+xml" \
        --data "<?xml version=\"1.0\" encoding=\"UTF-8\"?><Metadata xmlns=\"http://www.vmware.com/vcloud/v1.5\" xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\"><MetadataEntry><Key>${key}</Key><TypedValue xsi:type=\"MetadataStringValue\"><Value>$(date -u +%FT%TZ)</Value></TypedValue></MetadataEntry></Metadata>"
      sleep 5
      if [ "$(curl -ksS -o /dev/null -w '%{http_code}' "${vm_href}/metadata/${key}" -H "Authorization: Bearer ${token}" -H "Accept: application/*+xml;version=${api}")" = "200" ]; then
        log "tagged this VM with ${key}: the operator will delete it"
        return 0
      fi
    fi
    log "tagging this VM with ${key} failed (attempt ${n}/5)"
    n=$((n + 1))
    sleep 10
  done
  return 1
}

SITES="$(json_get '" ".join(d["sites"])')" || { log "bad vars file ${VARS_FILE}"; exit 1; }
PLAYBOOKS="${AVI_PLAYBOOKS:-$(json_get '" ".join(d.get("playbooks") or ["base.yaml"])')}"
failed=0
log "started: sites=[${SITES}] playbooks=[${PLAYBOOKS}]"
status_set running starting; diag_kick
for site in ${SITES}; do
  extra="$(mktemp "${STATE_DIR}/vars.XXXXXX")"
  inventory="$(mktemp --suffix=.json "${STATE_DIR}/inventory.XXXXXX")"   # the .json extension is required: without it Ansible falls back to the ini plugin and silently sees no hosts
  key="$(mktemp "${STATE_DIR}/key.XXXXXX")"
  cleanup() { rm -f "${extra}" "${inventory}" "${key}"; }
  site_vars "${site}" "${extra}"
  site_inventory "${site}" "${extra}" "${inventory}" "${key}"
  controller="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("controller",""))' "${extra}")"
  controller_ready_flag=0
  hosts_ready_flag=0
  for playbook in ${PLAYBOOKS}; do
    marker="${STATE_DIR}/${site}.${playbook//\//_}.done"
    if [ -e "${marker}" ] && [ "${FORCE:-0}" != "1" ]; then log "${site}: ${playbook} already done, skipping"; continue; fi
    needs="$(playbook_needs "${playbook}")"
    if [[ " ${needs} " == *" controller "* ]] && [ "${controller_ready_flag}" = "0" ]; then
      if [ -z "${controller}" ]; then log "${site}: ${playbook} needs a controller but there is no address (no mgmt-ip on its VM and no controller var)"; failed=$((failed + 1)); break; fi
      status_set running "${site}/waiting-controller"
      if ! wait_ready "${site}" "${controller}"; then log "${site}: ${playbook} FAILED (controller not ready)"; status_set failed "${site}/${playbook}: controller not ready" 1; failed=$((failed + 1)); break; fi
      controller_ready_flag=1
    fi
    if [[ " ${needs} " == *" hosts "* ]] && [ "${hosts_ready_flag}" = "0" ]; then
      status_set running "${site}/waiting-hosts"
      if ! wait_hosts "${site}"; then log "${site}: ${playbook} FAILED (hosts not reachable)"; status_set failed "${site}/${playbook}: hosts not reachable" 1; failed=$((failed + 1)); break; fi
      if ! check_inventory "${site}" "${inventory}"; then log "${site}: ${playbook} FAILED (inventory)"; status_set failed "${site}/${playbook}: inventory" 1; failed=$((failed + 1)); break; fi
      hosts_ready_flag=1
    fi
    log "${site}: running ${playbook} (needs: ${needs})"
    status_set running "${site}/${playbook}"; diag_kick
    if (cd "${HERE}/ansible" && ansible-playbook -i "${inventory}" -e "@${extra}" "${playbook}"); then
      touch "${marker}"; log "${site}: ${playbook} OK"
    else
      log "${site}: ${playbook} FAILED"; status_set failed "${site}/${playbook}" 1; diag_kick; failed=$((failed + 1)); break
    fi
  done
  cleanup
done
log "finished, ${failed} failure(s)"
if [ "${failed}" -eq 0 ]; then
  status_set done finished 0
  diag_kick wait      # the VM is deleted right after the tag: push the final state and log first
  tag_vm_done || { failed=$((failed + 1)); status_set failed "tagging the VM failed" 1; diag_kick wait; }
else
  grep -q '"state": "failed"' "${STATUS_FILE}" 2>/dev/null || status_set failed "finished with ${failed} failure(s)" 1   # keep the phase that failed
  diag_kick wait
fi
[ "${failed}" -eq 0 ]
