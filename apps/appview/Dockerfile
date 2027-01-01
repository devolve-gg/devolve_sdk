# Build from the repository root with -f apps/appview/Dockerfile.
# Use --target authority or --target moderation to select a private service.

FROM dart:stable AS build

WORKDIR /app
COPY packages/devolve_realtime ./packages/devolve_realtime
COPY packages/devolve_atproto ./packages/devolve_atproto
COPY packages/devolve_core ./packages/devolve_core
COPY packages/devolve_worlds ./packages/devolve_worlds
COPY packages/devolve_oauth ./packages/devolve_oauth
COPY packages/devolve_publishing ./packages/devolve_publishing
COPY apps/appview ./apps/appview

WORKDIR /app/apps/appview
RUN dart pub get --enforce-lockfile
RUN dart build cli -o /tmp/out

# --- Runtime ---------------------------------------------------------------

FROM debian:bookworm-slim AS node-runtime

RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl libsqlite3-0 libstdc++6 \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --system --uid 10001 --home /nonexistent rooms \
    && mkdir -p /var/lib/rooms \
    && chown -R rooms:rooms /var/lib/rooms

COPY --from=build /tmp/out/bundle/ /app/
RUN chmod +x /app/bin/node

COPY LICENSE /usr/share/doc/devolve/LICENSE

USER rooms
WORKDIR /app
EXPOSE 8787
VOLUME /var/lib/rooms

HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
  CMD curl -fsS http://127.0.0.1:8787/health >/dev/null

ENTRYPOINT ["/app/bin/node"]

FROM node-runtime AS authority
CMD ["authority"]

FROM node-runtime AS moderation
CMD ["moderation"]

# Keep AppView as the default, with support for explicit node arguments.
FROM node-runtime AS appview
