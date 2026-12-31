#!/bin/bash
# Builds a vanilla Kubernetes cluster (kubeadm + containerd + Antrea) on already-created Ubuntu VMs: the first node of
# K8S_NODES becomes the control plane, the others join as workers. Ported from scripts/k8s-bootstrap.sh (the shared
# vApp's cluster: node prerequisites, kubeadm init, Antrea with NodePortLocal, join, wait for Ready) minus everything
# that is not needed for a plain cluster (no AKO, Gateway API, local-path, cert-manager, Gitea). NodePortLocal is
# switched on anyway: it costs nothing and keeps AKO possible later.
# Called by ansible/k8s.yaml; can be run by hand from the bootstrap VM (as any user that has the key).
# Plain bash + ssh: every kubectl runs ON the control plane over SSH (the bootstrap VM has no kubectl and is destroyed
# later), and the kubeconfig is copied to ~<K8S_SSH_USER>/.kube/config there, so `kubectl get nodes` works on it.
#
# Environment:
#   K8S_NODES        "name=ip name=ip ..."  first = control plane, the others workers; name = the Kubernetes node name   required
#   K8S_SSH_KEY      private key file that logs in as K8S_SSH_USER on every node                                     required
#   K8S_SSH_USER     default ubuntu
#   K8S_VERSION      default v1.34.12   (one the AKO of the shared vApp supports: 1.29-1.34)
#   K8S_ANTREA_VERSION  default v2.7.0
#   K8S_HELM_VERSION    default v3.19.0 (helm is installed on the control plane, for the AKO onboarding by hand; an existing helm is left alone)
#   K8S_TLS_DOMAIN   when set (dc1.avi.net): a self-signed certificate for *.<domain> is stored as the TLS secret K8S_TLS_SECRET (default cert01)
#                    in the default namespace, for HTTPS listeners of Gateways (ansible/k8s.yaml passes dns_domain); an existing secret is left alone
#   K8S_LDAP_PASSWORD  when set (shared.ldap_password): the Secret lldap-credentials is created and k8s-manifests/lldap.yaml applied (LLDAP, NodePorts 30389 LDAP / 30170 UI)
#   K8S_POD_CIDR     default 10.244.0.0/16        K8S_SERVICE_CIDR   default 10.112.0.0/16   (must not overlap the lab networks)
#   K8S_WORK_DIR     logs of the node steps, default /var/lib/avi-playbooks/k8s
#   K8S_IMAGE_GLOB   image archives imported into containerd on every worker before the manifests (default /home/ubuntu/*.tar.gz)
#   K8S_MANIFEST_DIR *.yaml files applied on the cluster at the end (default: k8s-manifests/ next to this script)
#   DRY_RUN=1        wait for SSH, then only report what each node has (prepared / initialised / joined); changes nothing
#   K8S_SSH_RETRIES x K8S_SSH_DELAY      how long to wait for the nodes (default 360 x 15 s = 90 min: the operator creates
#                    the VMs late, after building their disk-sized template)
#   K8S_READY_RETRIES  x 10 s for all nodes to be Ready (default 90)
# Safe to re-run: a prepared node, an initialised control plane, a joined worker and an installed Antrea are left alone.
set -uo pipefail

log() { echo "$(date '+%F %T') k8s: $*"; }
WORK_DIR="${K8S_WORK_DIR:-/var/lib/avi-playbooks/k8s}"
MANIFEST_DIR="${K8S_MANIFEST_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/k8s-manifests}"
mkdir -p "${WORK_DIR}" 2> /dev/null || WORK_DIR="$(mktemp -d)"
# die <message> [logfile]: the last lines of the failing step's log go to the output, where Ansible shows them
die() {
  log "ERROR: $1"
  [ -n "${2:-}" ] && [ -s "$2" ] && { log "last lines of $2:"; tail -n 15 "$2" | sed 's/^/    /'; }
  exit 1
}

