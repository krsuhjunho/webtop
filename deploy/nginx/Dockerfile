# 3.22 is still supported for security fixes until 2027-05-01.
# nginx-mod-http-geoip2 and nginx-mod-stream-geoip2 are in Alpine main here.
# Newer stables exist (3.23–3.25); stay on 3.22 so the daily rebuild only
# picks up security patches, not an nginx major jump.
FROM alpine:3.22

RUN apk add --no-cache \
      nginx \
      nginx-mod-http-geoip2 \
      nginx-mod-stream-geoip2 \
      libmaxminddb \
      tzdata \
      ca-certificates \
      wget

COPY nginx.conf /etc/nginx/nginx.conf.template
COPY geoip-base.conf /etc/nginx/geoip-base.conf
COPY entrypoint.sh /entrypoint.sh
RUN chmod 755 /entrypoint.sh

ENV ALLOWED_COUNTRIES=KR,JP \
    WEBTOP_UPSTREAM=127.0.0.1:33000 \
    CERTADMIN_UPSTREAM=127.0.0.1:18080 \
    REQUIRE_HOST_NETWORK=1 \
    TZ=Asia/Tokyo \
    GEOIP_DB=/usr/share/GeoIP/GeoLite2-Country.mmdb

ARG NGINX_SOURCE=dev
ARG ALPINE_DIGEST=unknown
ARG PACKAGE_FINGERPRINT=unknown
LABEL org.opencontainers.image.title="webtop-nginx" \
      org.opencontainers.image.source="https://github.com/krsuhjunho/webtop" \
      io.webtop.nginx.source="${NGINX_SOURCE}" \
      io.webtop.nginx.alpine="${ALPINE_DIGEST}" \
      io.webtop.nginx.packages="${PACKAGE_FINGERPRINT}"

EXPOSE 80 443
ENTRYPOINT ["/entrypoint.sh"]
