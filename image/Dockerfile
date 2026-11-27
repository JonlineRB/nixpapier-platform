ARG PAPERLESS_VERSION=3.3.4
FROM ghcr.io/paperless-ngx/paperless-ngx:${PAPERLESS_VERSION}

COPY seeds/ /seeds/
COPY branding/ /branding/
COPY run-seed.sh /custom-cont-init.d/10-seed.sh
RUN chmod +x /custom-cont-init.d/10-seed.sh
