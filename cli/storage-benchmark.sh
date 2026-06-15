#!/bin/bash
#
# Storage Benchmark CLI
# Headless mode for NFS, S3, and Block/FC testing
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FIO_JOBS_DIR="${SCRIPT_DIR}/../fio-jobs"
RESULTS_DIR="${RESULTS_DIR:-/tmp/storage-benchmark-results}"
OUTPUT_FORMAT="${OUTPUT_FORMAT:-json}"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info() { echo -e "${BLUE}[INFO]${NC} $*"; }
log_success() { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

usage() {
    cat <<EOF
Storage Benchmark CLI - Test NFS, S3, and Block/FC storage

USAGE:
    $(basename "$0") <command> [options]

COMMANDS:
    nfs         Run NFS benchmarks
    s3          Run S3 benchmarks (via mountpoint-s3 or s3fs)
    block       Run block/FC benchmarks
    all         Run all storage types
    compare     Run comparison matrix
    report      Generate report from results

NFS OPTIONS:
    --server <ip>           NFS server IP/hostname
    --export <path>         NFS export path
    --mount <path>          Local mount point (default: /mnt/nfs-test)
    --nconnect <n>          Number of TCP connections (1,2,4,8,16)
    --noatime               Mount with noatime
    --rsize <bytes>         Read size (default: 1048576)
    --wsize <bytes>         Write size (default: 1048576)
    --version <ver>         NFS version (4.1, 4.2)

S3 OPTIONS:
    --endpoint <url>        S3 endpoint URL (e.g., https://pure-fb.example.com)
    --bucket <name>         S3 bucket name
    --access-key <key>      AWS access key ID
    --secret-key <key>      AWS secret access key
    --mount <path>          Local mount point (default: /mnt/s3-test)
    --mounter <type>        Mount tool: mountpoint-s3, s3fs, goofys (default: s3fs)

BLOCK OPTIONS:
    --device <path>         Block device (e.g., /dev/sdb)
    --pvc-mount <path>      PVC mount point (alternative to --device)

GLOBAL OPTIONS:
    --runtime <secs>        Test runtime in seconds (default: 60)
    --output <dir>          Results output directory
    --json                  Output results as JSON
    --csv                   Output results as CSV
    --skip-unmount          Don't unmount after tests
    --dry-run               Show commands without executing

EXAMPLES:
    # NFS with nconnect comparison
    $(basename "$0") nfs --server 192.168.1.100 --export /data --nconnect 8 --noatime

    # S3 against Pure FlashBlade
    $(basename "$0") s3 --endpoint https://fb.example.com --bucket test-bucket \\
        --access-key AKIAIOSFODNN7EXAMPLE --secret-key wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY

    # Block device IOPS test
    $(basename "$0") block --device /dev/sdb

    # Full comparison matrix
    $(basename "$0") compare --server 192.168.1.100 --export /data

EOF
    exit 1
}

# Check dependencies
check_deps() {
    local missing=()
    for cmd in fio jq; do
        if ! command -v "$cmd" &>/dev/null; then
            missing+=("$cmd")
        fi
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        log_error "Missing dependencies: ${missing[*]}"
        exit 1
    fi
}

# Create results directory
init_results() {
    mkdir -p "$RESULTS_DIR"
    TIMESTAMP=$(date +%Y%m%d-%H%M%S)
    CURRENT_RESULTS="${RESULTS_DIR}/${TIMESTAMP}"
    mkdir -p "$CURRENT_RESULTS"
    log_info "Results will be saved to: $CURRENT_RESULTS"
}

# Run fio and capture output
run_fio() {
    local job_file="$1"
    local test_name="$2"
    local env_vars="$3"

    log_info "Running fio job: $test_name"

    local output_file="${CURRENT_RESULTS}/${test_name}.json"

    if [[ "$DRY_RUN" == "true" ]]; then
        log_info "[DRY-RUN] env $env_vars fio --output-format=json $job_file"
        return 0
    fi

    if env $env_vars fio --output-format=json "$job_file" > "$output_file" 2>&1; then
        log_success "$test_name completed"

        # Extract key metrics
        if [[ -f "$output_file" ]]; then
            local read_bw=$(jq -r '.jobs[0].read.bw // 0' "$output_file" 2>/dev/null)
            local write_bw=$(jq -r '.jobs[0].write.bw // 0' "$output_file" 2>/dev/null)
            local read_iops=$(jq -r '.jobs[0].read.iops // 0' "$output_file" 2>/dev/null)
            local write_iops=$(jq -r '.jobs[0].write.iops // 0' "$output_file" 2>/dev/null)

            if [[ "$read_bw" != "0" ]] || [[ "$write_bw" != "0" ]]; then
                log_info "  Read:  $(numfmt --to=iec-i --suffix=B/s $((read_bw * 1024)) 2>/dev/null || echo "${read_bw} KB/s")"
                log_info "  Write: $(numfmt --to=iec-i --suffix=B/s $((write_bw * 1024)) 2>/dev/null || echo "${write_bw} KB/s")"
            fi
            if [[ "$read_iops" != "0" ]] || [[ "$write_iops" != "0" ]]; then
                log_info "  Read IOPS:  $read_iops"
                log_info "  Write IOPS: $write_iops"
            fi
        fi
    else
        log_error "$test_name failed"
        return 1
    fi
}

#
# NFS Functions
#

mount_nfs() {
    local server="$1"
    local export_path="$2"
    local mount_point="$3"
    local mount_opts="$4"

    log_info "Mounting NFS: ${server}:${export_path} -> ${mount_point}"
    log_info "Mount options: $mount_opts"

    if [[ "$DRY_RUN" == "true" ]]; then
        log_info "[DRY-RUN] mount -t nfs -o $mount_opts ${server}:${export_path} ${mount_point}"
        return 0
    fi

    mkdir -p "$mount_point"

    if mountpoint -q "$mount_point" 2>/dev/null; then
        log_warn "Already mounted, unmounting first..."
        umount "$mount_point" || true
    fi

    mount -t nfs -o "$mount_opts" "${server}:${export_path}" "${mount_point}"
    log_success "NFS mounted successfully"
}

unmount_nfs() {
    local mount_point="$1"

    if [[ "$SKIP_UNMOUNT" == "true" ]]; then
        log_info "Skipping unmount (--skip-unmount)"
        return 0
    fi

    if mountpoint -q "$mount_point" 2>/dev/null; then
        log_info "Unmounting $mount_point"
        sync
        umount "$mount_point"
        log_success "Unmounted"
    fi
}

run_nfs_benchmark() {
    local server="${NFS_SERVER:-}"
    local export_path="${NFS_EXPORT:-}"
    local mount_point="${NFS_MOUNT:-/mnt/nfs-test}"
    local nconnect="${NFS_NCONNECT:-1}"
    local noatime="${NFS_NOATIME:-false}"
    local rsize="${NFS_RSIZE:-1048576}"
    local wsize="${NFS_WSIZE:-1048576}"
    local nfs_version="${NFS_VERSION:-4.1}"

    if [[ -z "$server" ]] || [[ -z "$export_path" ]]; then
        log_error "NFS server and export path required"
        log_error "Use: --server <ip> --export <path>"
        exit 1
    fi

    # Build mount options
    local mount_opts="vers=${nfs_version},rsize=${rsize},wsize=${wsize}"

    if [[ "$nconnect" -gt 1 ]]; then
        mount_opts="${mount_opts},nconnect=${nconnect}"
    fi

    if [[ "$noatime" == "true" ]]; then
        mount_opts="${mount_opts},noatime"
    fi

    # Mount and test
    mount_nfs "$server" "$export_path" "$mount_point" "$mount_opts"

    # Create test directory
    local test_dir="${mount_point}/fio-test-$$"
    mkdir -p "$test_dir"

    # Run tests
    run_fio "${FIO_JOBS_DIR}/nfs-sequential.fio" "nfs-sequential-nc${nconnect}" "MOUNT_POINT=${test_dir}"
    run_fio "${FIO_JOBS_DIR}/nfs-random.fio" "nfs-random-nc${nconnect}" "MOUNT_POINT=${test_dir}"

    # Cleanup
    rm -rf "$test_dir"
    unmount_nfs "$mount_point"

    log_success "NFS benchmark complete"
}

#
# S3 Functions
#

mount_s3() {
    local endpoint="$1"
    local bucket="$2"
    local mount_point="$3"
    local access_key="$4"
    local secret_key="$5"
    local mounter="${S3_MOUNTER:-s3fs}"

    log_info "Mounting S3: ${bucket} -> ${mount_point} (using $mounter)"

    mkdir -p "$mount_point"

    if mountpoint -q "$mount_point" 2>/dev/null; then
        log_warn "Already mounted, unmounting first..."
        fusermount -u "$mount_point" || umount "$mount_point" || true
    fi

    if [[ "$DRY_RUN" == "true" ]]; then
        log_info "[DRY-RUN] Would mount S3 with $mounter"
        return 0
    fi

    case "$mounter" in
        s3fs)
            # Create credentials file
            local cred_file="/tmp/.s3fs-creds-$$"
            echo "${access_key}:${secret_key}" > "$cred_file"
            chmod 600 "$cred_file"

            # Pure FlashBlade options
            s3fs "$bucket" "$mount_point" \
                -o passwd_file="$cred_file" \
                -o url="$endpoint" \
                -o use_path_request_style \
                -o allow_other \
                -o umask=0022 \
                -o mp_umask=0022 \
                -o parallel_count=16 \
                -o multipart_size=64 \
                -o max_stat_cache_size=100000 \
                -o stat_cache_expire=30 \
                -o retries=3

            rm -f "$cred_file"
            ;;
        mountpoint-s3)
            # AWS mountpoint-s3
            export AWS_ACCESS_KEY_ID="$access_key"
            export AWS_SECRET_ACCESS_KEY="$secret_key"

            mount-s3 "$bucket" "$mount_point" \
                --endpoint-url "$endpoint" \
                --allow-other \
                --read-part-size 8388608 \
                --write-part-size 8388608
            ;;
        goofys)
            export AWS_ACCESS_KEY_ID="$access_key"
            export AWS_SECRET_ACCESS_KEY="$secret_key"

            goofys --endpoint "$endpoint" "$bucket" "$mount_point"
            ;;
        *)
            log_error "Unknown mounter: $mounter"
            exit 1
            ;;
    esac

    log_success "S3 mounted successfully"
}

