# Self-hosted headless EGAF Web Application Suite (`emacs-nox` 29+ & Node.js 22 LTS).
# Build: docker build -t egaf-web .
# Run:   docker run -d --name egaf-web -p 8765:8765 -e EGAF_AUTH_TOKEN=change-me -v ./egaf-config:/data egaf-web

FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    EGAF_CONFIG_DIR=/data \
    EGAF_NODE_DIR=/opt/egaf-node \
    EGAF_HOST=0.0.0.0 \
    EGAF_PORT=8765

RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates \
      curl \
      emacs-nox \
      sqlite3 \
      xz-utils \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /opt/emacs-gfx
COPY workspace.json Makefile LICENSE ./
COPY mk ./mk
COPY scripts/egaf-serve ./scripts/egaf-serve
COPY packages/egfx ./packages/egfx
COPY packages/egaf ./packages/egaf
COPY packages/egaf-web ./packages/egaf-web
COPY packages/egfx-audio ./packages/egfx-audio
COPY packages/egfx-mesh ./packages/egfx-mesh
COPY apps/egaf-monitor ./apps/egaf-monitor
COPY apps/egaf-mesh ./apps/egaf-mesh
COPY apps/egaf-ncm ./apps/egaf-ncm
COPY apps/egaf-market ./apps/egaf-market
COPY apps/egaf-podcast ./apps/egaf-podcast
COPY apps/egaf-telegram ./apps/egaf-telegram

# Provision SHA-256-verified Node.js 22 LTS via `egaf-nodejs` and byte-compile Elisp packages.
RUN mkdir -p /opt/egaf-node /data && chmod 0700 /data && \
    chmod +x /opt/emacs-gfx/scripts/egaf-serve && \
    emacs -Q --batch -L packages/egfx -L packages/egaf -l egaf \
      --eval '(progn (setq egaf-nodejs-runtime-dir "/opt/egaf-node") (egaf-nodejs-install t))' && \
    ln -sf /opt/egaf-node/current/bin/node /usr/local/bin/node && \
    make -C packages/egfx compile && \
    make -C packages/egaf compile && \
    make -C packages/egaf-web compile && \
    for app in apps/egaf-*; do \
      if [ -f "$app/Makefile" ]; then make -C "$app" compile || true; fi; \
    done

VOLUME ["/data"]
EXPOSE 8765

ENTRYPOINT ["/opt/emacs-gfx/scripts/egaf-serve"]
