import { diffArrays, diffWordsWithSpace } from 'diff';

type Side = 'added' | 'removed';
type BlockPair = [HTMLElement, HTMLElement];
type ScrollAnchor = [number, number];
type TextRange = [number, number];

const blocksIn = (body: HTMLElement) => Array.from(body.children).flatMap(element =>
    element.matches('ol, ul') ? Array.from(element.children) as HTMLElement[] : [element as HTMLElement]);

const blockKey = (block: HTMLElement, imageKey?: string) => {
    let html = block.outerHTML;
    if (imageKey) html = html.replaceAll(`debrief-image://preview${imageKey}?`, 'debrief-image://preview?');
    const list = block.parentElement;
    if (block.matches('li') && list) html = `${list.tagName}:${list.getAttribute('start') ?? ''}:${html}`;
    return block.matches('pre') || block.querySelector('pre') ? html : html.replace(/[ \t\r\n]+/g, ' ');
};

const markWords = (block: HTMLElement, ranges: TextRange[], side: Side) => {
    if (!ranges.length) return;
    const walker = document.createTreeWalker(block, NodeFilter.SHOW_TEXT);
    const nodes: Text[] = [];
    for (let node = walker.nextNode(); node; node = walker.nextNode()) nodes.push(node as Text);

    let offset = 0, rangeIndex = 0;
    for (const node of nodes) {
        const end = offset + node.length;
        if (ranges[rangeIndex][0] >= end) {
            offset = end;
            continue;
        }
        const replacement = document.createDocumentFragment();
        let cursor = 0;
        while (rangeIndex < ranges.length && ranges[rangeIndex][0] < end) {
            const [start, stop] = ranges[rangeIndex];
            const from = Math.max(0, start - offset);
            const to = Math.min(node.length, stop - offset);
            const mark = document.createElement('mark');
            mark.dataset.wordChange = side;
            mark.textContent = node.data.slice(from, to);
            replacement.append(node.data.slice(cursor, from), mark);
            cursor = to;
            if (stop > end) break;
            rangeIndex++;
        }
        if (cursor > 0) {
            replacement.append(node.data.slice(cursor));
            node.replaceWith(replacement);
        }
        offset = end;
        if (rangeIndex === ranges.length) break;
    }
};

const compareWords = (before: HTMLElement, after: HTMLElement): boolean => {
    if (before.tagName !== after.tagName || !before.matches('p, li, h1, h2, h3, h4, h5, h6')) return false;
    if (before.querySelector('ul, ol, pre, table') || after.querySelector('ul, ol, pre, table')) return false;
    const oldText = before.textContent ?? '';
    const newText = after.textContent ?? '';
    if (oldText === newText) return true;
    if (oldText.length + newText.length > 8000) return false;
    const parts = diffWordsWithSpace(oldText, newText, { timeout: 12, maxEditLength: 160 });
    if (!parts) return false;
    const shared = parts.reduce((count, part) => count + (!part.added && !part.removed ? part.value.trim().length : 0), 0);
    if (shared === 0 || shared < Math.min(oldText.trim().length, newText.trim().length) * 0.35) return false;

    const removed: TextRange[] = [], added: TextRange[] = [];
    let oldOffset = 0, newOffset = 0;
    for (const part of parts) {
        const length = part.value.length;
        if (part.removed && part.value.trim()) removed.push([oldOffset, oldOffset + length]);
        if (part.added && part.value.trim()) added.push([newOffset, newOffset + length]);
        if (!part.added) oldOffset += length;
        if (!part.removed) newOffset += length;
    }
    markWords(before, removed, 'removed');
    markWords(after, added, 'added');
    return true;
};