unmount_s3() {
    local mount_point="$1"

    if [[ "$SKIP_UNMOUNT" == "true" ]]; then
        log_info "Skipping unmount (--skip-unmount)"
        return 0
    fi

    if mountpoint -q "$mount_point" 2>/dev/null; then
        log_info "Unmounting $mount_point"
        sync
        fusermount -u "$mount_point" 2>/dev/null || umount "$mount_point"
        log_success "Unmounted"
    fi
}

run_s3_benchmark() {
    local endpoint="${S3_ENDPOINT:-}"
    local bucket="${S3_BUCKET:-}"
    local mount_point="${S3_MOUNT:-/mnt/s3-test}"
    local access_key="${S3_ACCESS_KEY:-}"
    local secret_key="${S3_SECRET_KEY:-}"

    if [[ -z "$endpoint" ]] || [[ -z "$bucket" ]] || [[ -z "$access_key" ]] || [[ -z "$secret_key" ]]; then
        log_error "S3 endpoint, bucket, access-key, and secret-key required"
        exit 1
    fi

    # Mount S3
    mount_s3 "$endpoint" "$bucket" "$mount_point" "$access_key" "$secret_key"

    # Create test directory
    local test_dir="${mount_point}/fio-test-$$"
    mkdir -p "$test_dir"

    # Run tests
    run_fio "${FIO_JOBS_DIR}/s3-throughput.fio" "s3-throughput" "S3_MOUNT_POINT=${test_dir}"
    run_fio "${FIO_JOBS_DIR}/s3-small-objects.fio" "s3-small-objects" "S3_MOUNT_POINT=${test_dir}"

    # Cleanup
    rm -rf "$test_dir"
    unmount_s3 "$mount_point"

    log_success "S3 benchmark complete"
}

