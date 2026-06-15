const express = require('express');
const { exec, spawn } = require('child_process');
const path = require('path');
const fs = require('fs').promises;
const cors = require('cors');

const app = express();
app.use(cors());
app.use(express.json());
app.use(express.static(path.join(__dirname, 'public')));

const FIO_JOBS_DIR = process.env.FIO_JOBS_DIR || '/app/fio-jobs';
const RESULTS_DIR = process.env.RESULTS_DIR || '/tmp/benchmark-results';

// Ensure results directory exists
fs.mkdir(RESULTS_DIR, { recursive: true }).catch(() => {});

// Helper to run commands
const runCommand = (cmd, timeout = 300000) => {
    return new Promise((resolve, reject) => {
        console.log(`[CMD] ${cmd}`);
        exec(cmd, { timeout, maxBuffer: 50 * 1024 * 1024 }, (error, stdout, stderr) => {
            if (error) {
                reject({ error: error.message, stderr, stdout });
            } else {
                resolve({ stdout, stderr });
            }
        });
    });
};

// Health check
app.get('/api/health', (req, res) => {
    res.json({ status: 'ok', timestamp: new Date().toISOString() });
});

// Get available fio jobs
app.get('/api/fio-jobs', async (req, res) => {
    try {
        const files = await fs.readdir(FIO_JOBS_DIR);
        const jobs = files.filter(f => f.endsWith('.fio'));
        res.json({ jobs });
    } catch (err) {
        res.status(500).json({ error: err.message });
    }
});

// ==================== NFS ====================

// Mount NFS
app.post('/api/nfs/mount', async (req, res) => {
    const {
        server,
        exportPath,
        mountPoint = '/mnt/nfs-test',
        nconnect = 1,
        noatime = false,
        rsize = 1048576,
        wsize = 1048576,
        nfsVersion = '4.1',
        async = true
    } = req.body;

    if (!server || !exportPath) {
        return res.status(400).json({ error: 'server and exportPath required' });
    }

    try {
        // Create mount point
        await runCommand(`mkdir -p ${mountPoint}`);

        // Unmount if already mounted
        try {
            await runCommand(`mountpoint -q ${mountPoint} && umount ${mountPoint}`);
        } catch (e) { /* not mounted */ }

        // Build mount options
        let opts = `vers=${nfsVersion},rsize=${rsize},wsize=${wsize}`;
        if (nconnect > 1) opts += `,nconnect=${nconnect}`;
        if (noatime) opts += ',noatime';
        if (async) opts += ',async';

        const cmd = `mount -t nfs -o ${opts} ${server}:${exportPath} ${mountPoint}`;
        await runCommand(cmd);

        res.json({ success: true, mountPoint, options: opts });
    } catch (err) {
        res.status(500).json({ error: err.error || err.message, details: err });
    }
});

// Unmount NFS
app.post('/api/nfs/unmount', async (req, res) => {
    const { mountPoint = '/mnt/nfs-test' } = req.body;

    try {
        await runCommand(`sync && umount ${mountPoint}`);
        res.json({ success: true });
    } catch (err) {
        res.status(500).json({ error: err.error || err.message });
    }
});

// Run NFS benchmark
app.post('/api/nfs/benchmark', async (req, res) => {
    const {
        mountPoint = '/mnt/nfs-test',
        jobFile = 'nfs-sequential.fio',
        runtime = 60
    } = req.body;

    try {
        const testDir = `${mountPoint}/fio-test-${Date.now()}`;
        await runCommand(`mkdir -p ${testDir}`);

        const jobPath = path.join(FIO_JOBS_DIR, jobFile);
        const resultFile = path.join(RESULTS_DIR, `nfs-${Date.now()}.json`);

        const cmd = `MOUNT_POINT=${testDir} fio --output-format=json ${jobPath}`;
        const result = await runCommand(cmd, runtime * 1000 + 60000);

        // Parse and save results
        const fioOutput = JSON.parse(result.stdout);
        await fs.writeFile(resultFile, JSON.stringify(fioOutput, null, 2));

        // Cleanup
        await runCommand(`rm -rf ${testDir}`);

        res.json({
            success: true,
            resultFile,
            summary: extractSummary(fioOutput)
        });
    } catch (err) {
        res.status(500).json({ error: err.error || err.message, details: err });
    }
});