export const compareMarkdown = (before: HTMLElement, after: HTMLElement, beforeKey?: string, afterKey?: string) => {
    const oldBlocks = blocksIn(before), newBlocks = blocksIn(after);
    const parts = diffArrays(oldBlocks.map(block => blockKey(block, beforeKey)),
        newBlocks.map(block => blockKey(block, afterKey)), { timeout: 100 });
    const pairs: BlockPair[] = [];
    const unchanged: BlockPair[][] = [];
    if (!parts) return { pairs, unchanged };
    let removed: HTMLElement[] = [], added: HTMLElement[] = [];
    let oldIndex = 0, newIndex = 0;
    const wordDeadline = performance.now() + 80;
    const finishChange = () => {
        for (const block of removed) block.dataset.blockChange = 'removed';
        for (const block of added) block.dataset.blockChange = 'added';
        if (removed.length === added.length) {
            for (let index = 0; index < removed.length && performance.now() < wordDeadline; index++) {
                if (compareWords(removed[index], added[index])) pairs.push([removed[index], added[index]]);
            }
        }
        removed = [];
        added = [];
    };
    for (const part of parts) {
        if (part.removed) {
            removed = oldBlocks.slice(oldIndex, oldIndex + part.value.length);
            oldIndex += part.value.length;
        } else if (part.added) {
            added = newBlocks.slice(newIndex, newIndex + part.value.length);
            newIndex += part.value.length;
        } else {
            finishChange();
            const run: BlockPair[] = [];
            for (let index = 0; index < part.value.length; index++) {
                const pair: BlockPair = [oldBlocks[oldIndex++], newBlocks[newIndex++]];
                pairs.push(pair);
                run.push(pair);
            }
            unchanged.push(run);
        }
    }
    finishChange();
    return { pairs, unchanged };
};

export const attachMarkdownFolds = (unchanged: BlockPair[][]) => {
    const folds: ((collapsed: boolean) => void)[] = [];
    const numberedLists = new Set<HTMLOListElement>();
    const addFold = (pairs: BlockPair[]) => {
        const panes = ([0, 1] as const).map(side => {
            const blocks = pairs.map(pair => pair[side]);
            for (const block of blocks) {
                const list = block.parentElement;
                if (!(list instanceof HTMLOListElement) || numberedLists.has(list)) continue;
                // Hidden items and the placeholder would otherwise change the visible list numbers.
                let number = list.start;
                for (const item of Array.from(list.children) as HTMLLIElement[]) item.value = number++;
                numberedLists.add(list);
            }
            const placeholder = document.createElement(blocks[0].matches('li') ? 'li' : 'div');
            placeholder.className = 'markdown-fold';
            placeholder.hidden = true;
            const button = document.createElement('button');
            button.type = 'button';
            button.textContent = `${blocks.length} unchanged blocks`;
            button.setAttribute('aria-label', `Show ${blocks.length} unchanged blocks`);
            placeholder.append(button);
            blocks[0].before(placeholder);
            return { blocks, placeholder, button };
        });
        const setCollapsed = (collapsed: boolean) => {
            for (const { blocks, placeholder } of panes) {
                for (const block of blocks) block.hidden = collapsed;
                placeholder.hidden = !collapsed;
            }
        };
        for (const { blocks, button } of panes) {
            button.addEventListener('click', () => {
                const moveFocus = document.activeElement === button;
                setCollapsed(false);
                if (moveFocus) {
                    blocks[0].tabIndex = -1;
                    blocks[0].focus({ preventScroll: true });
                }
            });
        }
        folds.push(setCollapsed);
    };

    for (const run of unchanged) {
        let start = 0;
        for (let end = 0; end <= run.length; end++) {
            // The same image URL can point to different bytes in the two revisions.
            if (end < run.length && !run[end].some(block => block.querySelector('img'))) continue;
            if (end - start >= 8) addFold(run.slice(start + 2, end - 2));
            start = end + 1;
        }
    }
    return (collapsed: boolean) => {
        for (const fold of folds) fold(collapsed);
    };
};

export const matchingScrollPosition = (position: number, anchors: ScrollAnchor[], side: 0 | 1): number => {
    if (position <= 0) return 0;
    let low = 0, high = anchors.length - 1;
    while (high - low > 1) {
        const middle = Math.floor((low + high) / 2);
        if (anchors[middle][side] <= position) low = middle;
        else high = middle;
    }
    const start = anchors[low], end = anchors[high], other = side === 0 ? 1 : 0;
    const fraction = Math.min(1, (position - start[side]) / (end[side] - start[side]));
    return start[other] + fraction * (end[other] - start[other]);
};

