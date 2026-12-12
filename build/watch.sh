#!/usr/bin/env bash
# Ricompila il PDF quando cambia una nota, un'immagine, un file LaTeX o la build.
# Uso: ./build/watch.sh [FORMATO ...] [--strict]
# Controlla ogni 2 secondi (non richiede entr o watchexec). Ctrl+C per uscire.
set -uo pipefail

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
project_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)

set -a
[ -f "$project_dir/.env" ] && source "$project_dir/.env"
set +a

resolve_path() { case "$1" in /*) printf '%s' "$1" ;; *) printf '%s' "$project_dir/$1" ;; esac; }
watched=(
  "$(resolve_path "${OBSIDIAN_NOTES_DIR:?OBSIDIAN_NOTES_DIR non impostata in .env}")"
  "$(resolve_path "${IMAGES_DIR:-Images}")"
  "$project_dir/main.tex"
  "$project_dir/order.txt"
  "$script_dir"
)

stamp=$(mktemp)
trap 'rm -f "$stamp"' EXIT

run_build() {
  printf '\n[%s] Ricompilo...\n' "$(date +%H:%M:%S)"
  if "$script_dir/build.sh" "$@"; then
    printf '[%s] OK\n' "$(date +%H:%M:%S)"
  else
    printf '[%s] Build fallita (sistema il problema, il controllo continua)\n' "$(date +%H:%M:%S)"
  fi
}

touch "$stamp"
run_build "$@"
touch "$stamp"
printf 'In ascolto delle modifiche (Ctrl+C per uscire)...\n'

while true; do
  sleep 2
  changed=$(find -L "${watched[@]}" -type f \
              \( -name '*.md' -o -name '*.png' -o -name '*.jpg' -o -name '*.webp' \
                 -o -name '*.tex' -o -name '*.cls' -o -name '*.sty' -o -name '*.lua' \
                 -o -name '*.sh' -o -name '*.template' -o -name 'order.txt' \) \
              -newer "$stamp" 2>/dev/null | head -n 1)
  if [ -n "$changed" ]; then
    touch "$stamp"
    sleep 1   # lascia finire il salvataggio
    printf 'Modificato: %s\n' "$changed"
    run_build "$@"
    touch "$stamp"
  fi
done
