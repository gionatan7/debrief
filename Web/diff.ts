// Read-only CodeMirror renderer hosted by the native app's single WebKit view.
import { Compartment, EditorState, type Extension } from '@codemirror/state';
import { EditorView, drawSelection, keymap, lineNumbers } from '@codemirror/view';
import { defaultKeymap } from '@codemirror/commands';
import { StreamLanguage } from '@codemirror/language';
import { searchKeymap, highlightSelectionMatches } from '@codemirror/search';
import { MergeView, unifiedMergeView, goToNextChunk, goToPreviousChunk } from '@codemirror/merge';
import { javascript } from '@codemirror/lang-javascript';
import { css } from '@codemirror/lang-css';
import { html } from '@codemirror/lang-html';
import { json } from '@codemirror/lang-json';
import { java } from '@codemirror/lang-java';
import { xml } from '@codemirror/lang-xml';
import { markdown } from '@codemirror/lang-markdown';
import { lineDiff } from './lineDiff';
import { python } from '@codemirror/lang-python';
import { php } from '@codemirror/lang-php';
import { shell } from '@codemirror/legacy-modes/mode/shell';
import { yaml } from '@codemirror/legacy-modes/mode/yaml';
import { properties } from '@codemirror/legacy-modes/mode/properties';
import { swift } from '@codemirror/legacy-modes/mode/swift';
import { editorAppearance, themePalette, type ThemeName } from './themes';
import { changeOverview } from './changeOverview';
import { reviewNotes, type ReviewHint } from './reviewNotes';

interface DiffPayload {
    path: string;
    original: string;
    modified: string;
    unified: boolean;
    wrap: boolean;
    collapseUnchanged: boolean;
    dark: boolean;
    theme: ThemeName;
    changeKind: 'modified' | 'added' | 'deleted';
    hints?: ReviewHint[];
}

declare global {
    interface Window {
        webkit: { messageHandlers: { bridge: { postMessage: (message: { type: string; message?: string; blockID?: string; anchor?: { x: number; y: number; width: number; height: number } }) => void } } };
        debrief: { render: (payload: DiffPayload) => void; navigate: (direction: number) => void; revealLine: (line: number) => void };
    }
}

let merge: MergeView | undefined;
let editor: EditorView | undefined;
let renderedPayload: DiffPayload | undefined;
const unifiedComparison = new Compartment();
const container = document.querySelector<HTMLElement>('#diff')!;

const viewConfiguration = new Compartment();
const languages = new Map<string, Extension>();
let independentHorizontal = false;
window.addEventListener('keydown', (event) => { independentHorizontal = event.altKey; });
window.addEventListener('keyup', (event) => { independentHorizontal = event.altKey; });
window.addEventListener('blur', () => { independentHorizontal = false; });
const readOnlyExtensions: Extension[] = [
    EditorState.readOnly.of(true), EditorView.editable.of(false), lineNumbers(), drawSelection(),
    keymap.of([...searchKeymap, ...defaultKeymap]), highlightSelectionMatches(), changeOverview,
    EditorView.contentAttributes.of({ 'autocapitalize': 'off', 'spellcheck': 'false' })
];

/** Shares language configurations between files instead of rebuilding parsers on every click. */
const languageFor = (path: string): Extension => {
    const extension = path.split('.').pop()?.toLowerCase() ?? '';
    const supported = ['ts', 'tsx', 'js', 'jsx', 'mjs', 'cjs', 'css', 'html', 'htm', 'json', 'java', 'xml', 'svg', 'md', 'markdown', 'py', 'php', 'sh', 'bash', 'zsh', 'yaml', 'yml', 'ini', 'properties', 'swift'];
    const key = supported.includes(extension) ? extension : '';
    const cached = languages.get(key);
    if (cached) return cached;
    let language: Extension;
    if (['ts', 'tsx', 'js', 'jsx', 'mjs', 'cjs'].includes(key)) {
        language = javascript({ typescript: key === 'ts' || key === 'tsx', jsx: key === 'jsx' || key === 'tsx' });
    } else {
        const definitions: Record<string, () => Extension> = {
            css, html, htm: html, json, java, xml, svg: xml, md: markdown, markdown, py: python, php,
            sh: () => StreamLanguage.define(shell), bash: () => StreamLanguage.define(shell), zsh: () => StreamLanguage.define(shell),
            yaml: () => StreamLanguage.define(yaml), yml: () => StreamLanguage.define(yaml),
            ini: () => StreamLanguage.define(properties), properties: () => StreamLanguage.define(properties),
            swift: () => StreamLanguage.define(swift)
        };
        language = definitions[key]?.() ?? [];
    }
    languages.set(key, language);
    return language;
};

