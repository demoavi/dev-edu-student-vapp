#!/bin/bash
# Pushes the state of this bootstrap VM and its (encrypted) log to the PRIVATE diagnostics repo, the same repo and layout the
# vApp gateways use (epc-vapp scripts/vapp-diagnostics-upload.sh), so `vapp-diagnostics-ctl.sh list|status|log <vApp uuid>` reads it:
# the VM is deleted when it succeeds and is not reachable from outside while it runs.
#   bash diag-upload.sh [--force] [--wait]
#     --force  push even if nothing changed       --wait  if another upload is running, wait for it (run.sh's last push) instead of leaving
# Started by cron every 5 minutes (/etc/cron.d/avi-diag, installed by run.sh) and by run.sh at the start/end of each playbook and at the end.
# Always exits 0: a push that fails is logged and retried at the next run.
#
# Settings: the CR's ansible.shared (-> /etc/avi-ansible/vars.json). Without diagnostics_repo this script does nothing.
#   diagnostics_repo      git@github.com:<org>/<repo>.git (deploy key with write access)
#   diagnostics_ssh_key   the deploy key (PEM / OpenSSH private key text)
#   diagnostics_log_key   passphrase that encrypts the log (decrypt: see below). Without it the log is NOT uploaded, only the status.
# The vApp uuid (branch instance/<uuid>) is read from /etc/avi-ansible/vapp.json (operator-written), else asked from VCD with the login of /etc/avi-ansible/vcd.json (this VM's own parent vApp).
#
# Branch instance/<vApp uuid>, ONE commit that every upload amends and force-pushes, under instances/<uuid>/ :
#   status.json              state (running|failed|done), phase ("<site>/<playbook>", "<site>/waiting-controller", ...), phase_exit_code, ...
#                            written by run.sh (/var/lib/avi-playbooks/status.json) plus uploaded_at, vapp_uuid, vapp_name, host, log
#   vcf_bootstrap.log.gz.enc /var/log/avi-playbooks.log (the file name is the gws' on purpose: ctl.sh `log` reads that name), gzip then
#                            AES-256-CBC. Failed: the whole log; else its last 3000 lines.
#   decrypt: openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -pass file:<key file> -in vcf_bootstrap.log.gz.enc | gunzip
# Test overrides: AVI_DIAG_UUID (skip VCD), AVI_DIAG_VAPP_NAME.

: "${VARS_FILE:=/etc/avi-ansible/vars.json}"
: "${VCD_FILE:=/etc/avi-ansible/vcd.json}"
: "${VAPP_FILE:=/etc/avi-ansible/vapp.json}"
: "${STATE_DIR:=/var/lib/avi-playbooks}"
: "${LOG:=/var/log/avi-playbooks.log}"
STATUS_FILE="${STATE_DIR}/status.json"
WORK="${STATE_DIR}/diag"
heartbeat_sec=270      # cron runs every 300: a run is never skipped by a second of jitter
tail_lines=3000
force=false; wait_lock=false
for a in "$@"; do case "${a}" in --force) force=true ;; --wait) wait_lock=true ;; esac; done

say() { echo "$(date +%Y-%m-%dT%H:%M:%S%z) avi-diag-upload: $*"; }
cfg() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("shared", {}).get(sys.argv[2], ""))' "${VARS_FILE}" "$1" 2> /dev/null; }

[ -r "${VARS_FILE}" ] || exit 0
repo="$(cfg diagnostics_repo)"
[ -n "${repo}" ] || exit 0
mkdir -p "${WORK}" && chmod 700 "${WORK}" || exit 0
exec 9> "${WORK}/lock"
if [ "${wait_lock}" = "true" ]; then flock -w 180 9 || exit 0; else flock -n 9 || exit 0; fi
# keep the cron log small
cron_log="${DIAG_LOG:-/var/log/avi-diag-upload.log}"
[ "$(stat -c %s "${cron_log}" 2> /dev/null || echo 0)" -gt 1048576 ] && { tail -n 500 "${cron_log}" > "${cron_log}.tmp" && mv -f "${cron_log}.tmp" "${cron_log}"; }
[ -f "${STATUS_FILE}" ] || { say "no ${STATUS_FILE} yet"; exit 0; }

