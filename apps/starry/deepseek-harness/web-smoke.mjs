import assert from 'node:assert/strict';
import { execFile, spawn } from 'node:child_process';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { promisify } from 'node:util';

async function waitForLoginUrl(server) {
    const lines = createInterface({ input: server.stdout });
    // TCG may take several minutes to load the profile. Preserve early exit diagnostics.
    let expired = false;
    const timeout = setTimeout(() => {
        expired = true;
        lines.close();
    }, 1_500_000);
    try {
        for await (const line of lines) {
            const match = /^dsh web: (http:\/\/127\.0\.0\.1:\d+\/\?token=\S+)$/.exec(line);
            if (match) return new URL(match[1]);
            if (!line.includes('token=')) console.log(line);
        }
        if (expired) throw new Error('Timed out after 1500s waiting for DSH Web login URL');
        throw new Error(`DSH Web stdout closed before login (exit=${server.exitCode}, signal=${server.signalCode})`);
    } finally {
        clearTimeout(timeout);
        lines.close();
        server.stdout.resume();
    }
}

async function checkWeb(loginUrl) {
    // Avoid printing the one-time URL or the session cookie to the console.
    console.log('DSH Web: exchanging login token');
    const exchange = await fetch(loginUrl, {
        redirect: 'manual',
        headers: { connection: 'close' },
        signal: AbortSignal.timeout(120_000),
    });
    assert.equal(exchange.status, 303, 'login token exchange status');
    const cookie = exchange.headers.get('set-cookie')?.split(';')[0];
    assert.ok(cookie, 'DSH must issue a session cookie');
    await exchange.body?.cancel();

    console.log('DSH Web: fetching authenticated index');
    const index = await fetch(loginUrl.origin, {
        headers: { cookie, connection: 'close' },
        signal: AbortSignal.timeout(120_000),
    });
    assert.equal(index.status, 200, 'authenticated Web UI status');
    const script = /<script\b[^>]*\ssrc="(\.\/assets\/[^"]+\.js)"/.exec(await index.text());
    assert.ok(script, 'Web UI HTML must reference its bundled script');

    const assetUrl = new URL(script[1], loginUrl.origin);
    assert.equal(assetUrl.origin, loginUrl.origin, 'Web UI bundle must be served by DSH');
    const expected = await readFile(new URL(
        './node_modules/@deepseek-ai/dsh-web-frontend/dist/' + script[1], import.meta.url,
    ));
    assert.ok(expected.length > 0, 'Web UI bundle must not be empty');
    // Drain the socket immediately. Comparing against disk after receiving
    // headers can stall the response when guest file I/O is slow under TCG.
    console.log('DSH Web: downloading', expected.length, 'bytes');
    const controller = new AbortController();
    let offset = 0;
    const idle = setTimeout(() => {
        controller.abort(new Error(`Web UI bundle stalled at ${offset}/${expected.length} bytes`));
    }, 120_000);
    try {
        const asset = await fetch(assetUrl, {
            headers: { cookie, connection: 'close' },
            signal: controller.signal,
        });
        assert.equal(asset.status, 200, 'Web UI bundle status');
        assert.match(asset.headers.get('content-type') ?? '', /javascript/, 'Web UI bundle MIME type');
        idle.refresh();
        for await (const chunk of asset.body) {
            idle.refresh();
            assert.ok(expected.subarray(offset, offset + chunk.length).equals(chunk), 'invalid bundle bytes');
            offset += chunk.length;
        }
    } finally {
        clearTimeout(idle);
    }
    assert.equal(offset, expected.length, 'incomplete Web UI bundle');
}

async function main() {
    const dshHome = await mkdtemp(join(tmpdir(), 'dsh-smoke-'));
    try {
        const { stdout } = await promisify(execFile)(
            'bash',
            ['-c', '[[ -n "$BASH_VERSION" ]] && pwd -P'],
            { cwd: dshHome, timeout: 15_000 },
        );
        assert.equal(stdout.trim(), dshHome, 'Bash must run in the requested workspace');

        console.log('DSH Web: starting server');
        const server = spawn('dsh', ['web', '--no-open', '--host', '127.0.0.1', '--port', '0'], {
            env: { PATH: process.env.PATH, HOME: dshHome, DSH_HOME: dshHome, DSH_TELEMETRY_DISABLED: '1' },
            stdio: ['ignore', 'pipe', 'inherit'],
        });
        const closed = new Promise((resolve) => server.once('close', resolve));
        server.on('error', (error) => console.error(error));
        try {
            await checkWeb(await waitForLoginUrl(server));
        } finally {
            server.kill('SIGKILL');
            await closed;
        }
    } finally {
        await rm(dshHome, { recursive: true, force: true });
    }
}

try {
    await main();
    console.log('DSH_WEB_PASSED');
} catch (error) {
    console.error(error);
    console.error('DSH_WEB_FAILED');
    process.exitCode = 1;
}
