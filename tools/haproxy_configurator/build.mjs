#!/usr/bin/env node
// Builds the self-contained haproxy_configurator_<version>.html from src.html.
//
//  - <i class="fa-solid fa-NAME ..."> placeholders become inline SVG (Font Awesome Free, CC BY 4.0)
//  - Tailwind utility classes used anywhere in the file are compiled to static CSS and inlined
//  Result: one HTML file with zero external requests (works offline / on isolated admin networks).
//
// Requirements (build machine only, not for using the page):
//   npm install tailwindcss@4 @fortawesome/fontawesome-free@7
// Usage:
//   node build.mjs <version> [node_modules dir]
//   e.g. node build.mjs 2.1
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath, pathToFileURL } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const version = process.argv[2];
if (!/^\d+\.\d+$/.test(version || '')) {
  console.error('usage: node build.mjs <version, e.g. 2.1> [node_modules dir]');
  process.exit(2);
}
const modulesDir = path.resolve(process.argv[3] || path.join(here, 'node_modules'));
const require = createRequire(path.join(modulesDir, 'noop.js'));
const twDir = path.dirname(require.resolve('tailwindcss/package.json'));
const faDir = path.dirname(require.resolve('@fortawesome/fontawesome-free/package.json'));
const twMod = await import(pathToFileURL(require.resolve('tailwindcss')).href);
const compile = twMod.compile ?? twMod.default.compile;

let html = fs.readFileSync(path.join(here, 'src.html'), 'utf8');

// 1. Icons -> inline SVG
const iconRe = /<i class="fa-(solid|regular) fa-([a-z0-9-]+)((?: [^"]*)?)"((?: id="[^"]*")?)><\/i>/g;
const used = new Set();
html = html.replace(iconRe, (_, style, name, extra, id) => {
  const file = path.join(faDir, 'svgs', style, `${name}.svg`);
  if (!fs.existsSync(file)) throw new Error(`icon not found: ${style}/${name}`);
  const svg = fs.readFileSync(file, 'utf8');
  const viewBox = /viewBox="([^"]+)"/.exec(svg)[1];
  const paths = [...svg.matchAll(/<path[^>]*\sd="([^"]+)"/g)].map(m => `<path d="${m[1]}"/>`).join('');
  if (!paths) throw new Error(`no path in icon ${style}/${name}`);
  used.add(`${style}/${name}`);
  return `<svg class="icon${extra}"${id} viewBox="${viewBox}" aria-hidden="true">${paths}</svg>`;
});
if (/fa-(solid|regular)/.test(html)) throw new Error('unconverted Font Awesome reference left in src.html');

// 2. Tailwind: every token in the file is a candidate; Tailwind ignores the ones that are not utilities
const candidates = new Set();
for (const tok of html.split(/[\s"`<>{}();,]+/)) {
  if (!tok) continue;
  candidates.add(tok);
  candidates.add(tok.replace(/^'+|'+$/g, ''));
}
const loadStylesheet = async (id, base) => {
  const file = id === 'tailwindcss' ? path.join(twDir, 'index.css') : path.resolve(base, id);
  return { path: file, base: path.dirname(file), content: fs.readFileSync(file, 'utf8') };
};
const compiler = await compile('@import "tailwindcss";', { base: twDir, loadStylesheet });
let css = compiler.build([...candidates]);
css = css.replace(/\/\*[\s\S]*?\*\//g, '').replace(/\n\s*\n/g, '\n').trim();

html = html.replace('/*@@TAILWIND@@*/', `/* Tailwind CSS v${require('tailwindcss/package.json').version} (MIT), compiled */\n${css}`);
html = html.replaceAll('@@VERSION@@', version);
if (/https?:\/\/(?!fontawesome\.com\/license|tailwindcss\.com)/.test(html.replace(/xmlns="http:\/\/www\.w3\.org\/2000\/svg"/g, '')))
  throw new Error('external URL found in output');

const out = path.resolve(here, '..', '..', `haproxy_configurator_${version}.html`);
fs.writeFileSync(out, html);
console.log(`wrote ${out} (${(html.length / 1024).toFixed(1)} KiB, ${used.size} icons, ${css.length} bytes CSS)`);
