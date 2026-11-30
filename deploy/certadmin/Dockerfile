FROM python:3.13-alpine

RUN apk add --no-cache openssl ca-certificates

# Every module certadmin.py imports must be in this directory.
# tests/certadmin-image.sh builds the image and imports certadmin.
COPY *.py /app/

WORKDIR /app
USER root
EXPOSE 8080
CMD ["python", "-u", "/app/certadmin.py", "serve"]
