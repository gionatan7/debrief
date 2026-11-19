import { Marked } from 'marked';
import { attachMarkdownFolds, compareMarkdown, synchronizeMarkdownScroll } from './markdownDiff';

const escapeHTML = (text: string) => text.replaceAll('&', '&amp;').replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;').replaceAll('"', '&quot;').replaceAll("'", '&#39;');

export const renderMarkdown = (source: string, imageKey?: string): string => {
    let images = 0;
    const parser = new Marked({
        renderer: {
            html: ({ text }) => escapeHTML(text),
            link({ href, title, tokens }) {
                const label = this.parser.parseInline(tokens);
                if (!/^https?:\/\//i.test(href)) return label;
                return `<a href="${escapeHTML(href)}"${title ? ` title="${escapeHTML(title)}"` : ''}>${label}</a>`;
            },
            image({ href, text, title }) {
                const alt = escapeHTML(text);
                if (!imageKey || /^(?:[a-z][a-z\d+.-]*:|\/\/)/i.test(href) || images >= 32) return alt;
                images++;
                const src = `debrief-image://preview${imageKey}?${new URLSearchParams({ path: href })}`;
                return `<img src="${escapeHTML(src)}" alt="${alt}"${title ? ` title="${escapeHTML(title)}"` : ''} loading="lazy">`;
            },
        },
    });
    return parser.parse(source, { async: false });
};

type Preview = {
    sides: { label: string; source: string; imageKey?: string }[];
    palette: { background: string; foreground: string; panel: string; border: string; accent: string; dark: boolean };
    collapseUnchanged: boolean;
};

let disconnectScroll: (() => void) | undefined;
let setFolds: ((collapsed: boolean) => void) | undefined;

export const showMarkdown = ({ sides, palette, collapseUnchanged }: Preview) => {
    const root = document.documentElement.style;
    root.colorScheme = palette.dark ? 'dark' : 'light';
    document.documentElement.toggleAttribute('data-dark', palette.dark);
    for (const [key, value] of Object.entries(palette)) {
        if (typeof value === 'string') root.setProperty(`--${key}`, value);
    }
    disconnectScroll?.();
    disconnectScroll = undefined;
    setFolds = undefined;
    const scrollAreas: HTMLElement[] = [], bodies: HTMLElement[] = [];
    document.getElementById('preview')?.replaceChildren(...sides.map(({ label, source, imageKey }) => {
        const pane = document.createElement('section');
        pane.setAttribute('aria-label', label);
        const header = document.createElement('header');
        header.textContent = label;
        const content = document.createElement('article');
        const body = document.createElement('div');
        body.className = 'markdown-body';
        try { body.innerHTML = renderMarkdown(source, imageKey); }
        catch { body.textContent = 'Couldn’t render Markdown.'; }
        content.append(body);
        const scrollRegion = document.createElement('div');
        scrollRegion.className = 'markdown-scroll-region';
        scrollRegion.append(content);
        scrollAreas.push(content);
        bodies.push(body);
        pane.append(header, scrollRegion);
        return pane;
    }));
    if (scrollAreas.length === 2) {
        const { pairs, unchanged } = compareMarkdown(bodies[0], bodies[1], sides[0].imageKey, sides[1].imageKey);
        setFolds = attachMarkdownFolds(unchanged);
        setFolds(collapseUnchanged);
        disconnectScroll = synchronizeMarkdownScroll([scrollAreas[0], scrollAreas[1]], [bodies[0], bodies[1]], pairs);
    }
};

Object.assign(globalThis, { debriefMarkdown: showMarkdown, debriefCollapseMarkdown: (collapsed: boolean) => setFolds?.(collapsed) });
