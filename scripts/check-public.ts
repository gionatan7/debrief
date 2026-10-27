import { readdir, readFile } from 'node:fs/promises';
import { resolve, relative, join } from 'node:path';

// Scan distributable inputs, never private review stores, dependency caches, or test output.
const root = resolve(import.meta.dir, '..');
const bundleIndex = process.argv.indexOf('--bundle');
const targets = bundleIndex >= 0
    ? [resolve(process.argv[bundleIndex + 1] ?? '')]
    : ['Sources', 'Tests', 'Web', 'Resources', 'scripts', 'skills', 'Package.swift', 'package.json', 'bun.lock', 'tsconfig.json'].map(path => join(root, path));
const rules = [
    ['personal home path', /\/Users\/(?!Shared(?:\/|\b))[^/\s"'<>]+\//],
    ['private key', /-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----/],
    ['GitHub credential', /gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{40,}/],
    ['AWS access key', /AKIA[A-Z0-9]{16}/],
    ['API credential', /sk-(?:proj-|ant-)?[A-Za-z0-9_-]{40,}/],
] as const;
let failures = 0;
const scan = async (path: string): Promise<void> => {
    const entries = await readdir(path, { withFileTypes: true }).catch(() => null);
    if (entries) {
        for (const entry of entries) {
            if (entry.isSymbolicLink()) continue;
            await scan(join(path, entry.name));
        }
        return;
    }
    const data = await readFile(path);
    const text = data.toString('latin1');
    for (const [name, expression] of rules) {
        if (!expression.test(text)) continue;
        // Report the location, without repeating a possible secret into CI logs.
        process.stderr.write(`${relative(root, path)}: ${name}\n`);
        failures += 1;
    }
};
for (const path of targets) await scan(path);
if (failures) process.exit(1);
process.stdout.write('Public-source privacy checks passed.\n');
