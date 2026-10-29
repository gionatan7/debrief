// Build estimates run in a background JavaScriptCore context, without executing repository code.
import ts from 'typescript';
import { javascriptLanguage } from '@codemirror/lang-javascript';
import { cssLanguage } from '@codemirror/lang-css';
import { htmlLanguage } from '@codemirror/lang-html';
import { javaLanguage } from '@codemirror/lang-java';
import { pythonLanguage } from '@codemirror/lang-python';
import { xmlLanguage } from '@codemirror/lang-xml';
import { StringStream } from '@codemirror/language';
import { swift } from '@codemirror/legacy-modes/mode/swift';
import { sCSS as scss } from '@codemirror/legacy-modes/mode/css';
import { diffLines } from 'diff';

const js = javascriptLanguage.parser.configure({ dialect: 'jsx' });
const parsers = new Map([
    ['js', js], ['jsx', js], ['mjs', js], ['cjs', js],
    ['css', cssLanguage.parser], ['html', htmlLanguage.parser], ['htm', htmlLanguage.parser],
    ['java', javaLanguage.parser], ['py', pythonLanguage.parser],
    ['xml', xmlLanguage.parser], ['svg', xmlLanguage.parser],
]);
const cache = new Map<string, string>();
let cacheBytes = 0;

/** Uses actual emitted JS for TypeScript; other supported languages retain physical code lines. */
export const normalizeBuildSource = (path: string, input: string): string => {
    const extension = path.split('.').at(-1)?.toLowerCase() ?? '';
    const key = extension + '\0' + input;
    const cached = cache.get(key);
    if (cached !== undefined) return cached;
    let source = input.replace(/\r\n?/g, '\n');
    let parser = parsers.get(extension);
    if (['ts', 'tsx', 'mts', 'cts'].includes(extension)) {
        const result = ts.transpileModule(source, {
            fileName: path,
            compilerOptions: { target: ts.ScriptTarget.ESNext, module: ts.ModuleKind.ESNext, jsx: ts.JsxEmit.Preserve, removeComments: true },
            reportDiagnostics: true,
        });
        if (result.diagnostics?.some(d => d.category === ts.DiagnosticCategory.Error)) throw new Error('Cannot estimate invalid TypeScript');
        source = result.outputText.replace(/^export \{\};?\s*$/gm, '');
        // The compiler already validated the syntax and removed comments. A second grammar
        // can reject valid emitted JavaScript, including defaulted destructured parameters.
        parser = undefined;
    }
    const ranges: [number, number][] = [];
    if (parser && source) {
        const tree = parser.parse(source);
        let parserError = false;
        tree.iterate({ enter(node) {
            if (node.type.isError) parserError = true;
            if (/comment/i.test(node.name)) { ranges.push([node.from, node.to]); return false; }
        }});
        if (parserError && ['js', 'jsx', 'mjs', 'cjs'].includes(extension)) {
            // Recovery nodes are highlighting limitations, not proof of invalid syntax.
            // Consult the bundled compiler only on this uncommon path, keeping normal JS fast.
            const validation = ts.transpileModule(source, {
                fileName: path,
                compilerOptions: { target: ts.ScriptTarget.ESNext, module: ts.ModuleKind.ESNext, jsx: ts.JsxEmit.Preserve, allowJs: true },
                reportDiagnostics: true,
            });
            if (validation.diagnostics?.some(d => d.category === ts.DiagnosticCategory.Error)) throw new Error('Cannot estimate invalid JavaScript');
        }
    } else if (extension === 'swift' || extension === 'scss') {
        const language = extension === 'swift' ? swift : scss;
        const state = language.startState?.(2);
        let offset = 0;
        for (const line of source.split('\n')) {
            const stream = new StringStream(line, 4, 2);
            while (!stream.eol()) {
                stream.start = stream.pos;
                const style = language.token(stream, state);
                if (stream.pos <= stream.start) throw new Error('Cannot tokenize source');
                if (style?.includes('comment')) ranges.push([offset + stream.start, offset + stream.pos]);
            }
            offset += line.length + 1;
        }
    }
    // Preserve token boundaries and line breaks inside multiline comments and string literals.
    let stripped = '', cursor = 0;
    for (const [start, end] of ranges.sort((a, b) => a[0] - b[0])) {
        if (start < cursor) continue;
        const breaks = source.slice(start, end).match(/\n/g)?.length ?? 0;
        stripped += source.slice(cursor, start) + (breaks ? '\n'.repeat(breaks) : ' ');
        cursor = end;
    }
    const normalized = (stripped + source.slice(cursor)).split('\n').map(line => line.trim()).filter(Boolean).join('\n');
    const bytes = (key.length + normalized.length) * 2;
    if (cache.size >= 128 || cacheBytes + bytes > 8 * 1024 * 1024) { cache.clear(); cacheBytes = 0; }
    if (bytes <= 8 * 1024 * 1024) { cache.set(key, normalized); cacheBytes += bytes; }
    return normalized;
};

/** Compares complete normalized snapshots, so comments spanning a changed block stay classified correctly. */
export const countBuildChanges = (path: string, before: string, after: string, oldPath = path): { additions: number; deletions: number } => {
    const parts = diffLines(normalizeBuildSource(oldPath, before), normalizeBuildSource(path, after), { timeout: 100 });
    if (!parts) throw new Error('Build estimate exceeded the diff time limit');
    let additions = 0, deletions = 0;
    for (const part of parts) {
        if (part.added) additions += part.count;
        if (part.removed) deletions += part.count;
    }
    return { additions, deletions };
};

Object.assign(globalThis, { debriefBuildCounts: countBuildChanges });
