#!/bin/bash
# Registers ONE Avi controller with Avi cloud services (Pulse) and subscribes its license pool.
# Ported from scripts/avi-bootstrap.sh (the "Pulse cloud-services registration" section) with the same
# REST calls and the same guards; called by ansible/pulse.yaml, which only runs it on a site that has both
# a jwt_token and an account_id. Plain bash + curl + jq (HTTP basic authentication is off by default on a
# controller, so: POST /login, then the session cookie, CSRF token, Referer and version headers).
#
# Environment (nothing secret goes on a command line):
#   AVI_CONTROLLER   address of the controller, as used in https://<AVI_CONTROLLER>/ (host or host:port)   required
#   AVI_VERSION      API version header, e.g. 32.1.5                                                         required
#   AVI_USERNAME / AVI_PASSWORD   login of the controller                                                    required
#   PULSE_JWT_TOKEN, PULSE_ACCOUNT_ID   the Pulse token and account                                          required unless DRY_RUN=1
#   PULSE_NAME_PREFIX     registration name = <prefix>-<random>   (default edu-vapp)
#   PULSE_EMAIL           contact of the registration             (default avi.workshop@broadcom.com)
#   PULSE_LICENSE_SOFT_FAIL=true   when the pool has no free service units: warn and exit 0 (default: exit 1)
#   PULSE_LICENSE_TIER    default_license_tier to set before registering (default ENTERPRISE_WITH_CLOUD_SERVICES, what a
#                         registered controller needs; base.yaml may have set ENTERPRISE earlier)
#   DRY_RUN=1             login and read only (status, pool list); registers and subscribes NOTHING
#   PULSE_WAIT_FACTOR     multiplier of the pauses (20 s after the token refresh and the registration, 10 s after
#                         the opt-in), default 1; 0 for tests
# Safe to re-run: a controller that already shows ALBSERVICES_REGISTERED is not registered again (each
# registration is a new asset in the account and nothing deregisters it), and a license already refreshed is not
# subscribed again.
set -uo pipefail

log() { echo "$(date '+%F %T') pulse: $*"; }
die() { log "ERROR: $*"; exit 1; }

: "${AVI_CONTROLLER:?AVI_CONTROLLER is not set}"
: "${AVI_VERSION:?AVI_VERSION is not set}"
: "${AVI_USERNAME:?AVI_USERNAME is not set}"
: "${AVI_PASSWORD:?AVI_PASSWORD is not set}"
DRY_RUN="${DRY_RUN:-}"
[ "${DRY_RUN}" = "0" ] && DRY_RUN=""
if [ -z "${DRY_RUN}" ]; then
  : "${PULSE_JWT_TOKEN:?PULSE_JWT_TOKEN is not set}"
  : "${PULSE_ACCOUNT_ID:?PULSE_ACCOUNT_ID is not set}"
fi
PULSE_NAME_PREFIX="${PULSE_NAME_PREFIX:-edu-vapp}"
PULSE_EMAIL="${PULSE_EMAIL:-avi.workshop@broadcom.com}"
PULSE_WAIT_FACTOR="${PULSE_WAIT_FACTOR:-1}"
PULSE_LICENSE_TIER="${PULSE_LICENSE_TIER:-ENTERPRISE_WITH_CLOUD_SERVICES}"
BASE="https://${AVI_CONTROLLER}"
for tool in curl jq; do command -v "${tool}" > /dev/null || die "${tool} is not installed"; done

JAR="$(mktemp)"
trap 'rm -f "${JAR}"' EXIT
pause() { sleep $(( $1 * PULSE_WAIT_FACTOR )); }

# login: the credentials reach curl as a config on stdin (never in ps), the answer sets sessionid + csrftoken
login() {
  local attempt=0 cfg_data
  # the JSON body is built from the environment (not argv) and escaped once more for curl's config syntax
  cfg_data="$(jq -nc '{username: env.AVI_USERNAME, password: env.AVI_PASSWORD}' | sed 's/\\/\\\\/g; s/"/\\"/g')"
  while true; do
    : > "${JAR}"
    printf 'data = "%s"\n' "${cfg_data}" | curl -s -k -o /dev/null -m 30 -X POST -H 'Content-Type: application/json' \
      -H "Referer: ${BASE}" -c "${JAR}" -K - "${BASE}/login"
    CSRF="$(awk '$6 == "csrftoken" {print $7}' "${JAR}")"
    [ -n "${CSRF}" ] && return 0
    [ "${attempt}" -ge 5 ] && die "login to ${BASE} failed (no csrftoken after ${attempt} retries): wrong credentials, or the controller is not up"
    attempt=$((attempt + 1)); sleep 10
  done
}

# api <retries> <pause> <method> <endpoint> [json body]  ->  RESPONSE_BODY, RESPONSE_CODE; dies after the retries.
# The body goes to curl on stdin (the Pulse token must not be visible in ps).
api() {
  local retries=$1 wait=$2 method=$3 endpoint=$4 body="${5:-}" attempt=0 out
  while true; do
    if [ -n "${body}" ]; then
      out="$(printf '%s' "${body}" | curl -s -k -m 120 -X "${method}" --write-out '\n%{http_code}' -b "${JAR}" \
        -H "X-CSRFToken: ${CSRF}" -H 'X-Avi-Tenant: admin' -H "X-Avi-Version: ${AVI_VERSION}" \
        -H 'Content-Type: application/json' -H "Referer: ${BASE}" --data-binary @- "${BASE}/${endpoint}")"
    else
      out="$(curl -s -k -m 120 -X "${method}" --write-out '\n%{http_code}' -b "${JAR}" \
        -H "X-CSRFToken: ${CSRF}" -H 'X-Avi-Tenant: admin' -H "X-Avi-Version: ${AVI_VERSION}" \
        -H 'Content-Type: application/json' -H "Referer: ${BASE}" "${BASE}/${endpoint}")"
    fi
    RESPONSE_CODE="$(tail -n1 <<< "${out}")"
    RESPONSE_BODY="$(sed '$ d' <<< "${out}")"
    [[ "${RESPONSE_CODE}" == 2[0-9][0-9] ]] && return 0
    if [ "${attempt}" -ge "${retries}" ]; then
      log "ERROR: HTTP ${method} ${endpoint} failed, response code ${RESPONSE_CODE}: ${RESPONSE_BODY:0:400}"
      return 1
    fi
    attempt=$((attempt + 1)); sleep "${wait}"
  done
}

