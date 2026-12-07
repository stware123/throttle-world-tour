// Super Throttle World build: the game code (game.js, one file, recovered from the live bundle on 7 Dec 2026)
// is minified and wrapped in the page shell (shell_top.html has the head, CSS and screens).
import fs from 'fs';
import { transformSync } from 'esbuild';
const ver = fs.readFileSync('VERSION', 'utf8').trim();
let js = fs.readFileSync('game.js', 'utf8').replace(/var at = "[0-9.]+"/, `var at = "${ver}"`);
const min = transformSync(js, { minify: true, target: 'es2020', legalComments: 'none' }).code;
const html = fs.readFileSync('shell_top.html', 'utf8') + '<script>' + min + '</script>' + fs.readFileSync('shell_bottom.html', 'utf8');
fs.writeFileSync('dist/index.html', html);
console.log('built', ver, (html.length / 1e6).toFixed(2), 'MB');