#
# Block/FC Functions
#

run_block_benchmark() {
    local device="${BLOCK_DEVICE:-}"
    local pvc_mount="${PVC_MOUNT:-}"

    if [[ -z "$device" ]] && [[ -z "$pvc_mount" ]]; then
        log_error "Block device (--device) or PVC mount (--pvc-mount) required"
        exit 1
    fi

    local target=""
    local target_type=""

    if [[ -n "$device" ]]; then
        target="$device"
        target_type="device"

        if [[ ! -b "$device" ]]; then
            log_error "Device $device not found or not a block device"
            exit 1
        fi

        log_warn "This will write to $device - data will be destroyed!"
        log_warn "Press Ctrl+C within 5 seconds to abort..."
        sleep 5
    else
        target="$pvc_mount"
        target_type="pvc"

        if [[ ! -d "$pvc_mount" ]]; then
            log_error "PVC mount $pvc_mount not found"
            exit 1
        fi
    fi

    if [[ "$target_type" == "device" ]]; then
        # Direct device testing
        run_fio "${FIO_JOBS_DIR}/block-iops.fio" "block-iops" "BLOCK_DEVICE=${target}"
        run_fio "${FIO_JOBS_DIR}/block-latency.fio" "block-latency" "BLOCK_DEVICE=${target}"
    else
        # PVC mount - use directory-based fio
        local test_dir="${target}/fio-test-$$"
        mkdir -p "$test_dir"

        # Create a test file for block-like testing
        local test_file="${test_dir}/testfile"

        cat > /tmp/pvc-iops.fio <<EOF
[global]
ioengine=libaio
direct=1
time_based
runtime=${FIO_RUNTIME:-60}
group_reporting
filename=${test_file}
size=4G

[rand-read-4k-qd32]
rw=randread
bs=4k
iodepth=32
numjobs=1
stonewall

[rand-write-4k-qd32]
rw=randwrite
bs=4k
iodepth=32
numjobs=1
stonewall

[seq-read-1m]
rw=read
bs=1M
iodepth=16
numjobs=4
stonewall

[seq-write-1m]
rw=write
bs=1M
iodepth=16
numjobs=4
stonewall
EOF

        run_fio /tmp/pvc-iops.fio "pvc-iops" ""

        rm -rf "$test_dir"
    fi

    log_success "Block benchmark complete"
}

