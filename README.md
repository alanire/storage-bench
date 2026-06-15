# Storage Benchmark Toolkit

Comprehensive benchmarking for NFS, S3, and Block/FC storage using fio.

## Features

- **NFS Testing**: nconnect, noatime, rsize/wsize tuning
- **S3 Testing**: Via s3fs/mountpoint-s3 against Pure FlashBlade
- **Block/FC Testing**: Raw device and PVC-based benchmarks
- **Web UI**: Interactive configuration and results
- **Headless CLI**: For automation and scripting
- **Kubernetes/OpenShift**: Helm chart with ArgoCD support

## Quick Start

### VM Deployment

```bash
# Build and start
./scripts/deploy-vm.sh build
./scripts/deploy-vm.sh start

# Open http://localhost:3001
```

### CLI Mode

```bash
# NFS benchmark
./cli/storage-benchmark.sh nfs \
    --server 192.168.1.100 \
    --export /data \
    --nconnect 8 \
    --noatime

# S3 benchmark (Pure FlashBlade)
./cli/storage-benchmark.sh s3 \
    --endpoint https://flashblade.example.com \
    --bucket test-bucket \
    --access-key AKIAIOSFODNN7EXAMPLE \
    --secret-key wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY

# Block benchmark
./cli/storage-benchmark.sh block --device /dev/sdb

# NFS comparison matrix
./cli/storage-benchmark.sh compare \
    --server 192.168.1.100 \
    --export /data
```

### OpenShift / ArgoCD

1. Push to your git repo

2. Update `argocd/application.yaml`:
   - Set `repoURL` to your repo
   - Set `image.repository` to your registry

3. Label your benchmark node:
   ```bash
   oc label node <nodename> nfs-benchmark=true
   ```

4. Deploy:
   ```bash
   oc apply -f argocd/application.yaml
   ```

5. Get the route:
   ```bash
   oc get route storage-benchmark -n storage-benchmark
   ```

## Test Scenarios

### NFS Mount Options

| Option | Purpose |
|--------|---------|
| `nconnect=N` | Multiple TCP connections (1-16) |
| `noatime` | Disable access time updates |
| `rsize/wsize` | Read/write buffer sizes |
| `async` | Asynchronous writes |

### S3 (Pure FlashBlade) Tuning

| Option | Purpose |
|--------|---------|
| `parallel_count` | Concurrent S3 operations |
| `multipart_size` | Chunk size for multipart uploads |
| `max_stat_cache_size` | Metadata cache size |

### Block/FC Tests

| Test | Measures |
|------|----------|
| `block-iops.fio` | Random 4K IOPS at various queue depths |
| `block-latency.fio` | Latency percentiles (p50-p99.99) |

## Results

Results are saved to `/tmp/benchmark-results` (or `./results` on VM) in JSON format.

Generate a report:
```bash
./cli/storage-benchmark.sh report
```

## Security Notes

- Container runs privileged (required for mount operations)
- Keep on internal networks only
- Consider OAuth proxy in front for production use

## Architecture

```
┌─────────────────────────────────────────────┐
│              Web UI (React)                 │
├─────────────────────────────────────────────┤
│           API Server (Express)              │
├─────────────────────────────────────────────┤
│      fio / mount / s3fs / ip link           │
├───────────────┬───────────────┬─────────────┤
│   NFS Filer   │  Pure FB S3   │  FC Block   │
└───────────────┴───────────────┴─────────────┘
```
