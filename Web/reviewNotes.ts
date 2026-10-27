import { GutterMarker, gutter, ViewPlugin, type EditorView, type ViewUpdate } from '@codemirror/view';
import { getChunks } from '@codemirror/merge';
import type { Extension } from '@codemirror/state';

export interface ReviewHint {
    id: string;
    line: number;
    originalLine: number;
    hasExplanation: boolean;
    endLine?: number;
}

/** Reports CSS viewport coordinates, matching the native diff view's local coordinates. */
export const reviewNoteAnchor = (button: HTMLElement): { x: number; y: number; width: number; height: number } => {
    const { x, y, width, height } = button.getBoundingClientRect();
    return { x, y, width, height };
};

class NoteMarker extends GutterMarker {
    constructor(readonly hint: ReviewHint) { super(); }
    eq(other: NoteMarker): boolean { return this.hint.id === other.hint.id && this.hint.hasExplanation === other.hint.hasExplanation; }
    toDOM(): HTMLElement {
        const button = document.createElement('button');
        button.className = 'cm-blockNote';
        button.dataset.blockId = this.hint.id;
        button.textContent = this.hint.hasExplanation ? 'i' : '?';
        button.title = this.hint.hasExplanation ? 'What and why' : 'Missing explanation';
        button.setAttribute('aria-label', button.title);
        button.setAttribute('aria-haspopup', 'dialog');
        let hoverTimer: ReturnType<typeof setTimeout> | undefined;
        button.addEventListener('pointerenter', () => {
            hoverTimer = setTimeout(() => {
                if (button.isConnected) window.webkit.messageHandlers.bridge.postMessage({ type: 'blockHover', blockID: this.hint.id, anchor: reviewNoteAnchor(button) });
            }, 350);
        });
        button.addEventListener('pointerleave', () => {
            clearTimeout(hoverTimer);
            window.webkit.messageHandlers.bridge.postMessage({ type: 'blockHoverEnd' });
        });
        button.addEventListener('click', () => {
            clearTimeout(hoverTimer);
            window.webkit.messageHandlers.bridge.postMessage({ type: 'block', blockID: this.hint.id, anchor: reviewNoteAnchor(button) });
        });
        return button;
    }
}

/** Visible-line gutters expose captured block notes without expanding every explanation in the diff. */
export const reviewNotes = (hints: readonly ReviewHint[]): Extension => {
    if (!hints.length) return [];
    const original = new Map(hints.map(hint => [hint.originalLine, new NoteMarker(hint)]));
    const modified = new Map(hints.map(hint => [hint.line, new NoteMarker(hint)]));
    return [gutter({
        class: 'cm-noteGutter',
        lineMarker: (view, line) => (getChunks(view.state)?.side === 'a' ? original : modified).get(view.state.doc.lineAt(line.from).number) ?? null
    }), ViewPlugin.fromClass(class {
        private lastID: string | undefined;
        private focusedLine: number | undefined;

        constructor(private readonly view: EditorView) {
            view.scrollDOM.addEventListener('scroll', this.scrolled, { passive: true });
            this.measure();
        }

        update(update: ViewUpdate): void {
            if (update.selectionSet) this.focusedLine = update.state.doc.lineAt(update.state.selection.main.head).number;
            if (update.viewportChanged || update.geometryChanged || update.docChanged || update.selectionSet) this.measure();
        }

        private scrolled = (): void => {
            this.focusedLine = undefined;
            this.measure();
        };

        private measure(): void {
            this.view.requestMeasure({
                key: this,
                read: view => {
                    if (getChunks(view.state)?.side === 'a' || !view.scrollDOM.clientHeight) return null;
                    const rect = view.scrollDOM.getBoundingClientRect();
                    const height = Math.max(0, Math.min(view.contentHeight, rect.top + view.scrollDOM.clientHeight * 0.45 - view.documentTop));
                    // With the entire collapsed diff visible, respect explicit navigation instead of sampling blank space.
                    const line = this.focusedLine ?? (view.scrollDOM.scrollHeight <= view.scrollDOM.clientHeight + 1
                        ? view.state.doc.lineAt(view.viewport.from).number
                        : view.state.doc.lineAt(view.lineBlockAtHeight(height).from).number);
                    const distance = (hint: ReviewHint): number => Math.max(hint.line - line, line - (hint.endLine ?? hint.line), 0);
                    return hints.reduce((closest, hint) => distance(hint) < distance(closest) ? hint : closest).id;
                },
                write: id => {
                    if (id && id !== this.lastID) {
                        this.lastID = id;
                        window.webkit.messageHandlers.bridge.postMessage({ type: 'viewportBlock', blockID: id });
                    }
                }
            });
        }

        destroy(): void { this.view.scrollDOM.removeEventListener('scroll', this.scrolled); }
    })];
};
