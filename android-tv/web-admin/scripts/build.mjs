import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(__dirname, '..');
const androidTvRoot = path.resolve(root, '..');
const tvWebOnly = process.argv.includes('--tv-web-only');

const targets = tvWebOnly
  ? [path.join(androidTvRoot, 'tv-web', 'src', 'main', 'resources', 'web-admin')]
  : [
      path.join(androidTvRoot, 'tv-web', 'src', 'main', 'resources', 'web-admin'),
      path.join(androidTvRoot, 'app', 'src', 'main', 'assets', 'web-admin'),
    ];

const files = [
  ['index.html', 'index.html'],
  ['styles.css', 'styles.css'],
  ['src/client-logic.mjs', 'client-logic.mjs'],
  ['src/heic.mjs', 'heic.mjs'],
  ['src/app.mjs', 'app.mjs'],
];

for (const targetDir of targets) {
  fs.mkdirSync(targetDir, { recursive: true });
  for (const [srcRel, dstRel] of files) {
    fs.copyFileSync(path.join(root, srcRel), path.join(targetDir, dstRel));
  }
  console.log(`Built web-admin assets -> ${targetDir}`);
}
