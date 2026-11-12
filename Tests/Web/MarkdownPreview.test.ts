import { expect, test } from 'bun:test';
import { renderMarkdown } from '../../Web/markdown';

test('renders headings, tables, and repository images', () => {
    const html = renderMarkdown('# Before\n\n| A | B |\n|---|---|\n| 1 | 2 |\n\n![Logo](../images/logo.svg)', '/before');
    expect(html).toContain('<h1>Before</h1>');
    expect(html).toContain('<table>');
    expect(html).toContain('src="debrief-image://preview/before?path=..%2Fimages%2Flogo.svg" alt="Logo"');
});

test('keeps raw HTML and remote images from loading', () => {
    const html = renderMarkdown('<img src="https://example.invalid/image.png">\n\n![Badge](https://example.invalid/badge.svg)', '/before');
    expect(html).toContain('&lt;img');
    expect(html).toContain('Badge');
    expect(html).not.toContain('<img');
});
