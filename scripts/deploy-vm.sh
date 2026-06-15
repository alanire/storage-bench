#!/bin/bash
#
# Deploy storage-benchmark on a standalone VM
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
IMAGE_NAME="${IMAGE_NAME:-storage-benchmark}"
CONTAINER_NAME="${CONTAINER_NAME:-storage-benchmark}"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log() { echo -e "${GREEN}[+]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

usage() {
    cat <<EOF
Usage: $(basename "$0") <command>

Commands:
    build       Build the container image
    start       Start the benchmark container
    stop        Stop the benchmark container
    restart     Rebuild and restart
    logs        View container logs
    shell       Open shell in container
    cli         Run CLI benchmark directly
    status      Check container status

Environment variables:
    IMAGE_NAME      Container image name (default: storage-benchmark)
    CONTAINER_NAME  Container name (default: storage-benchmark)
    PORT            Web UI port (default: 3001)

EOF
    exit 1
}

check_runtime() {
    if command -v podman &>/dev/null; then
        RUNTIME="podman"
    elif command -v docker &>/dev/null; then
        RUNTIME="docker"
    else
        error "Neither podman nor docker found"
        exit 1
    fi
    log "Using container runtime: $RUNTIME"
}

build() {
    log "Building image..."
    cd "$PROJECT_DIR"
    $RUNTIME build -t "$IMAGE_NAME" .
    log "Build complete"
}

start() {
    log "Starting container..."

    # Create mount directories
    sudo mkdir -p /mnt/nfs-test /mnt/s3-test /mnt/pvc
    mkdir -p "$PROJECT_DIR/results"

    # Stop existing container if running
    $RUNTIME rm -f "$CONTAINER_NAME" 2>/dev/null || true

    $RUNTIME run -d \
        --name "$CONTAINER_NAME" \
        --privileged \
        --network host \
        -v /mnt/nfs-test:/mnt/nfs-test:shared \
        -v /mnt/s3-test:/mnt/s3-test:shared \
        -v /mnt/pvc:/mnt/pvc:shared \
        -v "$PROJECT_DIR/results":/tmp/benchmark-results \
        -v /dev:/dev \
        --cap-add SYS_ADMIN \
        --device /dev/fuse \
        -e PORT="${PORT:-3001}" \
        "$IMAGE_NAME"

    log "Container started"
    log "Web UI: http://localhost:${PORT:-3001}"
}

stop() {
    log "Stopping container..."
    $RUNTIME stop "$CONTAINER_NAME" 2>/dev/null || true
    $RUNTIME rm "$CONTAINER_NAME" 2>/dev/null || true
    log "Container stopped"
}

restart() {
    build
    stop
    start
}

logs() {
    $RUNTIME logs -f "$CONTAINER_NAME"
}

shell() {
    $RUNTIME exec -it "$CONTAINER_NAME" /bin/bash
}

cli() {
    shift || true
    $RUNTIME exec -it "$CONTAINER_NAME" /app/cli/storage-benchmark.sh "$@"
}

status() {
    $RUNTIME ps -a --filter "name=$CONTAINER_NAME"
}

# Main
check_runtime

case "${1:-}" in
    build)   build ;;
    start)   start ;;
    stop)    stop ;;
    restart) restart ;;
    logs)    logs ;;
    shell)   shell ;;
    cli)     cli "$@" ;;
    status)  status ;;
    *)       usage ;;
esac