/** Keeps option changes in place and creates fresh, viewport-limited views for each file. */
const render = (payload: DiffPayload): void => {
    const wholeFile = payload.changeKind === 'added' || payload.changeKind === 'deleted';
    const collapseUnchanged = payload.collapseUnchanged ? { margin: 4, minSize: 12 } : undefined;
    const diffConfig = { override: lineDiff };
    const unifiedConfig = {
        original: payload.original, mergeControls: false, syntaxHighlightDeletions: true,
        collapseUnchanged, diffConfig
    };
    const language = languageFor(payload.path);
    const hints = payload.changeKind === 'deleted'
        ? payload.hints?.map(hint => ({ ...hint, line: hint.originalLine, endLine: hint.originalLine })) : payload.hints;
    const configuration = [language, editorAppearance(payload.theme, payload.dark, payload.path), payload.wrap ? EditorView.lineWrapping : [], reviewNotes(hints ?? [])];
    const previous = renderedPayload;
    const palette = themePalette(payload.theme, payload.dark);
    document.documentElement.style.colorScheme = palette.dark ? 'dark' : 'light';
    document.documentElement.style.backgroundColor = palette.background;
    document.documentElement.style.color = palette.foreground;
    document.body.style.backgroundColor = palette.background;
    if (previous && editor && previous.changeKind === payload.changeKind && (wholeFile || previous.unified === payload.unified) && previous.path === payload.path &&
        previous.original === payload.original && previous.modified === payload.modified) {
        const optionsChanged = previous.theme !== payload.theme || previous.dark !== payload.dark || previous.wrap !== payload.wrap ||
            JSON.stringify(previous.hints) !== JSON.stringify(payload.hints);
        if (optionsChanged) {
            const effects = viewConfiguration.reconfigure(configuration);
            if (merge) { merge.a.dispatch({ effects }); merge.b.dispatch({ effects }); }
            else editor.dispatch({ effects });
        }
        if (!wholeFile && previous.collapseUnchanged !== payload.collapseUnchanged) {
            if (merge) merge.reconfigure({ collapseUnchanged });
            else editor.dispatch({ effects: unifiedComparison.reconfigure(unifiedMergeView(unifiedConfig)) });
        }
        renderedPayload = payload;
        return;
    }
    if (merge) merge.destroy();
    else editor?.destroy();
    merge = undefined;
    editor = undefined;
    container.replaceChildren();
    const extensions = [...readOnlyExtensions, viewConfiguration.of(configuration)];
    if (wholeFile) {
        editor = new EditorView({
            parent: container, doc: payload.changeKind === 'deleted' ? payload.original : payload.modified,
            extensions
        });
    } else if (payload.unified) {
        editor = new EditorView({
            parent: container, doc: payload.modified,
            extensions: [...extensions, unifiedComparison.of(unifiedMergeView(unifiedConfig))]
        });
    } else {
        merge = new MergeView({
            parent: container,
            a: { doc: payload.original, extensions }, b: { doc: payload.modified, extensions },
            highlightChanges: true, gutter: true, collapseUnchanged, diffConfig
        });
        const { a, b } = merge;
        const positions = new Map([a.scrollDOM, b.scrollDOM].map((scroller) => [scroller, { top: scroller.scrollTop, left: scroller.scrollLeft }]));
        for (const [source, target] of [[a.scrollDOM, b.scrollDOM], [b.scrollDOM, a.scrollDOM]]) {
            source.addEventListener('wheel', (event) => { independentHorizontal = event.altKey; }, { passive: true });
            source.addEventListener('pointerdown', (event) => { independentHorizontal = event.altKey; }, { passive: true });
            source.addEventListener('scroll', () => {
                const previous = positions.get(source)!;
                const top = source.scrollTop, left = source.scrollLeft;
                positions.set(source, { top, left });
                if (top !== previous.top) target.scrollTop = top;
                if (left !== previous.left && !independentHorizontal) target.scrollLeft = left;
                // Record the clamped destination before its queued scroll event, so a shorter pane cannot snap the source back.
                positions.set(target, { top: target.scrollTop, left: target.scrollLeft });
            }, { passive: true });
        }
        editor = merge.b;
    }
    renderedPayload = payload;
};

window.debrief = {
    render,
    revealLine: (line: number): void => {
        if (!editor) return;
        const position = editor.state.doc.line(Math.max(1, Math.min(editor.state.doc.lines, line))).from;
        editor.dispatch({ selection: { anchor: position }, effects: EditorView.scrollIntoView(position, { y: 'center' }) });
    },
    navigate: (direction: number): void => {
        if (!editor) return;
        if (renderedPayload?.changeKind !== 'added' && renderedPayload?.changeKind !== 'deleted') {
            (direction > 0 ? goToNextChunk : goToPreviousChunk)(editor);
        }
        editor.focus();
    }
};
window.addEventListener('error', (event) => {
    window.webkit.messageHandlers.bridge.postMessage({ type: 'error', message: event.message });
});
window.webkit.messageHandlers.bridge.postMessage({ type: 'ready' });
