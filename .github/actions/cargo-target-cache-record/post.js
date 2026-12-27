const { spawnSync } = require('child_process');
const path = require('path');

const slot = process.env.INPUT_SLOT || '';
if (slot) {
  const script = path.join(__dirname, '..', 'cargo-target-cache', 'mtimes.sh');
  spawnSync('bash', [script, 'record', slot, process.env.INPUT_REPO || '.'], { stdio: 'inherit' });
}