#
# Comparison Matrix
#

run_comparison() {
    local server="${NFS_SERVER:-}"
    local export_path="${NFS_EXPORT:-}"
    local mount_point="${NFS_MOUNT:-/mnt/nfs-test}"

    if [[ -z "$server" ]] || [[ -z "$export_path" ]]; then
        log_error "NFS server and export path required for comparison"
        exit 1
    fi

    log_info "Running NFS comparison matrix..."
    log_info "================================"

    local results_file="${CURRENT_RESULTS}/comparison-matrix.json"
    echo "[]" > "$results_file"

    # Test scenarios
    declare -a scenarios=(
        "1:false:1500:baseline"
        "4:false:1500:nconnect-4"
        "8:false:1500:nconnect-8"
        "8:true:1500:nconnect-8-noatime"
        "16:true:1500:nconnect-16-noatime"
    )

    for scenario in "${scenarios[@]}"; do
        IFS=':' read -r nc noatime mtu label <<< "$scenario"

        log_info ""
        log_info "Scenario: $label (nconnect=$nc, noatime=$noatime)"
        log_info "----------------------------------------"

        NFS_NCONNECT="$nc" NFS_NOATIME="$noatime" run_nfs_benchmark

        # Add to comparison results
        local last_result="${CURRENT_RESULTS}/nfs-sequential-nc${nc}.json"
        if [[ -f "$last_result" ]]; then
            local read_bw=$(jq -r '.jobs[0].read.bw // 0' "$last_result")
            local write_bw=$(jq -r '.jobs[1].write.bw // 0' "$last_result")

            jq --arg label "$label" \
               --arg nc "$nc" \
               --arg noatime "$noatime" \
               --arg read_bw "$read_bw" \
               --arg write_bw "$write_bw" \
               '. += [{"scenario": $label, "nconnect": $nc, "noatime": $noatime, "read_bw_kb": $read_bw, "write_bw_kb": $write_bw}]' \
               "$results_file" > "${results_file}.tmp" && mv "${results_file}.tmp" "$results_file"
        fi
    done

    log_info ""
    log_info "Comparison matrix complete. Results in: $results_file"

    # Print summary table
    log_info ""
    log_info "SUMMARY"
    log_info "======="
    printf "%-25s %15s %15s\n" "Scenario" "Read (MB/s)" "Write (MB/s)"
    printf "%-25s %15s %15s\n" "--------" "-----------" "------------"

    jq -r '.[] | [.scenario, (.read_bw_kb | tonumber / 1024 | floor), (.write_bw_kb | tonumber / 1024 | floor)] | @tsv' "$results_file" | \
    while IFS=$'\t' read -r scenario read_mb write_mb; do
        printf "%-25s %15s %15s\n" "$scenario" "$read_mb" "$write_mb"
    done
}

