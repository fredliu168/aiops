FROM rust:bookworm AS build
WORKDIR /src
COPY Cargo.toml Cargo.lock ./
COPY src ./src
COPY web ./web
RUN cargo build --locked --release

# The runtime image includes Node because the Playground worker is a Node/Pi
# process. The system prompt and tools are mediated by the Rust service; the
# worker never listens on a socket.
FROM node:22-bookworm-slim
WORKDIR /app
COPY playground/package.json playground/package-lock.json ./playground/
RUN cd playground && npm ci --omit=dev --ignore-scripts
COPY --from=build /src/target/release/api-ssh /usr/local/bin/api-ssh
COPY playground/agent.mjs playground/models.mjs ./playground/
# The worker runs as an unprivileged UID; keep its sources readable.
RUN chmod -R a+rX /app/playground
ENV BROWSE_HOME=/data LISTEN=0.0.0.0:8010 FILE_ROOT=/data KEY_FILE=/run/secrets/api-key \
    PLAYGROUND_DIR=/app/playground
USER 65532:65532
EXPOSE 8010
ENTRYPOINT ["/usr/local/bin/api-ssh"]
