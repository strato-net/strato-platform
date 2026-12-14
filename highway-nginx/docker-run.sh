#!/bin/sh

set -e

ssl=${ssl:-false}
sslCertFileType=${sslCertFileType:-pem}
HIGHWAY_HOST=highway:8080

# If container is running for the first time - generate config:
if [ ! -f /etc/nginx/nginx.conf ]; then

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

  # Replacing HOST PLACEHOLDERS
  sed -i "s/__HIGHWAY_HOST__/$HIGHWAY_HOST/g" /tmp/nginx.conf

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
