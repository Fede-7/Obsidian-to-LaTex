#!/bin/sh
# Collega le dipendenze Node dell'immagine al progetto montato in /work.
set -e
cd /work
if [ ! -e build/node_modules ]; then
  ln -s /opt/ub/node_modules build/node_modules
fi
exec "$@"
