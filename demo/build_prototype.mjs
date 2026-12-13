import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { demoData } from './prepare.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const template = fs.readFileSync(path.join(__dirname, 'prototype.template.html'), 'utf8');
const data = JSON.stringify(demoData());
const out = template.replace('__DATA__', data);
fs.writeFileSync(path.join(__dirname, 'prototype.html'), out);
console.log('demo/prototype.html written');
