#!/bin/sh

set -e

ssl=${ssl:-true}
sslCertFileType=${sslCertFileType:-pem}
BRIDGE_HOST=bridge:3003

# If container is running for the first time - generate config:
if [ ! -f /etc/nginx/nginx.conf ]; then

  ########
  ### Generate nginx.conf from template according to configuration provided
  ########
  cp /tmp/nginx.tpl.conf /tmp/nginx.conf
    if [ "$ssl" != true ]; then
      sed -i '/#TEMPLATE_MARK_SSL/d' /tmp/nginx.conf
    else
      sed -i 's/<SSL_CERT_FILE_TYPE>/'"$sslCertFileType"'/g' /tmp/nginx.conf
    fi
  sed -i "s/__BRIDGE_HOST__/$BRIDGE_HOST/g" /tmp/nginx.conf

  ########
  ### Move generated files to nginx dirs
  ########
  mv /tmp/nginx.conf /etc/nginx/nginx.conf

  if [ "$ssl" = true ] ; then
    cp -r /tmp/ssl/* /etc/ssl/
  fi
fi

echo  'nginx is now running. See the logs below...'
exec nginx -g "daemon off;"
