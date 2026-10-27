import { EditorView, ViewPlugin, type ViewUpdate } from '@codemirror/view';
import { getChunks } from '@codemirror/merge';

interface Marker {
    top: number;
    height: number;
    position: number;
    kind: 'added' | 'removed' | 'modified';
}

let scrollerID = 0;

/** Adds a compact change overview alongside the editor's wider native scrollbar. */
export const changeOverview = ViewPlugin.fromClass(class {
    private readonly rail = document.createElement('div');
    private readonly canvas = document.createElement('canvas');
    private markers: Marker[] = [];
    private maximum = 0;

    constructor(private readonly view: EditorView) {
        const { rail, canvas } = this;
        rail.className = 'cm-changeOverview';
        rail.tabIndex = 0;
        rail.setAttribute('role', 'scrollbar');
        rail.setAttribute('aria-orientation', 'vertical');
        rail.setAttribute('aria-valuemin', '0');
        if (!view.scrollDOM.id) view.scrollDOM.id = `repo-scroller-${++scrollerID}`;
        rail.setAttribute('aria-controls', view.scrollDOM.id);
        rail.title = 'Changes — click a marker to jump';
        canvas.setAttribute('aria-hidden', 'true');
        rail.append(canvas);
        view.dom.append(rail);
        rail.addEventListener('pointerdown', this.jump);
        rail.addEventListener('keydown', this.keydown);
        view.scrollDOM.addEventListener('scroll', this.scrolled, { passive: true });
        this.measure();
    }

    update(update: ViewUpdate): void {
        if (update.geometryChanged || update.transactions.length ||
            getChunks(update.startState)?.chunks !== getChunks(update.state)?.chunks) this.measure();
    }

    private measure(): void {
        this.view.requestMeasure({
            key: this,
            read: view => {
                const scroller = view.scrollDOM;
                const height = scroller.clientHeight;
                const total = Math.max(scroller.scrollHeight, 1);
                const comparison = getChunks(view.state);
                const padding = view.documentPadding.top;
                const markers = (comparison?.chunks ?? []).map(chunk => {
                    const original = comparison?.side === 'a';
                    const position = Math.min(original ? chunk.fromA : chunk.fromB, view.state.doc.length);
                    const end = Math.min(original ? chunk.endA : chunk.endB, view.state.doc.length);
                    const startBlock = view.lineBlockAt(position);
                    const endBlock = view.lineBlockAt(end);
                    const markerHeight = Math.min(height, Math.max(3, (endBlock.bottom - startBlock.top) / total * height));
                    return {
                        top: Math.max(0, Math.min(height - markerHeight, (padding + startBlock.top) / total * height)),
                        height: markerHeight, position,
                        kind: chunk.fromA === chunk.toA ? 'added' : chunk.fromB === chunk.toB ? 'removed' : 'modified'
                    } satisfies Marker;
                });
                const style = getComputedStyle(view.dom);
                return {
                    height, top: scroller.getBoundingClientRect().top - view.dom.getBoundingClientRect().top,
                    maximum: Math.max(0, total - height), markers,
                    scale: view.dom.ownerDocument.defaultView?.devicePixelRatio ?? 1,
                    colors: {
                        added: style.getPropertyValue('--repo-overview-added').trim(),
                        removed: style.getPropertyValue('--repo-overview-removed').trim(),
                        modified: style.getPropertyValue('--repo-overview-modified').trim()
                    }
                };
            },
            write: geometry => {
                this.markers = geometry.markers;
                this.maximum = geometry.maximum;
                this.rail.style.top = `${geometry.top}px`;
                this.rail.style.height = `${geometry.height}px`;
                this.rail.setAttribute('aria-label', `${geometry.markers.length} changed blocks — scroll or click to navigate`);
                this.rail.setAttribute('aria-valuemax', String(geometry.maximum));
                this.scrolled();
                this.canvas.width = Math.round(8 * geometry.scale);
                this.canvas.height = Math.round(geometry.height * geometry.scale);
                const context = this.canvas.getContext('2d');
                if (!context) return;
                context.scale(geometry.scale, geometry.scale);
                for (const marker of geometry.markers) {
                    context.fillStyle = geometry.colors[marker.kind];
                    context.fillRect(1, marker.top, 6, marker.height);
                }
            }
        });
    }

    private scrolled = (): void => {
        this.rail.setAttribute('aria-valuenow', String(Math.round(this.view.scrollDOM.scrollTop)));
    };

    private jump = (event: PointerEvent): void => {
        if (event.button !== 0) return;
        event.preventDefault();
        this.rail.focus({ preventScroll: true });
        const rect = this.rail.getBoundingClientRect();
        const y = event.clientY - rect.top;
        const marker = this.markers.find(mark => y >= mark.top - 3 && y <= mark.top + mark.height + 3);
        if (marker) {
            this.view.dispatch({ selection: { anchor: marker.position }, effects: EditorView.scrollIntoView(marker.position, { y: 'center' }) });
        } else {
            this.view.scrollDOM.scrollTop = y / Math.max(1, rect.height) * this.view.scrollDOM.scrollHeight - rect.height / 2;
        }
    };

    private keydown = (event: KeyboardEvent): void => {
        const scroller = this.view.scrollDOM;
        const targets: Record<string, number> = {
            ArrowUp: scroller.scrollTop - 40, ArrowDown: scroller.scrollTop + 40,
            PageUp: scroller.scrollTop - scroller.clientHeight, PageDown: scroller.scrollTop + scroller.clientHeight,
            Home: 0, End: this.maximum
        };
        const target = targets[event.key];
        if (target === undefined) return;
        event.preventDefault();
        scroller.scrollTop = target;
    };

    destroy(): void {
        this.view.scrollDOM.removeEventListener('scroll', this.scrolled);
        this.rail.removeEventListener('pointerdown', this.jump);
        this.rail.removeEventListener('keydown', this.keydown);
        this.rail.remove();
    }
});