write_secret() { # <value> <file>
  [ -n "$1" ] || return 1
  ( umask 077; printf '%s\n' "$1" > "$2" )
}
ssh_key_file="${WORK}/deploy.key"; log_key_file="${WORK}/log.key"
write_secret "$(cfg diagnostics_ssh_key)" "${ssh_key_file}" || { say "no diagnostics_ssh_key in ansible.shared, nothing to push with"; exit 0; }
write_secret "$(cfg diagnostics_log_key)" "${log_key_file}" || rm -f "${log_key_file}"

# --- the vApp uuid (and name) from VCD: this VM's parent. Cached once found. --------------------------------------------------------
uuid="${AVI_DIAG_UUID:-$(cat "${WORK}/uuid" 2> /dev/null)}"
vapp_name="${AVI_DIAG_VAPP_NAME:-$(cat "${WORK}/vapp_name" 2> /dev/null)}"
if [ -z "${uuid}" ] && [ -r "${VAPP_FILE}" ]; then
  # written by the operator on every ansible VM (no VCD login needed, works with destroyWhenDone: false)
  uuid="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("uuid",""))' "${VAPP_FILE}" 2> /dev/null)"
  vapp_name="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("vapp",""))' "${VAPP_FILE}" 2> /dev/null)"
  [ -n "${uuid}" ] && echo "${uuid}" > "${WORK}/uuid"; [ -n "${vapp_name}" ] && echo "${vapp_name}" > "${WORK}/vapp_name"
fi
if [ -z "${uuid}" ]; then
  [ -r "${VCD_FILE}" ] || { say "no ${VCD_FILE}: cannot ask VCD for the vApp uuid"; exit 0; }
  vf() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "${VCD_FILE}" "$1"; }
  host="$(vf host)"; user="$(vf user)"; password="$(vf password)"; org="$(vf org)"; api="$(vf apiVersion)"; vm_href="$(vf vm_href)"
  token="$(curl -ksS --max-time 30 -X POST "https://${host}/cloudapi/1.0.0/sessions" \
    -H "Authorization: Basic $(printf '%s' "${user}@${org}:${password}" | base64 -w0)" -H "Accept: application/json;version=${api}" \
    -D - -o /dev/null | tr -d '\r' | awk -F': ' 'tolower($1) == "x-vmware-vcloud-access-token" {print $2}')"
  [ -n "${token}" ] || { say "VCD login failed, uuid unknown"; exit 0; }
  up="$(curl -ksS --max-time 30 "${vm_href}" -H "Authorization: Bearer ${token}" -H "Accept: application/*+xml;version=${api}" \
    | grep -o '<Link rel="up" href="[^"]*/vApp/vapp-[0-9a-f-]*"' | head -1 | sed 's/.*href="//; s/"$//')"
  uuid="${up##*/vapp-}"
  case "${uuid}" in [0-9a-f]*-*-*-*-*) ;; *) say "could not get the vApp uuid from VCD (up='${up}')"; exit 0 ;; esac
  vapp_name="$(curl -ksS --max-time 30 "${up}" -H "Authorization: Bearer ${token}" -H "Accept: application/*+xml;version=${api}" \
    | grep -o '<VApp [^>]*' | head -1 | sed -n 's/.* name="\([^"]*\)".*/\1/p')"
  echo "${uuid}" > "${WORK}/uuid"; [ -n "${vapp_name}" ] && echo "${vapp_name}" > "${WORK}/vapp_name"
fi

# --- what changed ------------------------------------------------------------------------------------------------------------------
state_file="${WORK}/state.json"
now=$(date +%s)
state="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("state", ""))' "${STATUS_FILE}" 2> /dev/null)"
log_size="$(stat -c %s "${LOG}" 2> /dev/null || echo 0)"
hash="$( { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); d.pop("last_updated", None); print(json.dumps(d, sort_keys=True))' "${STATUS_FILE}"; echo "${log_size}"; } | sha256sum | cut -d' ' -f1)"
last_hash="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("hash", ""))' "${state_file}" 2> /dev/null)"
last_push="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("last_push", 0))' "${state_file}" 2> /dev/null)"; last_push=${last_push:-0}
push=false
[ "${hash}" != "${last_hash}" ] && push=true
[ "${state}" = "running" ] && [ $((now - last_push)) -ge ${heartbeat_sec} ] && push=true      # heartbeat: a long wait is silent
[ "${force}" = "true" ] && push=true
[ "${push}" = "true" ] || exit 0

