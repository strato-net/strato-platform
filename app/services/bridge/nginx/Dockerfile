# The official nginx image, pinned by digest, with nothing added: this nginx
# only answers /_ping and proxies /health, so it needs no Lua, no OpenResty
# and no extra packages.
FROM nginx:1.31.10-alpine-slim@sha256:c293b28729906d97fa5302fce3bd79bd27a3ea9a5d9604e21c6ff0ebf14549fc
LABEL maintainer="BlockApps Inc."

# The image's default site is not used; docker-run.sh writes nginx.conf
RUN rm /etc/nginx/nginx.conf /etc/nginx/conf.d/default.conf

# busybox wget; with ssl=true it follows the redirect to https
HEALTHCHECK --interval=5s --timeout=1s --start-period=180s \
  CMD wget -q --no-check-certificate -O /dev/null http://127.0.0.1/_ping || \
        exit 1

COPY nginx.tpl.conf /tmp/

COPY docker-run.sh /

ENTRYPOINT ["/docker-run.sh"]
