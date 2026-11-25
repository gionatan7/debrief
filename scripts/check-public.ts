import { execFileSync } from 'node:child_process';
import { lstat, readdir, readFile, readlink } from 'node:fs/promises';
import { homedir } from 'node:os';
import { resolve, relative, join } from 'node:path';
import sparkle from './sparkle.json';

const root = resolve(import.meta.dir, '..');
const [mode, directory, localFlag, ...extra] = process.argv.slice(2);
if (extra.length || (mode !== undefined && (!directory || !['--bundle', '--source'].includes(mode)))
    || (localFlag !== undefined && localFlag !== '--local-identities')) {
    console.error('Usage: bun scripts/check-public.ts [--bundle APP | --source SNAPSHOT] [--local-identities]');
    process.exit(2);
}

const target = directory ? resolve(directory) : root;
const paths = directory ? [target] : [
    'Sources', 'Tests', 'Web', 'Resources', 'scripts', 'skills',
    'Package.swift', 'Package.resolved', 'package.json', 'bun.lock', 'tsconfig.json',
].map(path => join(root, path));
const sparkleLinks = new Map(Object.entries(sparkle.links)
    .map(([name, destination]) => ['Contents/Frameworks/Sparkle.framework/' + name, destination]));

const rules = [
    ['personal home path', /\/(?:Users|home)\/(?!Shared(?:\/|\b))[^/\s"'<>\\\x00]+(?:\/|(?=$|[\s"'<>\x00]))/],
    ['private temporary path', /\/(?:private\/)?var\/folders\//],
    ['private key', /-----BEGIN (?:RSA |EC |OPENSSH |DSA |ENCRYPTED )?PRIVATE KEY-----/],
    ['GitHub credential', /gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{40,}/],
    ['AWS access key', /(?:AKIA|ASIA)[A-Z0-9]{16}/],
    ['API credential', /sk-(?:proj-|ant-)?[A-Za-z0-9_-]{40,}/],
    ['credential in URL', /https?:\/\/[^\s/:]+:[^\s/@]+@/],
] as const;
const privateName = /(?:^|\/)(?:\.git|\.DS_Store|__MACOSX|LocalData|node_modules|\.env(?:\.[^/]*)?|\._[^/]+|[^/]+\.(?:dSYM|log|trace|profraw|p12|pfx|mobileprovision))(?:\/|$)/i;
const localPaths = [...new Set([root, homedir()].flatMap(path => [path, encodeURI(path)]))];
const normalize = (s: string) => s.normalize('NFC').toLowerCase();
const localIdentities = new Set<string>();
if (localFlag) {
    for (const [command, args] of [
        ['id', ['-un']], ['id', ['-F']], ['hostname', []],
        ['scutil', ['--get', 'ComputerName']], ['scutil', ['--get', 'LocalHostName']],
        ['git', ['config', 'user.name']], ['git', ['config', 'user.email']],
    ] as const) {
        try {
            const marker = execFileSync(command, args, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim();
            if (marker.length >= 4) localIdentities.add(normalize(marker));
        } catch {
            if (command === 'id' && args[0] === '-un') {
                console.error('Could not read the local login marker.');
                process.exit(1);
            }
        }
    }
}

const publicIdentifiers = [
    'dev.gionatan.debrief.navigation',
    'dev.gionatan.debrief',
    'Copyright © 2026 Gionatan',
    'https://github.com/gionatan7/debrief',
];

const reasons = (value: string, allowPublic = false) => {
    const hits = rules.filter(([, pattern]) => pattern.test(value)).map(([reason]) => String(reason));
    if (localPaths.some(path => value.includes(path))) hits.push('local build or home path');
    if (localIdentities.size) {
        const candidate = allowPublic
            ? publicIdentifiers.reduce((text, identifier) => text.replaceAll(identifier, ''), value)
            : value;
        const normalized = normalize(candidate);
        if ([...localIdentities].some(marker => normalized.includes(marker))) hits.push('local identity marker');
    }
    return hits;
};

let failures = 0;
let files = 0;
const walk = async (path: string): Promise<void> => {
    const name = relative(target, path) || '.';
    const nameHits = reasons(name);
    const report = (reason: string) => {
        console.error((nameHits.length ? '[redacted path]' : name) + ': ' + reason);
        failures++;
    };
    for (const hit of nameHits) report(hit);
    if (name.includes('\\') || /[\u0000-\u001f\u007f]/.test(name) || privateName.test(name)) {
        report('unexpected private or invalid entry');
        return;
    }

    const entry = await lstat(path);
    if (entry.isDirectory()) {
        for (const child of await readdir(path)) await walk(join(path, child));
    } else if (entry.isFile()) {
        files++;
        const bytes = await readFile(path);
        const utf8 = bytes.toString('utf8');
        const even = bytes.subarray(0, bytes.length - bytes.length % 2);
        const inputs = [utf8, utf8.replaceAll('\0', ''), even.toString('utf16le'), Buffer.from(even).swap16().toString('utf16le')];
        for (const hit of new Set(inputs.flatMap(input => reasons(input, true)))) report(hit);
    } else if (mode !== '--bundle' || !entry.isSymbolicLink() || await readlink(path) !== sparkleLinks.get(name)) {
        report('unexpected symlink or special file');
    }
};

try {
    for (const path of paths) await walk(path);
    if (!files) throw new Error('No files to inspect');
    console.log('Public-source privacy check inspected ' + files + ' files.');
    process.exitCode = failures ? 1 : 0;
} catch {
    console.error('Privacy check could not inspect the complete input.');
    process.exitCode = 1;
}
