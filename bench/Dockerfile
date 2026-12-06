# syntax=docker/dockerfile:1
# The load harness image, used by server/compose.bench.yaml.
# Keep the versions in step with server/Dockerfile and the CI workflow.
ARG ELIXIR_VERSION=1.18.4
ARG OTP_VERSION=27.3.4.15
ARG DEBIAN_VERSION=bookworm-20260713-slim

FROM hexpm/elixir:${ELIXIR_VERSION}-erlang-${OTP_VERSION}-debian-${DEBIAN_VERSION}

WORKDIR /bench

RUN mix local.hex --force && mix local.rebar --force

ENV MIX_ENV=prod

COPY mix.exs mix.lock ./
RUN mix deps.get --only $MIX_ENV
RUN mkdir config
COPY config/config.exs config/
RUN mix deps.compile

COPY lib lib
RUN mix compile

CMD ["mix", "bench.run", "--help"]