const attachChangeOverview = (scroller: HTMLElement, changes: HTMLElement[]) => {
    const rail = document.createElement('div');
    rail.className = 'markdown-change-overview';
    scroller.after(rail);
    const markers = changes.map((block, index) => {
        const marker = document.createElement('button');
        const kind = block.dataset.blockChange === 'added' ? 'Added' : 'Removed';
        marker.type = 'button';
        marker.dataset.change = block.dataset.blockChange;
        marker.title = `${kind} block ${index + 1} of ${changes.length}`;
        marker.setAttribute('aria-label', marker.title);
        marker.addEventListener('click', () => {
            const bounds = block.getBoundingClientRect();
            const centerOffset = Math.max(0, (scroller.clientHeight - bounds.height) / 2);
            scroller.scrollTop += bounds.top - scroller.getBoundingClientRect().top - centerOffset;
        });
        rail.append(marker);
        return marker;
    });

    return () => {
        const height = scroller.clientHeight;
        const total = Math.max(scroller.scrollHeight, 1);
        const origin = scroller.getBoundingClientRect().top - scroller.scrollTop;
        const geometry = changes.map(block => {
            const bounds = block.getBoundingClientRect();
            const size = Math.min(height, Math.max(3, bounds.height / total * height));
            const top = (bounds.top - origin) / total * height;
            return { top: Math.max(0, Math.min(height - size, top)), size };
        });
        for (const [index, { top, size }] of geometry.entries()) {
            markers[index].style.top = `${top}px`;
            markers[index].style.height = `${size}px`;
        }
    };
};

export const synchronizeMarkdownScroll = (panes: [HTMLElement, HTMLElement], bodies: [HTMLElement, HTMLElement], pairs: BlockPair[]) => {
    let anchors: ScrollAnchor[] | undefined;
    const measure = (): ScrollAnchor[] => {
        const [before, after] = panes;
        const beforeMax = before.scrollHeight - before.clientHeight;
        const afterMax = after.scrollHeight - after.clientHeight;
        const beforeOrigin = before.getBoundingClientRect().top - before.scrollTop;
        const afterOrigin = after.getBoundingClientRect().top - after.scrollTop;
        const points: ScrollAnchor[] = [[0, 0]];
        for (const [oldBlock, newBlock] of pairs) {
            if (oldBlock.hidden || newBlock.hidden) continue;
            const x = oldBlock.getBoundingClientRect().top - beforeOrigin;
            const y = newBlock.getBoundingClientRect().top - afterOrigin;
            const [lastX, lastY] = points[points.length - 1];
            if (x > lastX && x < beforeMax && y > lastY && y < afterMax) points.push([x, y]);
        }
        points.push([beforeMax, afterMax]);
        return points;
    };
    const changes = bodies.map(body => Array.from(body.querySelectorAll<HTMLElement>('[data-block-change]')));
    const updateOverviews = changes.some(blocks => blocks.length > 0)
        ? panes.map((pane, side) => attachChangeOverview(pane, changes[side]))
        : [];
    const observer = new ResizeObserver(() => {
        anchors = undefined;
        for (const update of updateOverviews) update();
    });
    for (const element of [...panes, ...bodies]) observer.observe(element);
    const syncedPositions = new WeakMap<HTMLElement, number>();
    const sync = (side: 0 | 1) => {
        const source = panes[side], target = panes[side === 0 ? 1 : 0];
        const syncedPosition = syncedPositions.get(source);
        syncedPositions.delete(source);
        if (syncedPosition !== undefined && Math.abs(syncedPosition - source.scrollTop) < 1) return;
        if (source.scrollHeight <= source.clientHeight) return;
        anchors ??= measure();
        const position = matchingScrollPosition(source.scrollTop, anchors, side);
        if (Math.abs(target.scrollTop - position) < 1) return;
        target.scrollTop = position;
        syncedPositions.set(target, target.scrollTop);
    };
    panes[0].addEventListener('scroll', () => sync(0), { passive: true });
    panes[1].addEventListener('scroll', () => sync(1), { passive: true });
    return () => observer.disconnect();
};
