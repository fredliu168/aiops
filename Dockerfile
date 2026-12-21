# Registry mirrors can be selected without editing the file, e.g.
#   --build-arg RUST_IMAGE=mirror.ccs.tencentyun.com/library/rust:bookworm
ARG RUST_IMAGE=rust:bookworm
ARG NODE_IMAGE=node:22-bookworm-slim
FROM ${RUST_IMAGE} AS build
# Optional Cargo sparse-registry mirror, e.g. https://rsproxy.cn
ARG CARGO_MIRROR=
RUN if [ -n "$CARGO_MIRROR" ]; then \
      mkdir -p "$CARGO_HOME" && \
      printf '[source.crates-io]\nreplace-with = "mirror"\n[source.mirror]\nregistry = "sparse+%s/index/"\n' "$CARGO_MIRROR" > "$CARGO_HOME/config.toml"; \
    fi
WORKDIR /src
COPY Cargo.toml Cargo.lock build.rs ./
COPY src ./src
RUN cargo build --locked --release

# The runtime image includes Node because the Playground worker is a Node/Pi
# process. The system prompt and tools are mediated by the Rust service; the
# worker never listens on a socket.
FROM ${NODE_IMAGE}
# Optional Debian apt mirror host, e.g. mirrors.tencentyun.com
ARG APT_MIRROR=
# iproute2 (ss) 与 procps (ps) 用于概览页按进程统计网络收发量。
RUN if [ -n "$APT_MIRROR" ]; then \
      sed -i "s|deb.debian.org|${APT_MIRROR}|g" /etc/apt/sources.list.d/debian.sources /etc/apt/sources.list 2>/dev/null || true; \
    fi && \
    apt-get update && apt-get install -y --no-install-recommends python3 ca-certificates curl inetutils-telnet net-tools iproute2 procps ffmpeg && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY playground/package.json playground/package-lock.json ./playground/
RUN cd playground && npm ci --omit=dev --ignore-scripts
COPY --from=build /src/target/release/xingxun-aiops /usr/local/bin/xingxun-aiops
COPY playground/agent.mjs playground/models.mjs ./playground/
RUN chmod -R a+rX /app/playground
ENV BROWSE_HOME=/data LISTEN=0.0.0.0:8010 FILE_ROOT=/data KEY_FILE=/run/secrets/api-key \
    PLAYGROUND_DIR=/app/playground
USER 65532:65532
EXPOSE 8010
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD ["node", "-e", "fetch('http://127.0.0.1:8010/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"]
ENTRYPOINT ["/usr/local/bin/xingxun-aiops"]
