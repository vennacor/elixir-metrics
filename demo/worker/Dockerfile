FROM elixir:1.20.4-otp-29 AS build

ENV MIX_ENV=prod
RUN mix local.hex --force && mix local.rebar --force
WORKDIR /src
COPY . .
WORKDIR /src/demo/worker
RUN mix deps.get --check-locked && mix release

FROM debian:trixie-slim
RUN apt-get update && apt-get install -y --no-install-recommends libsctp1 && rm -rf /var/lib/apt/lists/*
# Docker's limit for open files can be so high that Erlang takes 2 GB for its table of ports.
ENV ERL_MAX_PORTS=65536
ENV LANG=C.UTF-8 RELEASE_DISTRIBUTION=none
COPY --from=build /src/demo/worker/_build/prod/rel/worker /worker
CMD ["/worker/bin/worker", "start"]
