# Persistent Fly.io Machine image for cloud-ai-browser.
# Build context is the repository root so we reuse the exact same `provision/` scripts as GCP.
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive
ENV SANDBOX_USER=sandbox
ENV DATA_DIR=/data
ENV DISPLAY=:1

WORKDIR /opt/cloud-ai-browser

# Copy shared provisioning scripts and run the identical Ubuntu runtime installer
COPY provision/ /opt/cloud-ai-browser/provision/
RUN chmod +x /opt/cloud-ai-browser/provision/*.sh \
 && /opt/cloud-ai-browser/provision/install-runtime.sh

# Copy Fly-specific supervisor & entrypoint scripts
COPY providers/fly/supervisord.conf /etc/supervisor/conf.d/cloud-ai-browser.conf
COPY providers/fly/entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

# No ports are exposed to Fly's public proxy; Tailscale handles all SSH & HTTPS access privately.
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
