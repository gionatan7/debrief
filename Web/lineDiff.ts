// Aligns source files by lines before refining small replacement blocks.
import { Change, diff } from '@codemirror/merge';
import { diffLines } from 'diff';

/** Keeps distant edits separate without expensive character diffing across a whole file. */
export const lineDiff = (original: string, modified: string): readonly Change[] => {
    const parts = diffLines(original, modified, { timeout: 100 });
    if (!parts) return [new Change(0, original.length, 0, modified.length)];
    const blocks: Change[] = [];
    let fromA = 0;
    let fromB = 0;
    for (const part of parts) {
        const length = part.value.length;
        if (!part.added && !part.removed) {
            fromA += length;
            fromB += length;
            continue;
        }
        const toA = fromA + (part.removed ? length : 0);
        const toB = fromB + (part.added ? length : 0);
        const previous = blocks.at(-1);
        if (previous && previous.toA === fromA && previous.toB === fromB) {
            blocks[blocks.length - 1] = new Change(previous.fromA, toA, previous.fromB, toB);
        } else blocks.push(new Change(fromA, toA, fromB, toB));
        fromA = toA;
        fromB = toB;
    }
    return blocks.flatMap(block => {
        if (block.toA - block.fromA + block.toB - block.fromB > 3000) return [block];
        return diff(original.slice(block.fromA, block.toA), modified.slice(block.fromB, block.toB), { scanLimit: 10000, timeout: 10 })
            .map(change => new Change(change.fromA + block.fromA, change.toA + block.fromA, change.fromB + block.fromB, change.toB + block.fromB));
    });
};