: "${K8S_NODES:?K8S_NODES is not set (\"name=ip name=ip ...\", first = control plane)}"
: "${K8S_SSH_KEY:?K8S_SSH_KEY is not set}"
[ -r "${K8S_SSH_KEY}" ] || die "cannot read the SSH key ${K8S_SSH_KEY}"
SSH_USER="${K8S_SSH_USER:-ubuntu}"
K8S_VERSION="${K8S_VERSION:-v1.34.12}"
K8S_ANTREA_VERSION="${K8S_ANTREA_VERSION:-v2.7.0}"
K8S_HELM_VERSION="${K8S_HELM_VERSION:-v3.19.0}"
K8S_POD_CIDR="${K8S_POD_CIDR:-10.244.0.0/16}"
K8S_SERVICE_CIDR="${K8S_SERVICE_CIDR:-10.112.0.0/16}"
SSH_RETRIES="${K8S_SSH_RETRIES:-360}"
SSH_DELAY="${K8S_SSH_DELAY:-15}"
READY_RETRIES="${K8S_READY_RETRIES:-90}"
DRY_RUN="${DRY_RUN:-}"; [ "${DRY_RUN}" = "0" ] && DRY_RUN=""
[[ "${K8S_VERSION}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "K8S_VERSION '${K8S_VERSION}' is not like v1.34.12"

declare -a NAMES=()
declare -A IPS=()
for entry in ${K8S_NODES}; do
  [[ "${entry}" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?=[0-9.]+$ ]] || die "K8S_NODES entry '${entry}' is not name=ip (name: lowercase letters, digits, - and .)"
  NAMES+=("${entry%%=*}"); IPS["${entry%%=*}"]="${entry#*=}"
done
[ "${#NAMES[@]}" -ge 1 ] || die "K8S_NODES is empty"
CP_NAME="${NAMES[0]}"; CP_IP="${IPS[${CP_NAME}]}"
TOTAL="${#NAMES[@]}"

# -n: ssh must not read (and swallow) this script's stdin; node_ssh_in is for the calls that pipe a script in
node_ssh() { # <ip> <command...>
  local ip=$1; shift
  ssh -n -i "${K8S_SSH_KEY}" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
    -o ConnectTimeout=10 -o ServerAliveInterval=30 "${SSH_USER}@${ip}" "$@"
}
node_ssh_in() { # <ip> <command...>; the script comes on stdin
  local ip=$1; shift
  ssh -i "${K8S_SSH_KEY}" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
    -o ConnectTimeout=10 -o ServerAliveInterval=30 "${SSH_USER}@${ip}" "$@"
}
kc() { node_ssh "${CP_IP}" "sudo kubectl --kubeconfig /etc/kubernetes/admin.conf $*"; }

log "cluster: control plane ${CP_NAME} (${CP_IP}), $((TOTAL - 1)) worker(s), Kubernetes ${K8S_VERSION}, Antrea ${K8S_ANTREA_VERSION}, pods ${K8S_POD_CIDR}, services ${K8S_SERVICE_CIDR}${DRY_RUN:+ (DRY RUN: read only)}"

# 1. wait for SSH (and cloud-init) on every node
for name in "${NAMES[@]}"; do
  ip="${IPS[${name}]}"; attempt=1
  until node_ssh "${ip}" "sudo cloud-init status --wait > /dev/null 2>&1; true" > /dev/null 2>&1; do
    [ "${attempt}" -ge "${SSH_RETRIES}" ] && die "${name} (${ip}) not reachable over SSH as ${SSH_USER} after $((SSH_RETRIES * SSH_DELAY)) s (VM not created yet? static IP, VLAN or the key not applied?)"
    attempt=$((attempt + 1)); sleep "${SSH_DELAY}"
  done
  log "${name} (${ip}) reachable"
done

prepared() { node_ssh "$1" "command -v kubeadm > /dev/null && [ -f /etc/containerd/config.toml ] && grep -q 'SystemdCgroup = true' /etc/containerd/config.toml" > /dev/null 2>&1; }
initialised() { node_ssh "${CP_IP}" "sudo test -f /etc/kubernetes/admin.conf" > /dev/null 2>&1; }

if [ -n "${DRY_RUN}" ]; then
  for name in "${NAMES[@]}"; do
    prepared "${IPS[${name}]}" && p="prepared" || p="not prepared"
    log "DRY RUN: ${name}: ${p}"
  done
  if initialised; then
    log "DRY RUN: ${CP_NAME}: control plane initialised; nodes:"
    kc get nodes --no-headers 2> /dev/null | sed 's/^/    /'
  else
    log "DRY RUN: ${CP_NAME}: not initialised, would run kubeadm init, install Antrea, join the workers"
  fi
  log "done"; exit 0
fi

# 2. node prerequisites: kernel modules and sysctls, containerd (systemd cgroups), kubeadm/kubelet/kubectl at the pinned version
cat > "${WORK_DIR}/node-prep.sh" <<'NODE_PREP_EOF'
#!/bin/bash
# Run as root on each node: kernel prerequisites, containerd (systemd cgroups), kubeadm/kubelet/kubectl $1 (e.g. v1.34.12)
set -e
export DEBIAN_FRONTEND=noninteractive
k8s_version="$1"
k8s_minor="$(echo "${k8s_version}" | cut -d. -f1-2)"
retry() { local n=1; until "$@"; do [ "${n}" -ge 8 ] && return 1; n=$((n + 1)); sleep 15; done; }
[ "$(nproc)" -ge 2 ] || { echo "kubeadm needs at least 2 CPUs, this node has $(nproc) (size the VM in the CR: cpu: 4)" >&2; exit 1; }
[ "$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)" -ge 1700 ] || { echo "kubeadm needs about 2 GB of memory (size the VM in the CR: memoryGb: 8)" >&2; exit 1; }
swapoff -a
sed -i '/ swap / s/^/#/' /etc/fstab
printf 'overlay\nbr_netfilter\n' > /etc/modules-load.d/k8s.conf
modprobe overlay
modprobe br_netfilter
printf 'net.bridge.bridge-nf-call-iptables = 1\nnet.bridge.bridge-nf-call-ip6tables = 1\nnet.ipv4.ip_forward = 1\n' > /etc/sysctl.d/99-k8s.conf
sysctl --system > /dev/null
retry apt-get update -y
retry apt-get install -y apt-transport-https ca-certificates curl gpg containerd
mkdir -p /etc/containerd
containerd config default > /etc/containerd/config.toml
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
systemctl restart containerd
systemctl enable containerd > /dev/null 2>&1
mkdir -p /etc/apt/keyrings
retry curl -fsSL "https://pkgs.k8s.io/core:/stable:/${k8s_minor}/deb/Release.key" -o /tmp/k8s-release.key
gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg /tmp/k8s-release.key
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/${k8s_minor}/deb/ /" > /etc/apt/sources.list.d/kubernetes.list
retry apt-get update -y
pkg_version="$(apt-cache madison kubeadm | awk -v v="${k8s_version#v}" '$3 ~ "^" v "-" {print $3; exit}')"
[ -n "${pkg_version}" ] || { echo "no kubeadm package for ${k8s_version} in channel ${k8s_minor}" >&2; exit 1; }
retry apt-get install -y "kubelet=${pkg_version}" "kubeadm=${pkg_version}" "kubectl=${pkg_version}"
apt-mark hold kubelet kubeadm kubectl > /dev/null
systemctl enable kubelet > /dev/null 2>&1
echo "node prepared: kubeadm $(kubeadm version -o short)"
NODE_PREP_EOF
for name in "${NAMES[@]}"; do
  ip="${IPS[${name}]}"
  if prepared "${ip}"; then
    log "${name} already prepared"
  else
    log "preparing ${name} (${ip}): containerd + kubeadm ${K8S_VERSION}"
    node_ssh_in "${ip}" "sudo bash -s -- ${K8S_VERSION}" < "${WORK_DIR}/node-prep.sh" > "${WORK_DIR}/prep-${name}.log" 2>&1 \
      || die "preparing ${name} failed" "${WORK_DIR}/prep-${name}.log"
  fi
done

# 3. control plane
if initialised; then
  log "${CP_NAME} already initialised"
else
  log "kubeadm init on ${CP_NAME} (${CP_IP})"
  node_ssh "${CP_IP}" "sudo kubeadm init --kubernetes-version ${K8S_VERSION} --pod-network-cidr ${K8S_POD_CIDR} --service-cidr ${K8S_SERVICE_CIDR} --node-name ${CP_NAME} --apiserver-advertise-address ${CP_IP}" \
    > "${WORK_DIR}/kubeadm-init.log" 2>&1 || die "kubeadm init failed on ${CP_NAME}" "${WORK_DIR}/kubeadm-init.log"
fi
# the lab user can run kubectl on the control plane (and keeps it when the bootstrap VM is gone)
node_ssh "${CP_IP}" "mkdir -p ~/.kube && sudo cp /etc/kubernetes/admin.conf ~/.kube/config && sudo chown \$(id -u):\$(id -g) ~/.kube/config && chmod 600 ~/.kube/config" > /dev/null 2>&1 \
  || log "WARNING: could not copy the kubeconfig to ~${SSH_USER}/.kube/config on ${CP_NAME}"
attempt=1
until kc get nodes > /dev/null 2>&1; do
  [ "${attempt}" -ge 30 ] && die "the API server of ${CP_NAME} (${CP_IP}:6443) does not answer"
  attempt=$((attempt + 1)); sleep 10
done

# 4. CNI before the workers (nodes only turn Ready once it runs): Antrea with NodePortLocal enabled
if kc get daemonset antrea-agent -n kube-system > /dev/null 2>&1; then
  log "Antrea already installed"
else
  log "installing Antrea ${K8S_ANTREA_VERSION} (NodePortLocal on)"
  node_ssh_in "${CP_IP}" "sudo bash -s -- ${K8S_ANTREA_VERSION}" > "${WORK_DIR}/antrea-install.log" 2>&1 <<'ANTREA_EOF' || die "installing Antrea failed" "${WORK_DIR}/antrea-install.log"
set -e
v="$1"
n=1; until curl -fsSL -o /tmp/antrea.yml "https://github.com/antrea-io/antrea/releases/download/${v}/antrea.yml"; do [ "${n}" -ge 8 ] && { echo "download of Antrea ${v} failed" >&2; exit 1; }; n=$((n + 1)); sleep 15; done
python3 - /tmp/antrea.yml <<'PY'
import sys
path = sys.argv[1]
text = open(path).read()
start = text.index("    nodePortLocal:")                      # antrea-agent.conf in the antrea-config ConfigMap
off = "      enable: false"
pos = text.index(off, start)
open(path, "w").write(text[:pos] + "      enable: true" + text[pos + len(off):])
PY
kubectl --kubeconfig /etc/kubernetes/admin.conf apply -f /tmp/antrea.yml
ANTREA_EOF
fi

# 5. workers: a fresh join command (tokens expire after 24 h), only for nodes not in the cluster yet
join_command=""
for name in "${NAMES[@]:1}"; do
  if kc get node "${name}" > /dev/null 2>&1; then
    log "${name} already joined"
    continue
  fi
  if [ -z "${join_command}" ]; then
    join_command="$(node_ssh "${CP_IP}" "sudo kubeadm token create --print-join-command" 2> /dev/null)"
    [ -n "${join_command}" ] || die "unable to create a join command on ${CP_NAME}"
  fi
  log "joining ${name} (${IPS[${name}]})"
  node_ssh "${IPS[${name}]}" "sudo ${join_command} --node-name ${name}" > "${WORK_DIR}/join-${name}.log" 2>&1 \
    || die "joining ${name} failed" "${WORK_DIR}/join-${name}.log"
done

# 6. all nodes Ready
attempt=1
while true; do
  ready="$(kc get nodes --no-headers 2> /dev/null | awk '$2 == "Ready"' | wc -l)"
  [ "${ready}" -ge "${TOTAL}" ] && break
  if [ "${attempt}" -ge "${READY_RETRIES}" ]; then
    kc get nodes 2>&1 | sed 's/^/    /'
    die "only ${ready}/${TOTAL} nodes Ready after $((READY_RETRIES * 10)) s (on ${CP_NAME}: kubectl get nodes; kubectl -n kube-system get pods)"
  fi
  attempt=$((attempt + 1)); sleep 10
done
# 7. role label of the workers (what `kubectl get nodes` shows in ROLES; kubeadm only sets it on the control plane).
# --overwrite: a re-run is harmless. Not fatal: the cluster works without it.
if [ "${TOTAL}" -gt 1 ]; then
  kc label node "${NAMES[@]:1}" node-role.kubernetes.io/worker= --overwrite > "${WORK_DIR}/label.log" 2>&1 \
    && log "worker label set on ${NAMES[*]:1}" \
    || log "WARNING: could not label the workers (see ${WORK_DIR}/label.log); kubectl label node <name> node-role.kubernetes.io/worker="
fi

# 8. local images: every K8S_IMAGE_GLOB archive (docker save, optionally gzipped; the ISO of the bootstrap VM puts them in
# /home/ubuntu) is imported into containerd of every WORKER, so the pods start without a registry pull (the manifests use
# a pinned tag, which means imagePullPolicy IfNotPresent). Importing again is harmless. Not fatal: kubelet pulls normally.
shopt -s nullglob
IMAGE_FILES=(${K8S_IMAGE_GLOB:-/home/ubuntu/*.tar.gz})
shopt -u nullglob
for image_file in "${IMAGE_FILES[@]}"; do
  for name in "${NAMES[@]:1}"; do
    if node_ssh_in "${IPS[${name}]}" "sudo ctr -n k8s.io images import -" < "${image_file}" > "${WORK_DIR}/image-${name}.log" 2>&1; then
      log "imported $(basename "${image_file}") on ${name}"
    else
      log "WARNING: could not import $(basename "${image_file}") on ${name} (see ${WORK_DIR}/image-${name}.log), the image will be pulled instead"
    fi
  done
done

# 9. manifests: every *.yaml of K8S_MANIFEST_DIR is applied on the cluster (kubectl apply, so a re-run only updates).
# Runs after the worker label on purpose: dev-lab-web.yaml selects node-role.kubernetes.io/worker. Also applies automation.yaml
# (Pod "pod-automation", fixed name: students log in with `k exec -it pod-automation -- /bin/bash`). Not fatal.
# lldap.yaml (LDAP server for the Avi remote authentication exercise) needs the Secret lldap-credentials: it is created here from
# K8S_LDAP_PASSWORD (ansible/k8s.yaml passes the CR's shared.ldap_password) together with a random JWT secret / key seed, once
# (an existing Secret is kept, delete it to change the password). The password goes to the node on stdin, never on a command line.
# Without K8S_LDAP_PASSWORD lldap.yaml is not applied. Not fatal.
# syslog.yaml (syslog receiver for the Avi syslog exercise: syslog-ng, NodePort 30514 UDP+TCP, read with `k logs -f deploy/syslog`) needs
# nothing else; its image (balabit/syslog-ng, pinned tag) is pulled from Docker Hub by the node that runs it.
LDAP_READY=0
if [[ -n "${K8S_LDAP_PASSWORD:-}" ]]; then
  if { printf 'LDAP_PASS=%q\n' "${K8S_LDAP_PASSWORD}"; cat <<'LDAP_EOF'
set -euo pipefail
kc="sudo kubectl --kubeconfig /etc/kubernetes/admin.conf"
if ${kc} get secret lldap-credentials -n default > /dev/null 2>&1; then echo "secret lldap-credentials exists"; exit 0; fi
jwt="$(openssl rand -hex 32)"
${kc} create secret generic lldap-credentials -n default \
  --from-literal=LLDAP_LDAP_USER_PASS="${LDAP_PASS}" --from-literal=LLDAP_JWT_SECRET="${jwt}" --from-literal=LLDAP_KEY_SEED="${jwt}"
LDAP_EOF
  } | node_ssh_in "${CP_IP}" "bash -s" > "${WORK_DIR}/lldap-secret.log" 2>&1; then
    LDAP_READY=1
    log "LDAP secret lldap-credentials ready in the default namespace: $(tail -1 "${WORK_DIR}/lldap-secret.log")"
  else
    log "WARNING: could not create the secret lldap-credentials (see ${WORK_DIR}/lldap-secret.log), lldap.yaml is not applied"
  fi
else
  log "no K8S_LDAP_PASSWORD (shared.ldap_password in the CR): lldap.yaml is not applied"
fi

for manifest in "${MANIFEST_DIR}"/*.yaml; do
  [ -f "${manifest}" ] || continue
  [[ "$(basename "${manifest}")" == lldap.yaml && "${LDAP_READY}" != 1 ]] && continue
  if node_ssh_in "${CP_IP}" "sudo kubectl --kubeconfig /etc/kubernetes/admin.conf apply -f -" < "${manifest}" > "${WORK_DIR}/apply-$(basename "${manifest}").log" 2>&1; then
    log "applied $(basename "${manifest}")"
  else
    log "WARNING: kubectl apply of $(basename "${manifest}") failed (see ${WORK_DIR}/apply-$(basename "${manifest}").log)"
  fi
done

# 10. helm on the control plane (the AKO onboarding is done by hand with helm there, see ansible/ako.yaml). An existing helm is left
# alone, whatever its version. The tarball comes from get.helm.sh and is checked against its published sha256. Not fatal.
if node_ssh "${CP_IP}" "command -v helm > /dev/null" > /dev/null 2>&1; then
  log "helm already on ${CP_NAME}: $(node_ssh "${CP_IP}" "helm version --short" 2> /dev/null)"
else
  node_ssh_in "${CP_IP}" "sudo bash -s -- ${K8S_HELM_VERSION}" > "${WORK_DIR}/helm-install.log" 2>&1 <<'HELM_EOF' \
    && log "helm ${K8S_HELM_VERSION} installed on ${CP_NAME}" \
    || log "WARNING: could not install helm on ${CP_NAME} (see ${WORK_DIR}/helm-install.log); install it by hand: https://helm.sh/docs/intro/install/"
set -euo pipefail
v="$1"; tmp="$(mktemp -d)"; trap 'rm -rf "${tmp}"' EXIT
tar_name="helm-${v}-linux-amd64.tar.gz"
curl -fsSL --retry 5 --retry-delay 5 -o "${tmp}/${tar_name}" "https://get.helm.sh/${tar_name}"
curl -fsSL --retry 5 --retry-delay 5 -o "${tmp}/${tar_name}.sha256sum" "https://get.helm.sh/${tar_name}.sha256sum"
( cd "${tmp}" && sha256sum -c "${tar_name}.sha256sum" )
tar -xzf "${tmp}/${tar_name}" -C "${tmp}"
install -m 0755 "${tmp}/linux-amd64/helm" /usr/local/bin/helm
helm version --short
HELM_EOF
fi

# 11. comfort on the control plane: alias k=kubectl with the bash completion, in ~/.bashrc of the SSH user (once: the marker line
# guards a re-run). Takes effect in the next login shell, or after: source ~/.bashrc. Not fatal.
if node_ssh_in "${CP_IP}" "bash -s" > "${WORK_DIR}/kubectl-alias.log" 2>&1 <<'ALIAS_EOF'
set -euo pipefail
if ! grep -q '# k8s.sh: kubectl alias' "${HOME}/.bashrc"; then
  cat >> "${HOME}/.bashrc" <<'RC_EOF'

# k8s.sh: kubectl alias and completion
source <(kubectl completion bash)
alias k=kubectl
complete -o default -F __start_kubectl k
RC_EOF
fi
ALIAS_EOF
then
  log "alias k=kubectl and kubectl completion set in ~/.bashrc on ${CP_NAME}"
else
  log "WARNING: could not set the kubectl alias on ${CP_NAME} (see ${WORK_DIR}/kubectl-alias.log)"
fi

# 12. TLS secret for the HTTPS listeners (K8S_TLS_DOMAIN set): self-signed certificate for *.<domain>, 365 days, stored as the
# kubernetes.io/tls secret cert01 in the default namespace. Created once (an existing secret, e.g. a real certificate, is kept);
# the key never leaves the node (temporary files removed). Not fatal.
if [[ -n "${K8S_TLS_DOMAIN:-}" ]]; then
  if node_ssh_in "${CP_IP}" "bash -s -- ${K8S_TLS_DOMAIN} ${K8S_TLS_SECRET:-cert01}" > "${WORK_DIR}/tls-secret.log" 2>&1 <<'TLS_EOF'
set -euo pipefail
domain="$1"; secret="$2"; kc="sudo kubectl --kubeconfig /etc/kubernetes/admin.conf"
if ${kc} get secret "${secret}" -n default > /dev/null 2>&1; then echo "secret ${secret} exists"; exit 0; fi
tmp="$(mktemp -d)"; trap 'rm -rf "${tmp}"' EXIT
openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
  -keyout "${tmp}/tls.key" -out "${tmp}/tls.crt" \
  -subj "/CN=*.${domain}" \
  -addext "subjectAltName=DNS:*.${domain},DNS:${domain}"
${kc} create secret tls "${secret}" --cert="${tmp}/tls.crt" --key="${tmp}/tls.key" -n default
TLS_EOF
  then
    log "TLS secret ${K8S_TLS_SECRET:-cert01} (*.${K8S_TLS_DOMAIN}) ready in the default namespace: $(tail -1 "${WORK_DIR}/tls-secret.log")"
  else
    log "WARNING: could not create the TLS secret ${K8S_TLS_SECRET:-cert01} (see ${WORK_DIR}/tls-secret.log); the HTTPS listeners need it"
  fi
fi

log "all ${TOTAL} nodes Ready:"
kc get nodes -o wide 2>&1 | sed 's/^/    /'
kc get daemonset,service -o wide 2>&1 | sed 's/^/    /'
log "done: on ${CP_NAME} (${CP_IP}) as ${SSH_USER}, kubectl get nodes"
