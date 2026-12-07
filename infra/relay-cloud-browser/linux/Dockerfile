# relay-cloud-browser, Standard tier: the cloud service with Playwright WebKit (WPE) on Debian.
#   docker build -t relay-cloud-browser:0.1 -f infra/relay-cloud-browser/linux/Dockerfile infra/relay-cloud-browser
# Production: run-prod.sh (the egress firewall, the service as an unprivileged user; docs/relay-cloud-browser-deploy.md).
FROM python:3.13-bookworm
RUN apt-get update && apt-get install -y --no-install-recommends socat procps iptables && rm -rf /var/lib/apt/lists/*
# production runs the service as this user, with no capabilities (linux/entrypoint.sh)
RUN useradd --system --create-home --home-dir /home/relay --uid 10001 relay
RUN pip install --no-cache-dir playwright==1.65.3 aiohttp cryptography psutil pillow
RUN playwright install-deps webkit
ENV PLAYWRIGHT_BROWSERS_PATH=/ms-playwright PYTHONUNBUFFERED=1
# the browser is in the image: a production container starts without a download (development mounts its own cache)
RUN playwright install webkit && chmod -R a+rX /ms-playwright
COPY service /app/service
COPY js /app/js
COPY linux/entrypoint.sh /entrypoint.sh
WORKDIR /app/service
ENTRYPOINT ["/bin/bash", "/entrypoint.sh"]
CMD ["python", "relay_cloud.py", "--tier", "standard", "--engine", "webkit", "--host", "0.0.0.0", "--port", "8975"]