// ==================== S3 ====================

// Mount S3
app.post('/api/s3/mount', async (req, res) => {
    const {
        endpoint,
        bucket,
        accessKey,
        secretKey,
        mountPoint = '/mnt/s3-test',
        mounter = 's3fs',  // s3fs, mountpoint-s3, goofys
        parallelCount = 16,
        multipartSize = 64
    } = req.body;

    if (!endpoint || !bucket || !accessKey || !secretKey) {
        return res.status(400).json({ error: 'endpoint, bucket, accessKey, secretKey required' });
    }

    try {
        await runCommand(`mkdir -p ${mountPoint}`);

        // Unmount if already mounted
        try {
            await runCommand(`mountpoint -q ${mountPoint} && (fusermount -u ${mountPoint} || umount ${mountPoint})`);
        } catch (e) { /* not mounted */ }

        if (mounter === 's3fs') {
            // Create credentials file
            const credFile = `/tmp/.s3fs-creds-${Date.now()}`;
            await fs.writeFile(credFile, `${accessKey}:${secretKey}`, { mode: 0o600 });

            // Pure FlashBlade compatible options
            const cmd = `s3fs ${bucket} ${mountPoint} \
                -o passwd_file=${credFile} \
                -o url=${endpoint} \
                -o use_path_request_style \
                -o allow_other \
                -o parallel_count=${parallelCount} \
                -o multipart_size=${multipartSize} \
                -o max_stat_cache_size=100000 \
                -o stat_cache_expire=30`;

            await runCommand(cmd);
            await runCommand(`rm -f ${credFile}`);

        } else if (mounter === 'mountpoint-s3') {
            const cmd = `AWS_ACCESS_KEY_ID=${accessKey} AWS_SECRET_ACCESS_KEY=${secretKey} \
                mount-s3 ${bucket} ${mountPoint} \
                --endpoint-url ${endpoint} \
                --allow-other`;

            await runCommand(cmd);

        } else if (mounter === 'goofys') {
            const cmd = `AWS_ACCESS_KEY_ID=${accessKey} AWS_SECRET_ACCESS_KEY=${secretKey} \
                goofys --endpoint ${endpoint} ${bucket} ${mountPoint}`;

            await runCommand(cmd);
        }

        res.json({ success: true, mountPoint, mounter });
    } catch (err) {
        res.status(500).json({ error: err.error || err.message, details: err });
    }
});

// Unmount S3
app.post('/api/s3/unmount', async (req, res) => {
    const { mountPoint = '/mnt/s3-test' } = req.body;

    try {
        await runCommand(`sync && (fusermount -u ${mountPoint} || umount ${mountPoint})`);
        res.json({ success: true });
    } catch (err) {
        res.status(500).json({ error: err.error || err.message });
    }
});

// Run S3 benchmark
app.post('/api/s3/benchmark', async (req, res) => {
    const {
        mountPoint = '/mnt/s3-test',
        jobFile = 's3-throughput.fio',
        runtime = 60
    } = req.body;

    try {
        const testDir = `${mountPoint}/fio-test-${Date.now()}`;
        await runCommand(`mkdir -p ${testDir}`);

        const jobPath = path.join(FIO_JOBS_DIR, jobFile);
        const resultFile = path.join(RESULTS_DIR, `s3-${Date.now()}.json`);

        const cmd = `S3_MOUNT_POINT=${testDir} fio --output-format=json ${jobPath}`;
        const result = await runCommand(cmd, runtime * 1000 + 120000);

        const fioOutput = JSON.parse(result.stdout);
        await fs.writeFile(resultFile, JSON.stringify(fioOutput, null, 2));

        await runCommand(`rm -rf ${testDir}`);

        res.json({
            success: true,
            resultFile,
            summary: extractSummary(fioOutput)
        });
    } catch (err) {
        res.status(500).json({ error: err.error || err.message, details: err });
    }
});

// ==================== Block/FC ====================

