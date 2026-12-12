# alpine:latest follows the current stable release. The daily workflow
# republishes when this digest or the installed packages change, so security
# fixes continue after Alpine 3.22's 2027-05-01 end of support.
# nginx-mod-http-geoip2 and nginx-mod-stream-geoip2 are in Alpine main.
FROM alpine:latest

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
