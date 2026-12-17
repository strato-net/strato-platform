#!/bin/bash

set -e

ssl=${ssl:-false}
sslCertFileType=${sslCertFileType:-pem}
INITIAL_OAUTH_DISCOVERY_URL=${INITIAL_OAUTH_DISCOVERY_URL:-NULL}
INITIAL_OAUTH_ISSUER=${INITIAL_OAUTH_ISSUER:-NULL}
INITIAL_OAUTH_JWT_USER_ID_CLAIM=${INITIAL_OAUTH_JWT_USER_ID_CLAIM:-sub}
VAULT_WRAPPER_HOST=${VAULT_WRAPPER_HOST:-vault-wrapper:8000}
TRUSTED_PROXY_CIDRS=${TRUSTED_PROXY_CIDRS:-}

# Succeeds when $1 is an IPv4 or IPv6 address, or a CIDR range of one. A /0 prefix is
# refused: it would trust every address, and any caller could then choose its own.
valid_proxy_cidr() {
  local ipv4='^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$'
  local addr=${1%%/*} prefix='' max octet groups group
  if [[ $1 == */* ]]; then
    prefix=${1#*/}
    [[ $prefix =~ ^[0-9]{1,3}$ ]] || return 1
  fi
  if [[ $addr =~ $ipv4 ]]; then
    max=32
    for octet in "${BASH_REMATCH[@]:1}"; do
      (( 10#$octet <= 255 )) || return 1
    done
  elif [[ $addr =~ ^[0-9a-fA-F:]+$ && $addr == *:* ]]; then
    max=128
    # A single colon can't start or end the address, and "::" can appear once
    [[ $addr == :* && $addr != ::* ]] && return 1
    [[ $addr == *: && $addr != *:: ]] && return 1
    [[ $addr == *:::* || ${addr#*::} == *::* ]] && return 1
    group=${addr/::/:}
    group=${group#:}
    IFS=: read -ra groups <<< "${group%:}"
    if [[ $addr == *::* ]]; then
      (( ${#groups[@]} <= 7 )) || return 1
    else
      (( ${#groups[@]} == 8 )) || return 1
    fi
    for group in "${groups[@]}"; do
      (( ${#group} >= 1 && ${#group} <= 4 )) || return 1
    done
  else
    return 1
  fi
  [ -z "$prefix" ] || (( 10#$prefix >= 1 && 10#$prefix <= max ))
}

# Prints the nginx directives that take the client address from X-Forwarded-For for
# requests arriving from the proxies in TRUSTED_PROXY_CIDRS. Prints nothing when it is empty.
real_ip_conf() {
  local cidrs cidr out=''
  IFS=', ' read -ra cidrs <<< "${TRUSTED_PROXY_CIDRS//[$'\n\t']/ }"
  for cidr in "${cidrs[@]}"; do
    [ -z "$cidr" ] && continue
    if ! valid_proxy_cidr "$cidr"; then
      echo "TRUSTED_PROXY_CIDRS has an invalid entry: '${cidr}'. Use IPv4 or IPv6 addresses or CIDR ranges (prefix /1 or longer), separated by commas. Exit" >&2
      return 1
    fi
    out+="set_real_ip_from ${cidr};"$'\n'
  done
  if [ -n "$out" ]; then
    printf '%sreal_ip_header X-Forwarded-For;\nreal_ip_recursive on;\n' "$out"
  fi
}

# If container is running for the first time - generate config:
if [ ! -f /usr/local/openresty/nginx/conf/nginx.conf ]; then
  ########
  ### Check the validity of variables combination
  ########
  if [ ! -f /config/config.json ]; then
    if [[ ${INITIAL_OAUTH_DISCOVERY_URL} = NULL || ${INITIAL_OAUTH_ISSUER} = NULL ]]; then
      echo 'INITIAL_OAUTH_DISCOVERY_URL and INITIAL_OAUTH_ISSUER are required env vars when no config file exists. Exit'
      exit 5
    fi
    if ! curl --silent --output /dev/null --fail --location "${INITIAL_OAUTH_DISCOVERY_URL}"
    then
      echo "OAuth OpenID Connect Discovery URL is unreachable: ${INITIAL_OAUTH_DISCOVERY_URL}. Exit"
      exit 6
    fi
    echo "{
  \"identity_providers\": [
    {
      \"ISSUER\": \"${INITIAL_OAUTH_ISSUER}\",
      \"DISCOVERY_URL\": \"${INITIAL_OAUTH_DISCOVERY_URL}\",
      \"USER_ID_CLAIM\": \"${INITIAL_OAUTH_JWT_USER_ID_CLAIM}\"
    }
  ]
}" > /config/config.json
  fi

  ########
  ### Generate nginx.conf from template according to configuration provided
  ########
  cp /tmp/nginx.tpl.conf /tmp/nginx.conf

  # Remove SSL lines if deployment is not SSL-enabled
  # Set SSL cert file type if SSL-enabled
  if [ "$ssl" != true ]; then
    sed -i '/#TEMPLATE_MARK_SSL/d' /tmp/nginx.conf
  else
    sed -i 's/<SSL_CERT_FILE_TYPE>/'"$sslCertFileType"'/g' /tmp/nginx.conf
  fi

  # Replacing HOST NAME PLACEHOLDERS
  sed -i 's/__VAULT_WRAPPER_HOST__/'"$VAULT_WRAPPER_HOST"'/g' /tmp/nginx.conf

  # Trusted proxies (load balancer, CDN): nginx.conf includes this file
  real_ip_conf > /tmp/real-ip.conf || exit 7
  if [ -s /tmp/real-ip.conf ]; then
    echo "Client addresses are taken from X-Forwarded-For for requests from: ${TRUSTED_PROXY_CIDRS}"
  fi

  ########
  ### Generate .lua scripts from templates according to configuration provided
  ########
  cp /tmp/openid.tpl.lua /tmp/openid.lua

  if [ "$ssl" = true ] ; then
    sed -i 's/<REDIRECT_URI_SCHEME_PLACEHOLDER_HTTP_HTTPS>/https/g' /tmp/openid.lua
  else
    sed -i 's/<REDIRECT_URI_SCHEME_PLACEHOLDER_HTTP_HTTPS>/http/g' /tmp/openid.lua
  fi

  ########
  ### Move generated files to nginx dirs
  ########
  mv /tmp/real-ip.conf /usr/local/openresty/nginx/conf/real-ip.conf
  mv /tmp/openid.lua /usr/local/openresty/nginx/lua/openid.lua
  # nginx.conf goes last: its presence marks the config as generated (see the check above)
  mv /tmp/nginx.conf /usr/local/openresty/nginx/conf/nginx.conf

  if [ "$ssl" = true ] ; then
    cp -r /tmp/ssl/* /etc/ssl/
  fi
fi

echo 'Waiting for Vault-Wrapper to be available...'
# /_ping returns 200 when the vault password is set and 503 when it is
# awaiting password initialization. Either response means the upstream is
# reachable and nginx can start proxying; any other condition (connection
# refused, timeout, transient 5xx) keeps the loop waiting.
until status=$(curl --silent --output /dev/null --location \
                    --write-out '%{http_code}' --max-time 2 \
                    "http://${VAULT_WRAPPER_HOST}/strato/v2.3/_ping") \
       && { [ "$status" = "200" ] || [ "$status" = "503" ]; }
do
  sleep 0.5
done
echo 'Vault-Wrapper is available'

echo  'nginx is now running. See the logs below...'
exec openresty -g "daemon off;"
