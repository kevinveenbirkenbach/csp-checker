# 1. Use a lightweight Alpine image with Node.js
FROM node:26-alpine@sha256:5f34ae846dc28d3666d2929d94301a3cf79ca946c36f467525ee869dfb171e33

# 2. Install Chromium and required system libraries for Puppeteer
# BUILD_TS is read by no command: a new value voids the layer cache, without it a rebuild keeps old packages
ARG BUILD_TS
# hadolint ignore=DL3018
RUN apk upgrade --no-cache \
 && apk add --no-cache \
      chromium \
      nss \
      nss-tools \
      freetype \
      harfbuzz \
      ca-certificates \
      ttf-freefont

# 3. Tell Puppeteer to use the system Chromium and skip its own download
ENV PUPPETEER_EXECUTABLE_PATH=/usr/bin/chromium-browser \
    PUPPETEER_SKIP_CHROMIUM_DOWNLOAD=true

# 4. Create a non-root user for running Chromium in its sandbox
ARG CHECKER_ID=10001
RUN addgroup -S -g "${CHECKER_ID}" pptruser \
 && adduser  -S -D -u "${CHECKER_ID}" -G pptruser pptruser \
 && mkdir -p /opt/csp-checker \
 && chown -R pptruser:pptruser /opt/csp-checker

# Ensure HOME is set and NSS DB dir exists (must be done as root)
ENV HOME=/home/pptruser
RUN mkdir -p /home/pptruser/.pki/nssdb /home/pptruser/.config/chromium-profile \
 && chown -R pptruser:pptruser /home/pptruser

# 5. Switch to that user
USER ${CHECKER_ID}:${CHECKER_ID}

# 6. Set working directory
WORKDIR /opt/csp-checker

# 7. Copy application code and install production dependencies
COPY --chown=pptruser:pptruser ./files ./
RUN npm install --omit=dev && npm cache clean --force

USER 0:0
RUN rm -rf /usr/local/lib/node_modules/npm /usr/local/bin/npm /usr/local/bin/npx
USER ${CHECKER_ID}:${CHECKER_ID}

# 8. Launch the crawler; health-csp.js internally passes the necessary --no-sandbox flags
ENTRYPOINT ["node", "health-csp.js"]
