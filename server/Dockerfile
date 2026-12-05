# syntax=docker/dockerfile:1
# Tags must exist on hub.docker.com/r/hexpm/elixir: Bob builds
# `${ELIXIR}-erlang-${OTP}-debian-${DEBIAN}` pairs; pin a published slim.
# Keep the versions in step with .tool-versions and the CI workflow.
ARG ELIXIR_VERSION=1.18.4
ARG OTP_VERSION=27.3.4.15
ARG DEBIAN_VERSION=bookworm-20260713-slim

ARG BUILDER_IMAGE="hexpm/elixir:${ELIXIR_VERSION}-erlang-${OTP_VERSION}-debian-${DEBIAN_VERSION}"
ARG RUNNER_IMAGE="debian:${DEBIAN_VERSION}"

FROM ${BUILDER_IMAGE} AS builder

RUN apt-get update -y && apt-get install -y build-essential git \
  && apt-get clean && rm -f /var/lib/apt/lists/*_*

WORKDIR /app

RUN mix local.hex --force && mix local.rebar --force

ENV MIX_ENV=prod

COPY mix.exs mix.lock ./
RUN mix deps.get --only $MIX_ENV
RUN mkdir config
COPY config/config.exs config/${MIX_ENV}.exs config/
RUN mix deps.compile

COPY priv priv
COPY lib lib
COPY rel rel
RUN mix compile
COPY config/runtime.exs config/
RUN mix release

FROM ${RUNNER_IMAGE}

RUN apt-get update -y && \
  DEBIAN_FRONTEND=noninteractive apt-get install -y \
    libstdc++6 openssl libncurses5 locales ca-certificates curl \
  && apt-get clean && rm -f /var/lib/apt/lists/*_*

RUN sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen && locale-gen
ENV LANG=en_US.UTF-8
ENV LANGUAGE=en_US:en
ENV LC_ALL=en_US.UTF-8

WORKDIR /app
RUN chown nobody /app

ENV MIX_ENV=prod

LABEL org.opencontainers.image.title="Narada" \
      org.opencontainers.image.description="Self-hosted messaging server: rooms, an event ledger, sync, attachments and an admin API." \
      org.opencontainers.image.vendor="Narada"

COPY --from=builder --chown=nobody:root /app/_build/${MIX_ENV}/rel/narada ./

USER nobody

EXPOSE 4000

HEALTHCHECK --interval=10s --timeout=3s --start-period=30s --retries=5 \
  CMD curl -fsS http://localhost:4000/health || exit 1

# bin/server runs the migrations, then starts the release.
CMD ["/app/bin/server"]
