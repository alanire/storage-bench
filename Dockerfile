FROM node:20-alpine AS builder

WORKDIR /app
COPY package*.json ./
RUN npm ci --only=production

FROM alpine:3.19

# Install required tools
RUN apk add --no-cache \
    nodejs \
    npm \
    fio \
    nfs-utils \
    s3fs-fuse \
    fuse \
    iproute2 \
    iputils \
    util-linux \
    jq \
    bash \
    coreutils \
    && rm -rf /var/cache/apk/*

# Install goofys (optional S3 mounter)
RUN wget -q https://github.com/kahing/goofys/releases/download/v0.24.0/goofys -O /usr/local/bin/goofys \
    && chmod +x /usr/local/bin/goofys || true

WORKDIR /app

# Copy node modules and app
COPY --from=builder /app/node_modules ./node_modules
COPY package*.json ./
COPY src ./src
COPY fio-jobs ./fio-jobs
COPY cli ./cli

# Make CLI executable
RUN chmod +x /app/cli/storage-benchmark.sh

# Environment
ENV PORT=3001
ENV FIO_JOBS_DIR=/app/fio-jobs
ENV RESULTS_DIR=/tmp/benchmark-results
ENV NODE_ENV=production

# Create results directory
RUN mkdir -p /tmp/benchmark-results

EXPOSE 3001

# Health check
HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
    CMD wget -q --spider http://localhost:3001/api/health || exit 1

# Run as node but container needs privileged for mounts
CMD ["node", "src/server.js"]
