# syntax=docker/dockerfile:1
# The smoke test runner: bash, curl, jq, coreutils (basenc) and websocat.
FROM debian:bookworm-20260713-slim

ARG WEBSOCAT_VERSION=1.14.2
ARG WEBSOCAT_SHA256_AMD64=cd26f92cb507f620e2d54fe6e126f4dc191f3eee90f2b53bccf07eac0645ec84
ARG WEBSOCAT_SHA256_ARM64=cdd6b0bee24c81c537cb9ef257b433625355e0bbe002235f8df1e70acbd2c1dd
ARG TARGETARCH

RUN apt-get update -y \
  && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    bash ca-certificates coreutils curl jq openssl \
  && apt-get clean && rm -rf /var/lib/apt/lists/*

RUN set -eu; \
  case "${TARGETARCH:-amd64}" in \
    amd64) arch=x86_64; sha="$WEBSOCAT_SHA256_AMD64" ;; \
    arm64) arch=aarch64; sha="$WEBSOCAT_SHA256_ARM64" ;; \
    *) echo "unsupported architecture: ${TARGETARCH}" >&2; exit 1 ;; \
  esac; \
  curl -fsSL -o /usr/local/bin/websocat \
    "https://github.com/vi/websocat/releases/download/v${WEBSOCAT_VERSION}/websocat.${arch}-unknown-linux-musl"; \
  echo "${sha}  /usr/local/bin/websocat" | sha256sum -c -; \
  chmod +x /usr/local/bin/websocat

COPY smoke.sh /smoke/smoke.sh
RUN chmod +x /smoke/smoke.sh

CMD ["/smoke/smoke.sh"]