// List block devices
app.get('/api/block/devices', async (req, res) => {
    try {
        const result = await runCommand('lsblk -J -o NAME,SIZE,TYPE,MOUNTPOINT,TRAN');
        const data = JSON.parse(result.stdout);
        res.json(data);
    } catch (err) {
        res.status(500).json({ error: err.error || err.message });
    }
});

// Run block benchmark
app.post('/api/block/benchmark', async (req, res) => {
    const {
        device,
        pvcMount,
        jobFile = 'block-iops.fio',
        runtime = 60,
        confirmDestructive = false
    } = req.body;

    if (!device && !pvcMount) {
        return res.status(400).json({ error: 'device or pvcMount required' });
    }

    // Safety check for raw device
    if (device && !confirmDestructive) {
        return res.status(400).json({
            error: 'Raw device testing is destructive. Set confirmDestructive=true to proceed.',
            warning: `This will destroy all data on ${device}`
        });
    }

    try {
        const resultFile = path.join(RESULTS_DIR, `block-${Date.now()}.json`);
        let cmd;

        if (device) {
            // Direct device testing
            const jobPath = path.join(FIO_JOBS_DIR, jobFile);
            cmd = `BLOCK_DEVICE=${device} fio --output-format=json ${jobPath}`;
        } else {
            // PVC mount testing - create test file
            const testDir = `${pvcMount}/fio-test-${Date.now()}`;
            await runCommand(`mkdir -p ${testDir}`);

            const testFile = `${testDir}/testfile`;

            // Dynamic fio job for PVC
            const pvcJob = `
[global]
ioengine=libaio
direct=1
time_based
runtime=${runtime}
group_reporting
filename=${testFile}
size=4G

[rand-read-4k]
rw=randread
bs=4k
iodepth=32
stonewall

[rand-write-4k]
rw=randwrite
bs=4k
iodepth=32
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
`;
            const tmpJob = `/tmp/pvc-bench-${Date.now()}.fio`;
            await fs.writeFile(tmpJob, pvcJob);

            cmd = `fio --output-format=json ${tmpJob}`;
        }

        const result = await runCommand(cmd, runtime * 1000 + 120000);
        const fioOutput = JSON.parse(result.stdout);
        await fs.writeFile(resultFile, JSON.stringify(fioOutput, null, 2));

        res.json({
            success: true,
            resultFile,
            summary: extractSummary(fioOutput)
        });
    } catch (err) {
        res.status(500).json({ error: err.error || err.message, details: err });
    }
});

// ==================== Network/MTU ====================

app.post('/api/network/set-mtu', async (req, res) => {
    const { interface: iface, mtu = 9000 } = req.body;

    if (!iface) {
        return res.status(400).json({ error: 'interface required' });
    }

    try {
        await runCommand(`ip link set ${iface} mtu ${mtu}`);
        res.json({ success: true, interface: iface, mtu });
    } catch (err) {
        res.status(500).json({ error: err.error || err.message });
    }
});

app.get('/api/network/interfaces', async (req, res) => {
    try {
        const result = await runCommand('ip -j link show');
        const interfaces = JSON.parse(result.stdout);
        res.json(interfaces);
    } catch (err) {
        res.status(500).json({ error: err.error || err.message });
    }
});

app.post('/api/network/test-mtu', async (req, res) => {
    const { target, mtu = 8972 } = req.body;  // 9000 - 28 for headers

    if (!target) {
        return res.status(400).json({ error: 'target required' });
    }

    try {
        const result = await runCommand(`ping -c 3 -M do -s ${mtu} ${target}`, 15000);
        res.json({
            success: true,
            output: result.stdout,
            mtuSupported: !result.stdout.includes('Frag needed')
        });
    } catch (err) {
        res.json({
            success: false,
            mtuSupported: false,
            error: err.stderr || err.error
        });
    }
});

// ==================== Results ====================

