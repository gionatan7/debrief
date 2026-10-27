import { EditorView } from '@codemirror/view';
import { HighlightStyle, syntaxHighlighting } from '@codemirror/language';
import { tags } from '@lezer/highlight';
import type { Extension } from '@codemirror/state';
import palettes from '../Sources/Debrief/Resources/themes.json';

export type ThemeName = keyof typeof palettes | 'system';
const appearances = new Map<string, Extension>();

/** Uses the same palette as the native window; Cobalt2 colors come from the installed VS Code theme. */
export const themePalette = (name: ThemeName, dark: boolean) => palettes[name === 'system' ? (dark ? 'dark' : 'light') : name];

/** Reuses immutable theme extensions so switching files cannot accumulate new stylesheets. */
export const editorAppearance = (name: ThemeName, dark: boolean, path: string): Extension => {
    const p = themePalette(name, dark);
    const extension = path.split('.').pop()?.toLowerCase() ?? '';
    const context = ['ts', 'tsx', 'css', 'json'].includes(extension) ? extension : '';
    const key = `${name}:${p.dark}:${context}`;
    const cached = appearances.get(key);
    if (cached) return cached;
    const s = p.syntax;
    const cobalt = name === 'cobalt2';
    const highlighting = HighlightStyle.define([
        { tag: tags.keyword, color: cobalt && ['ts', 'tsx'].includes(context) ? '#ffc600' : s.keyword },
        { tag: tags.variableName, color: s.variable },
        { tag: tags.propertyName, color: cobalt && context === 'json' ? '#ffc600' : s.property },
        { tag: [tags.string, tags.regexp], color: cobalt && context === 'json' ? '#e1efff' : s.string },
        { tag: [tags.number, tags.bool, tags.null], color: cobalt && context === 'css' ? '#ffee80' : s.number },
        { tag: [tags.typeName, tags.className], color: s.type },
        { tag: [tags.function(tags.variableName), tags.function(tags.propertyName)], color: s.function },
        { tag: tags.comment, color: s.comment, fontStyle: cobalt ? 'italic' : 'normal' },
        { tag: tags.tagName, color: s.tag },
        { tag: tags.attributeName, color: s.attribute },
        { tag: tags.punctuation, color: s.punctuation },
        { tag: tags.operator, color: s.operator },
        { tag: tags.heading, color: s.heading, fontWeight: '600' },
        { tag: tags.link, color: s.link },
        { tag: tags.emphasis, fontStyle: 'italic' },
        { tag: tags.strong, fontWeight: '600' }
    ]);
    const appearance = [syntaxHighlighting(highlighting), EditorView.theme({
        '&': {
            height: '100%', backgroundColor: p.background, color: p.foreground,
            '--repo-overview-added': p.overview.added, '--repo-overview-removed': p.overview.removed,
            '--repo-overview-modified': p.overview.modified
        },
        '.cm-scroller': { overflowX: 'auto', overflowY: 'scroll', marginRight: '8px', fontFamily: 'ui-monospace, SFMono-Regular, Menlo, monospace', fontSize: '12px', lineHeight: '1.65' },
        '.cm-scroller::-webkit-scrollbar': { width: '18px', height: '12px' },
        '.cm-scroller::-webkit-scrollbar-track, .cm-scroller::-webkit-scrollbar-corner': { backgroundColor: p.panel },
        '.cm-scroller::-webkit-scrollbar-thumb': { backgroundColor: p.scrollbar, border: `3px solid ${p.panel}`, borderRadius: '6px', minHeight: '30px' },
        '.cm-scroller::-webkit-scrollbar-thumb:hover': { backgroundColor: p.secondary },
        '.cm-changeOverview': { position: 'absolute', right: '0', width: '8px', backgroundColor: p.panel, cursor: 'pointer', zIndex: '5' },
        '.cm-changeOverview canvas': { display: 'block', width: '8px', height: '100%', pointerEvents: 'none' },
        '.cm-changeOverview:focus-visible': { outline: `1px solid ${p.accent}`, outlineOffset: '-1px' },
        '.cm-content': { padding: '10px 0' },
        '.cm-line': { padding: '0 12px' },
        '.cm-gutters': { backgroundColor: p.gutter, color: p.lineNumber, border: 'none' },
        '.cm-lineNumbers .cm-gutterElement': { padding: '0 10px 0 12px', minWidth: '38px' },
        '.cm-noteGutter .cm-gutterElement': { width: '22px' },
        '.cm-blockNote': { width: '17px', height: '17px', padding: '0', border: `1px solid ${p.border}`, borderRadius: '4px', color: p.accent, backgroundColor: p.panel, cursor: 'pointer', font: '11px ui-monospace, monospace' },
        '.cm-blockNote:focus-visible': { outline: `2px solid ${p.accent}` },
        '&.cm-focused': { outline: 'none' },
        '.cm-selectionBackground, &.cm-focused .cm-selectionBackground': { backgroundColor: p.selection },
        '.cm-changedLine': { backgroundColor: p.insertedLine },
        '&.cm-merge-a .cm-changedLine, .cm-deletedChunk': { backgroundColor: p.deletedLine },
        '&.cm-merge-a .cm-changedText, .cm-deletedChunk .cm-deletedText': { background: p.deletedText, textDecoration: 'none' },
        '&.cm-merge-b .cm-changedText, .cm-changedText': { background: p.insertedText, textDecoration: 'none' },
        '.cm-collapsedLines': { background: p.panel, color: p.secondary },
        '.cm-merge-revert': { display: 'none' },
        '.cm-panels, .cm-tooltip': { backgroundColor: p.panel, color: p.foreground, borderColor: p.border }
    }, { dark: p.dark })];
    appearances.set(key, appearance);
    return appearance;
};
