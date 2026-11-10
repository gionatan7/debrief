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

const js = javascriptLanguage.parser.configure({ dialect: 'jsx' });
const parsers = new Map([
    ['js', js], ['jsx', js], ['mjs', js], ['cjs', js],
    ['css', cssLanguage.parser], ['html', htmlLanguage.parser], ['htm', htmlLanguage.parser],
    ['java', javaLanguage.parser], ['py', pythonLanguage.parser],
    ['xml', xmlLanguage.parser], ['svg', xmlLanguage.parser],
]);
/** Uses actual emitted JS for TypeScript; other supported languages retain physical code lines. */
export const countBuildLines = (path: string, input: string): number => {
    if (!input) return 0;
    const extension = path.split('.').at(-1)?.toLowerCase() ?? '';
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
    return (stripped + source.slice(cursor)).split('\n').filter(line => line.trim()).length;
};

Object.assign(globalThis, { debriefBuildLineCount: countBuildLines });