log "controller ${BASE}${DRY_RUN:+ (DRY RUN: read only)}"
login
log "logged in as ${AVI_USERNAME}"

api 2 2 GET api/albservices/status || exit 1
registration="$(jq -r '.registration_status // ""' <<< "${RESPONSE_BODY}")"
refreshed="$(jq -r '.tenant_status.license_refreshed_at // ""' <<< "${RESPONSE_BODY}")"
log "registration_status='${registration}' license_refreshed_at='${refreshed}'"

# License tier: ENTERPRISE_WITH_CLOUD_SERVICES only works once the controller is registered, and a controller that
# base.yaml left on ENTERPRISE is not switched by the registration itself. One PATCH of just this field.
api 2 2 GET api/systemconfiguration || exit 1
tier_now="$(jq -r '.default_license_tier // ""' <<< "${RESPONSE_BODY}")"
log "default_license_tier='${tier_now}' (wanted '${PULSE_LICENSE_TIER}')"
if [ "${tier_now}" = "${PULSE_LICENSE_TIER}" ]; then
  :
elif [ -n "${DRY_RUN}" ]; then
  log "DRY RUN: would set default_license_tier to ${PULSE_LICENSE_TIER}"
else
  api 2 2 PATCH api/systemconfiguration "$(jq -n --arg t "${PULSE_LICENSE_TIER}" '{replace: {default_license_tier: $t}}')" || exit 1
  log "default_license_tier set to ${PULSE_LICENSE_TIER}"
fi

if [ "${registration}" = "ALBSERVICES_REGISTERED" ]; then
  log "controller already registered with Avi cloud services, skipping the registration"
elif [ -n "${DRY_RUN}" ]; then
  log "DRY RUN: would refresh the access token and register this controller (POST api/portal/refresh-access-token, api/albservices/register)"
else
  api 2 2 POST api/portal/refresh-access-token "$(jq -n '{jwt_token: env.PULSE_JWT_TOKEN}')" || exit 1
  log "access token refreshed, waiting"
  pause 20
  name="${PULSE_NAME_PREFIX}-$(LC_ALL=C tr -dc 'a-zA-Z0-9' < /dev/urandom | head -c 10)"
  api 2 2 POST api/albservices/register "$(jq -n --arg n "${name}" --arg e "${PULSE_EMAIL}" --arg a "${PULSE_ACCOUNT_ID}" \
    '{name: $n, description: "Registration and deregistration", email: $e, account_id: $a}')" || exit 1
  log "registered as ${name}, waiting"
  pause 20
fi

if [ -z "${DRY_RUN}" ]; then
  api 2 2 PATCH api/albservicesconfig '{"replace": {"feature_opt_in_status": {"enable_appsignature_sync": true, "enable_ip_reputation": true, "enable_pulse_case_management": false, "enable_pulse_waf_management": true, "enable_user_agent_db_sync": false}, "waf_config": {"enable_auto_download_waf_signatures": true, "enable_waf_signatures_notifications": true}}}' || exit 1
  log "feature opt-in set, waiting"
  pause 10
else
  log "DRY RUN: would set the albservicesconfig feature opt-ins"
fi

if [ -n "${refreshed}" ]; then
  log "license already refreshed at ${refreshed}, skipping the pool subscription"
elif [ -n "${DRY_RUN}" ] && [ "${registration}" != "ALBSERVICES_REGISTERED" ]; then
  # the controller answers 500 on api/albservices/pool until it is registered, so a dry run cannot read it
  log "DRY RUN: the license pool can only be read once the controller is registered, not read; would subscribe it after the registration"
else
  api 2 2 GET api/albservices/pool || exit 1
  pool_id="$(jq -r '.results[0].pool_id // ""' <<< "${RESPONSE_BODY}")"
  log "license pools: $(jq -r '.results | length' <<< "${RESPONSE_BODY}"), first pool_id='${pool_id}'"
  if [ -n "${DRY_RUN}" ]; then
    log "DRY RUN: would subscribe pool '${pool_id}' (POST api/licensing/v1/cloud/subscribe)"
  elif [ -z "${pool_id}" ]; then
    die "the account has no license pool to subscribe"
  elif api 2 2 POST api/licensing/v1/cloud/subscribe "$(jq -n --arg id "${pool_id}" '{pool_id: $id}')"; then
    log "license pool subscribed"
  elif [ "${PULSE_LICENSE_SOFT_FAIL:-false}" = "true" ]; then
    log "WARNING: license subscription failed, continuing unlicensed because PULSE_LICENSE_SOFT_FAIL=true - subscribe later with POST api/licensing/v1/cloud/subscribe once the pool has free service units"
  else
    die "license subscription failed (no free service units in the pool?) - set pulse_license_soft_fail: true to continue unlicensed"
  fi
fi
log "done"
