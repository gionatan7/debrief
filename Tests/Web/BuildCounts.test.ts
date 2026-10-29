import { expect, test } from 'bun:test';
import { countBuildChanges } from '../../Web/buildCounts';

test('erases TypeScript declarations and type-only edits using emitted JavaScript', () => {
    expect(countBuildChanges('app.ts', 'export const value: number = 1;', 'export interface Value { value: number }\nexport const value: unknown = 1;')).toEqual({ additions: 0, deletions: 0 });
    expect(countBuildChanges('types.ts', '', 'export interface Value { value: number }')).toEqual({ additions: 0, deletions: 0 });
    expect(countBuildChanges('app.ts', 'const value: number = 1;', 'const value: unknown = 2;')).toEqual({ additions: 1, deletions: 1 });
});

test('keeps comment-shaped strings and regexes, ignoring actual comment edits', () => {
    const source = 'const url = "https://host//path";\nconst pattern = /\\/\\//;\nconst value = 1; /* before */\n';
    expect(countBuildChanges('app.js', source, source.replace('before', 'a much longer comment'))).toEqual({ additions: 0, deletions: 0 });
    expect(countBuildChanges('app.js', source, source.replace('host//path', 'host//changed'))).toEqual({ additions: 1, deletions: 1 });
});

test('handles multiline comments and embedded HTML languages with existing parsers', () => {
    for (const [path, source] of [
        ['App.java', 'class App {\n /* before\n more */\n String url = "https://host";\n}'],
        ['app.css', '.app {\n/* before\n more */\ncolor: red;\n}'],
        ['app.scss', '$color: red; // before\n.app { color: $color; /* before */ }'],
        ['app.html', '<!-- before -->\n<script>/* before */ const url = "https://host";</script>\n<style>/* before */ a {color:red}</style>'],
        ['app.py', '# before\nurl = "https://host/#part"'],
        ['App.swift', '/* before */\nlet url = "https://host" // before'],
    ]) expect(countBuildChanges(path, source, source.replaceAll('before', 'changed comment'))).toEqual({ additions: 0, deletions: 0 });
});

test('reports invalid syntax instead of substituting raw counts', () => {
    expect(() => countBuildChanges('app.ts', '', 'const value: = ;')).toThrow();
    expect(() => countBuildChanges('app.js', '', 'const = ;')).toThrow();
});

test('counts valid defaulted destructuring even when the highlighting parser recovers', () => {
    for (const path of ['app.ts', 'app.js']) {
        const before = 'export const example = ({ signal } = {}) => signal; // before\n';
        expect(countBuildChanges(path, before, before.replace('before', 'changed comment'))).toEqual({ additions: 0, deletions: 0 });
        const after = before + 'export const enabled = true;\n';
        const added = countBuildChanges(path, before, after);
        expect(added.additions - added.deletions).toBe(1);
    }
});
