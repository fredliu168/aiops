FROM node:22-bookworm-slim
USER root
RUN apt-get update && apt-get install -y --no-install-recommends firefox-esr xvfb x11vnc novnc fonts-noto-cjk ca-certificates xauth socat xdotool openbox && rm -rf /var/lib/apt/lists/*
COPY start.sh /usr/local/bin/start-browser
USER node
ENV HOME=/tmp/profile DISPLAY=:22
ENTRYPOINT ["sh","/usr/local/bin/start-browser"]