# --- the work tree: one orphan branch per instance, one amended commit ---------------------------------------------------------------
tree="${WORK}/tree"; branch="instance/${uuid}"; folder="${tree}/instances/${uuid}"
if [ ! -d "${tree}/.git" ]; then
  mkdir -p "${tree}" && git -C "${tree}" init -q && git -C "${tree}" checkout -q --orphan "${branch}" || { say "could not create the work tree"; exit 0; }
fi
mkdir -p "${folder}"

log_kind=""; log_lines=0
if [ -s "${log_key_file}" ] && [ -s "${LOG}" ]; then
  log_lines=$(wc -l < "${LOG}")
  if [ "${state}" = "failed" ]; then src=(cat "${LOG}"); log_kind=full; else src=(tail -n ${tail_lines} "${LOG}"); log_kind=tail; fi
  if ! { "${src[@]}" | gzip -c | openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -salt -pass "file:${log_key_file}" -out "${folder}/vcf_bootstrap.log.gz.enc.tmp" 2> /dev/null \
         && mv -f "${folder}/vcf_bootstrap.log.gz.enc.tmp" "${folder}/vcf_bootstrap.log.gz.enc"; }; then
    rm -f "${folder}/vcf_bootstrap.log.gz.enc.tmp"; say "encrypting the log failed, uploading the status only"; log_kind=""
  fi
fi
python3 - "${STATUS_FILE}" "${folder}/status.json" "${uuid}" "${vapp_name}" "$(hostname)" "$(date +%Y-%m-%dT%H:%M:%S%z)" "${log_kind}" "${log_lines}" "${log_size}" <<'PY'
import json, sys
src, out, uuid, name, host, up, kind, lines, size = sys.argv[1:10]
d = json.load(open(src))
try:
    prev = json.load(open(out)).get("log", {})
except Exception:
    prev = {}
d.update({"uploaded_at": up, "vapp_uuid": uuid, "vapp_name": name, "gw_host": host, "kind": "edu-bootstrap-vm"})
d["log"] = {"kind": kind, "uploaded_at": up, "lines": int(lines)} if kind else prev
d["log"]["size"] = int(size)
json.dump(d, open(out + ".tmp", "w"), indent=2); open(out + ".tmp", "a").write("\n")
import os; os.replace(out + ".tmp", out)
PY

gitq() { GIT_SSH_COMMAND="ssh -i ${ssh_key_file} -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=${WORK}/known_hosts -o ConnectTimeout=20" \
  timeout 180 git -C "${tree}" -c user.name="edu-bootstrap-vm" -c user.email="edu-bootstrap-vm@localhost" "$@"; }
gitq add -A > /dev/null 2>&1
if gitq rev-parse -q --verify HEAD > /dev/null 2>&1; then gitq commit -q --amend -m "edu bootstrap ${uuid}" > /dev/null 2>&1; else gitq commit -q -m "edu bootstrap ${uuid}" > /dev/null 2>&1; fi
# git@github.com:org/repo.git, and the same through port 443 (ssh.github.com) when port 22 does not get out
urls=("${repo}")
case "${repo}" in git@github.com:*) urls+=("ssh://git@ssh.github.com:443/${repo#git@github.com:}") ;; esac
pushed=false
for url in "${urls[@]}"; do
  gitq remote remove origin > /dev/null 2>&1; gitq remote add origin "${url}" > /dev/null 2>&1
  if out="$(gitq push -q --force origin "${branch}" 2>&1)"; then pushed=true; break; fi
  say "push to ${url} failed: ${out:0:200}"
done
if [ "${pushed}" = "true" ]; then
  say "pushed ${branch} (state=${state:-?}, log=${log_kind:-none})"
  python3 -c 'import json,sys; json.dump({"hash": sys.argv[1], "last_push": int(sys.argv[2])}, open(sys.argv[3], "w"))' "${hash}" "${now}" "${state_file}"
fi
exit 0