app.get('/api/results', async (req, res) => {
    try {
        const files = await fs.readdir(RESULTS_DIR);
        const results = [];

        for (const file of files) {
            if (file.endsWith('.json')) {
                const stat = await fs.stat(path.join(RESULTS_DIR, file));
                results.push({
                    name: file,
                    timestamp: stat.mtime,
                    size: stat.size
                });
            }
        }

        results.sort((a, b) => b.timestamp - a.timestamp);
        res.json({ results });
    } catch (err) {
        res.status(500).json({ error: err.message });
    }
});

app.get('/api/results/:filename', async (req, res) => {
    try {
        const filePath = path.join(RESULTS_DIR, req.params.filename);
        const content = await fs.readFile(filePath, 'utf8');
        res.json(JSON.parse(content));
    } catch (err) {
        res.status(404).json({ error: 'Result not found' });
    }
});

// ==================== Comparison ====================

app.post('/api/compare/nfs', async (req, res) => {
    const {
        server,
        exportPath,
        mountPoint = '/mnt/nfs-test',
        scenarios = [
            { nconnect: 1, noatime: false, label: 'baseline' },
            { nconnect: 4, noatime: false, label: 'nconnect-4' },
            { nconnect: 8, noatime: true, label: 'nconnect-8-noatime' }
        ],
        runtime = 60
    } = req.body;

    const results = [];

    for (const scenario of scenarios) {
        try {
            // Mount with scenario settings
            await runCommand(`mkdir -p ${mountPoint}`);
            try {
                await runCommand(`mountpoint -q ${mountPoint} && umount ${mountPoint}`);
            } catch (e) { }

            let opts = `vers=4.1,rsize=1048576,wsize=1048576`;
            if (scenario.nconnect > 1) opts += `,nconnect=${scenario.nconnect}`;
            if (scenario.noatime) opts += ',noatime';

            await runCommand(`mount -t nfs -o ${opts} ${server}:${exportPath} ${mountPoint}`);

            // Run benchmark
            const testDir = `${mountPoint}/fio-test-${Date.now()}`;
            await runCommand(`mkdir -p ${testDir}`);

            const cmd = `MOUNT_POINT=${testDir} fio --output-format=json ${FIO_JOBS_DIR}/nfs-sequential.fio`;
            const result = await runCommand(cmd, runtime * 1000 + 60000);

            const fioOutput = JSON.parse(result.stdout);

            results.push({
                scenario: scenario.label,
                nconnect: scenario.nconnect,
                noatime: scenario.noatime,
                summary: extractSummary(fioOutput)
            });

            // Cleanup
            await runCommand(`rm -rf ${testDir}`);
            await runCommand(`umount ${mountPoint}`);

        } catch (err) {
            results.push({
                scenario: scenario.label,
                error: err.error || err.message
            });
        }
    }

    // Save comparison results
    const comparisonFile = path.join(RESULTS_DIR, `comparison-${Date.now()}.json`);
    await fs.writeFile(comparisonFile, JSON.stringify(results, null, 2));

    res.json({ results, comparisonFile });
});

// Extract summary from fio output
function extractSummary(fioOutput) {
    const summary = { jobs: [] };

    if (fioOutput.jobs) {
        for (const job of fioOutput.jobs) {
            summary.jobs.push({
                name: job.jobname,
                read: {
                    bw_kbs: job.read?.bw || 0,
                    bw_mbs: ((job.read?.bw || 0) / 1024).toFixed(2),
                    iops: job.read?.iops || 0,
                    lat_us: job.read?.lat_ns?.mean ? (job.read.lat_ns.mean / 1000).toFixed(2) : 0
                },
                write: {
                    bw_kbs: job.write?.bw || 0,
                    bw_mbs: ((job.write?.bw || 0) / 1024).toFixed(2),
                    iops: job.write?.iops || 0,
                    lat_us: job.write?.lat_ns?.mean ? (job.write.lat_ns.mean / 1000).toFixed(2) : 0
                }
            });
        }
    }

    return summary;
}

// Start server
const PORT = process.env.PORT || 3001;
app.listen(PORT, '0.0.0.0', () => {
    console.log(`Storage Benchmark API running on port ${PORT}`);
    console.log(`FIO jobs directory: ${FIO_JOBS_DIR}`);
    console.log(`Results directory: ${RESULTS_DIR}`);
});
