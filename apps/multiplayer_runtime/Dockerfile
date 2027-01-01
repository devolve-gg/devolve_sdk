FROM rust:1-bookworm AS wasm
WORKDIR /src/apps/multiplayer_runtime/wasm_host
COPY packages/devolve_wasm_abi/ /src/packages/devolve_wasm_abi/
COPY apps/multiplayer_runtime/wasm_host/ ./
RUN cargo build --release --locked

FROM dart:stable AS sdk
FROM debian:bookworm-slim AS runtime
COPY --from=sdk /usr/lib/dart /usr/lib/dart
ENV PATH="/usr/lib/dart/bin:${PATH}"
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates git clang g++ \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /src/apps/multiplayer_runtime
COPY packages/devolve_atproto /src/packages/devolve_atproto
COPY packages/devolve_core /src/packages/devolve_core
COPY packages/devolve_animation /src/packages/devolve_animation
COPY packages/devolve_worlds /src/packages/devolve_worlds
COPY packages/devolve_publishing /src/packages/devolve_publishing
COPY packages/devolve_realtime /src/packages/devolve_realtime
COPY packages/physics_react3d /src/packages/physics_react3d
COPY apps/multiplayer_runtime/pubspec.* ./
RUN dart pub get --enforce-lockfile
COPY apps/multiplayer_runtime/lib ./lib
COPY apps/multiplayer_runtime/bin ./bin
RUN dart build cli -t bin/multiplayer_runtime.dart -o /tmp/devolve-runtime && \
    dart build cli -t bin/worker_tool.dart -o /tmp/devolve-worker-tool && \
    test -f /tmp/devolve-runtime/bundle/lib/libreactphysics3d_dart.so

FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates libstdc++6 \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --uid 10001 --no-create-home runtime
COPY --from=wasm /src/apps/multiplayer_runtime/wasm_host/target/release/devolve-wasm-host /usr/local/bin/devolve-wasm-host
COPY --from=runtime /tmp/devolve-runtime/bundle/ /opt/devolve/runtime/
COPY --from=runtime /tmp/devolve-worker-tool/bundle/ /opt/devolve/worker-tool/
RUN ln -s /opt/devolve/runtime/bin/multiplayer_runtime /usr/local/bin/multiplayer-runtime && \
    ln -s /opt/devolve/runtime/bin/multiplayer_runtime /usr/local/bin/worker-runtime && \
    ln -s /opt/devolve/worker-tool/bin/worker_tool /usr/local/bin/worker-tool
COPY LICENSE /usr/share/doc/devolve/LICENSE

USER runtime
ENV WORKER_WASM_HOST=/usr/local/bin/devolve-wasm-host WORKER_PRODUCTION=true
EXPOSE 8080 8081
CMD ["multiplayer-runtime"]