#
# Report Generation
#

generate_report() {
    local results_dir="${1:-$RESULTS_DIR}"
    local latest=$(ls -1d "${results_dir}"/*/ 2>/dev/null | tail -1)

    if [[ -z "$latest" ]]; then
        log_error "No results found in $results_dir"
        exit 1
    fi

    log_info "Generating report from: $latest"

    local report_file="${latest}/report.md"

    cat > "$report_file" <<EOF
# Storage Benchmark Report

Generated: $(date)
Results Directory: $latest

## Summary

EOF

    # Add results from each test
    for json_file in "$latest"/*.json; do
        [[ -f "$json_file" ]] || continue
        local test_name=$(basename "$json_file" .json)

        echo "### $test_name" >> "$report_file"
        echo "" >> "$report_file"

        if jq -e '.jobs' "$json_file" &>/dev/null; then
            jq -r '.jobs[] | "- **\(.jobname)**: Read \(.read.bw)KB/s, Write \(.write.bw)KB/s, IOPS \(.read.iops + .write.iops)"' \
                "$json_file" >> "$report_file" 2>/dev/null || true
        fi

        echo "" >> "$report_file"
    done

    log_success "Report generated: $report_file"
}

#
# Main
#

main() {
    check_deps

    # Defaults
    DRY_RUN="${DRY_RUN:-false}"
    SKIP_UNMOUNT="${SKIP_UNMOUNT:-false}"
    FIO_RUNTIME="${FIO_RUNTIME:-60}"

    # Parse command
    local cmd="${1:-}"
    shift || true

    if [[ -z "$cmd" ]]; then
        usage
    fi

    # Parse options
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --server) NFS_SERVER="$2"; shift 2 ;;
            --export) NFS_EXPORT="$2"; shift 2 ;;
            --mount) NFS_MOUNT="$2"; S3_MOUNT="$2"; shift 2 ;;
            --nconnect) NFS_NCONNECT="$2"; shift 2 ;;
            --noatime) NFS_NOATIME="true"; shift ;;
            --rsize) NFS_RSIZE="$2"; shift 2 ;;
            --wsize) NFS_WSIZE="$2"; shift 2 ;;
            --version) NFS_VERSION="$2"; shift 2 ;;
            --endpoint) S3_ENDPOINT="$2"; shift 2 ;;
            --bucket) S3_BUCKET="$2"; shift 2 ;;
            --access-key) S3_ACCESS_KEY="$2"; shift 2 ;;
            --secret-key) S3_SECRET_KEY="$2"; shift 2 ;;
            --mounter) S3_MOUNTER="$2"; shift 2 ;;
            --device) BLOCK_DEVICE="$2"; shift 2 ;;
            --pvc-mount) PVC_MOUNT="$2"; shift 2 ;;
            --runtime) FIO_RUNTIME="$2"; shift 2 ;;
            --output) RESULTS_DIR="$2"; shift 2 ;;
            --json) OUTPUT_FORMAT="json"; shift ;;
            --csv) OUTPUT_FORMAT="csv"; shift ;;
            --skip-unmount) SKIP_UNMOUNT="true"; shift ;;
            --dry-run) DRY_RUN="true"; shift ;;
            -h|--help) usage ;;
            *) log_error "Unknown option: $1"; usage ;;
        esac
    done

    init_results

    case "$cmd" in
        nfs)
            run_nfs_benchmark
            ;;
        s3)
            run_s3_benchmark
            ;;
        block)
            run_block_benchmark
            ;;
        all)
            [[ -n "${NFS_SERVER:-}" ]] && run_nfs_benchmark
            [[ -n "${S3_ENDPOINT:-}" ]] && run_s3_benchmark
            [[ -n "${BLOCK_DEVICE:-}" || -n "${PVC_MOUNT:-}" ]] && run_block_benchmark
            ;;
        compare)
            run_comparison
            ;;
        report)
            generate_report
            ;;
        *)
            log_error "Unknown command: $cmd"
            usage
            ;;
    esac

    log_info ""
    log_info "All results saved to: $CURRENT_RESULTS"
}

main "$@"
