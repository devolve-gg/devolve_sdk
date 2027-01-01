FROM dart:stable AS build
WORKDIR /src
COPY tool/compile_js.dart tool/build_node_host.dart tool/
COPY packages/devolve_worlds packages/devolve_worlds
COPY packages/devolve_realtime packages/devolve_realtime
COPY packages/devolve_atproto packages/devolve_atproto
COPY packages/devolve_core packages/devolve_core
COPY packages/devolve_publishing packages/devolve_publishing
COPY apps/game_cdn/pubspec.* apps/game_cdn/
COPY apps/game_cdn/tool apps/game_cdn/tool
COPY apps/game_cdn/lib apps/game_cdn/lib
COPY apps/game_cdn/web apps/game_cdn/web
RUN dart apps/game_cdn/tool/build.dart

FROM node:24-bookworm-slim
COPY --from=build /src/apps/game_cdn/build/*.mjs /app/apps/game_cdn/build/
WORKDIR /app
COPY --from=build /src/apps/game_cdn/worker.mjs /src/apps/game_cdn/selfhost.mjs /app/apps/game_cdn/
COPY --from=build /src/apps/game_cdn/public apps/game_cdn/public
RUN chmod -R a+rX /app
COPY LICENSE /usr/share/doc/devolve/LICENSE

USER node
ENV LISTEN_HOST=0.0.0.0 PORT=8081
EXPOSE 8081
CMD ["node","apps/game_cdn/selfhost.mjs"]
