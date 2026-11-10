import { expect, test } from 'bun:test';
import { countBuildLines } from '../../Web/buildCounts';

const delta = (path: string, before: string, after: string) => countBuildLines(path, after) - countBuildLines(path, before);

test('erases TypeScript declarations and type-only edits using emitted JavaScript', () => {
    expect(delta('app.ts', 'export const value: number = 1;', 'export interface Value { value: number }\nexport const value: unknown = 1;')).toBe(0);
    expect(countBuildLines('types.ts', 'export interface Value { value: number }')).toBe(0);
    expect(delta('app.ts', 'const value: number = 1;', 'const value: unknown = 2;')).toBe(0);
});

test('keeps comment-shaped strings and regexes, ignoring actual comment edits', () => {
    const source = 'const url = "https://host//path";\nconst pattern = /\\/\\//;\nconst value = 1; /* before */\n';
    expect(countBuildLines('app.js', source)).toBe(3);
    expect(delta('app.js', source, source.replace('before', 'a much longer comment'))).toBe(0);
    expect(countBuildLines('app.js', '// just a comment\nconst text = "/* not a comment */";')).toBe(1);
});

test('handles multiline comments and embedded HTML languages with existing parsers', () => {
    for (const [path, source] of [
        ['App.java', 'class App {\n /* before\n more */\n String url = "https://host";\n}'],
        ['app.css', '.app {\n/* before\n more */\ncolor: red;\n}'],
        ['app.scss', '$color: red; // before\n.app { color: $color; /* before */ }'],
        ['app.html', '<!-- before -->\n<script>/* before */ const url = "https://host";</script>\n<style>/* before */ a {color:red}</style>'],
        ['app.py', '# before\nurl = "https://host/#part"'],
        ['App.swift', '/* before */\nlet url = "https://host" // before'],
    ]) expect(delta(path, source, source.replaceAll('before', 'changed comment'))).toBe(0);
});

test('reports invalid syntax instead of substituting raw counts', () => {
    expect(() => countBuildLines('app.ts', 'const value: = ;')).toThrow();
    expect(() => countBuildLines('app.js', 'const = ;')).toThrow();
});

test('counts valid defaulted destructuring even when the highlighting parser recovers', () => {
    for (const path of ['app.ts', 'app.js']) {
        const before = 'export const example = ({ signal } = {}) => signal; // before\n';
        expect(delta(path, before, before.replace('before', 'changed comment'))).toBe(0);
        const after = before + 'export const enabled = true;\n';
        expect(delta(path, before, after)).toBe(1);
        expect(delta(path, after, before)).toBe(-1);
    }
});
