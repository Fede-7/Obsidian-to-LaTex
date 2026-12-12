#!/usr/bin/env bash

set -euo pipefail

# Opzioni: --strict (avvisi del controllo = errore), --force (riconverte tutti i capitoli)
strict=0
force=0
args=()
for a in "$@"; do
  case "$a" in
    --strict) strict=1 ;;
    --force)  force=1 ;;
    *)        args+=("$a") ;;
  esac
done

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
project_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)

# carico il file .env
set -a
[ -f "$project_dir/.env" ] && source "$project_dir/.env"
set +a

# Path configurabili in .env (vedi .env_example). Quelli relativi sono
# riferiti alla radice del progetto; quelli assoluti sono usati cosi' come sono.
resolve_path() {
  case "$1" in
    /*) printf '%s' "$1" ;;
    *)  printf '%s' "$project_dir/$1" ;;
  esac
}
MD_DIR=$(resolve_path "${MD_SOURCE_DIR:-chapters_md}")
CHAPTERS_OUT=$(resolve_path "${CHAPTERS_DIR:-chapters}")
PDF_OUT=$(resolve_path "${PDF_DIR:-pdf}")
MERMAID_OUT=$(resolve_path "${MERMAID_DIR:-mermaid}")
FONTS_PATH=$(resolve_path "${FONTS_DIR:-fonts}")
IMAGES_PATH=$(resolve_path "${IMAGES_DIR:-Images}")
SOURCES_PATH=$(resolve_path "${SOURCES_DIR:-sources}")
MAIN_TEX_FILE="${MAIN_TEX:-main.tex}"

# Cartella di destinazione dove creare i collegamenti.
DEST_DIR="$MD_DIR"

# Crea la cartella di destinazione se non esiste già
mkdir -p "$DEST_DIR"

# Rimuove i collegamenti rotti creati da versioni precedenti dello script.
find "$DEST_DIR" -maxdepth 1 -type l ! -exec test -e {} \; -delete

# Cartella opzionale delle note Obsidian. Può essere sovrascritta per ogni progetto.
OBSIDIAN_DIR=$(resolve_path "${OBSIDIAN_NOTES_DIR:?OBSIDIAN_NOTES_DIR non impostata in .env}")

# Ciclo sui file .md
for f in "$OBSIDIAN_DIR"/*.md; do
  # Verifica che ci siano effettivamente file .md prima di creare il symlink
  if [ -e "$f" ]; then
    ln -sfn -- "$f" "$DEST_DIR/$(basename "$f")"
  fi
done

echo "Collegamenti creati con successo in $DEST_DIR/"

for command_name in pandoc lualatex; do
  if ! command -v "$command_name" >/dev/null 2>&1; then
    printf 'Errore: %s non trovato nel PATH.\n' "$command_name" >&2
    exit 1
  fi
done

if [ ! -d "$script_dir/node_modules" ]; then
  if ! command -v npm >/dev/null 2>&1; then
    printf 'Errore: npm non trovato. Installa Node.js/npm prima di usare build/.\n' >&2
    exit 1
  fi
  npm install --prefix "$script_dir" --no-audit --no-fund
fi

if [ -x "$script_dir/node_modules/.bin/mmdc" ]; then
  export PATH="$script_dir/node_modules/.bin:$PATH"
fi

if ! command -v mmdc >/dev/null 2>&1; then
  printf 'Errore: mmdc non trovato nella cartella build/. Esegui npm install --prefix build.\n' >&2
  exit 1
fi

# Metadati del frontespizio: metadata.yaml -> chapters/_meta.tex (via meta.template).
meta_out="$CHAPTERS_OUT/_meta.tex"
if [ -f "$project_dir/metadata.yaml" ]; then
  mkdir -p "$CHAPTERS_OUT"
  { printf -- '---\n'; cat "$project_dir/metadata.yaml"; printf -- '\n---\n'; } \
    | pandoc -f markdown -t latex --template="$script_dir/meta.template" -o "$meta_out"
else
  rm -f "$meta_out"
fi

# Converte le immagini .webp in .png (LaTeX non le legge).
if [ -d "$IMAGES_PATH" ]; then
  bash "$script_dir/convert_webp_to_png.sh" "$IMAGES_PATH" >/dev/null
fi

# Genera i frammenti LaTeX inclusi da main.tex (solo quelli cambiati, salvo --force).
# Gli avvisi del filtro Lua arrivano su stderr con il prefisso [ub-check].
check_log=$(mktemp)
trap 'rm -f "$check_log"' EXIT
if ! UB_FORCE=$force "$script_dir/md-to-tex.sh" "$MD_DIR" "$CHAPTERS_OUT" 2>"$check_log"; then
  cat "$check_log" >&2
  exit 1
fi
warnings=$(grep -c '^\[ub-check\]' "$check_log" || true)
if [ "$warnings" -gt 0 ]; then
  grep '^\[ub-check\]' "$check_log" >&2
  printf '\nAvvisi di controllo: %s\n' "$warnings" >&2
  if [ "$strict" -eq 1 ]; then
    printf 'Build interrotta: --strict attivo.\n' >&2
    exit 1
  fi
fi

# \lstinline con caratteri non ASCII manda in errore listings (LuaLaTeX):
# in quei soli casi si usa \texttt (JetBrains), il resto resta com'è.
perl -CSD -i -pe 's{\\passthrough\{\\lstinline(["!])(.*?)\1\}}{
  my ($all, $t) = ($&, $2);
  $t =~ /[^\x00-\x7F]/ ? "\\texttt{$t}" : $all
}ge' "$CHAPTERS_OUT"/*.tex


# Compila il documento principale e aggiorna l'indice.
cd "$project_dir"
mkdir -p "$script_dir/mermaid"

# ---------------------------------------------------------------------------
# Formati di uscita. Senza argomenti genera tutti i formati; altrimenti solo
# quelli indicati:   
    # A4        : Stampa Classica
    # Screen    : Monitor/Proiettore 
# Ogni PDF finisce in pdf/main-<formato>.pdf (il primo formato richiesto resta anche come main.pdf).
# Il formato arriva alla classe tramite \ubpaper (vedi unina_doc_class.cls).
# ---------------------------------------------------------------------------
paper_spec() {
  case "$1" in
    # Stampa
    A4)         printf 'a4paper' ;;

    # Dispositivi Desktop
    Screen)     printf 'paperwidth=528mm, paperheight=297mm' ;;

    *)          return 1 ;;
  esac
}

if [ "${#args[@]}" -gt 0 ]; then
  formats=("${args[@]}")
else
  formats=(A4 Screen)
fi

for fmt in "${formats[@]}"; do
  paper_spec "$fmt" >/dev/null || {
    printf 'Errore: formato "%s" sconosciuto (A4, Screen).\n' "$fmt" >&2
    exit 1
  }
done

compile_format() {
  local fmt=$1
  local paper
  paper=$(paper_spec "$fmt")

  # Le cartelle arrivano alle classi come macro (\ubfontdir, \ubimgdir, ...); cosi' il LaTeX usa i path del .env senza doverli scrivere nel .cls.
  local tex_input="\\def\\ubpaper{$paper}\\def\\ubfontdir{$FONTS_PATH/}\\def\\ubimgdir{$IMAGES_PATH/}\\def\\ubsrcdir{$SOURCES_PATH/}\\def\\ubmermaiddir{$MERMAID_OUT}\\input{$MAIN_TEX_FILE}"

  printf '\n=== Formato %s (%s) ===\n' "$fmt" "$paper"

  # latexmk ricompila solo cio' che serve: indice, riferimenti e citazioni
  # passano da soli, con il numero di passate giusto. Gli ausiliari restano in
  # build/.latex/<formato> tra una build e l'altra; --force li cancella.
  local aux_dir="$script_dir/.latex/$fmt"
  local run_file="$script_dir/.latex-run-$fmt.tex"
  if [ "$force" -eq 1 ]; then
    rm -rf "$aux_dir"
  fi
  mkdir -p "$aux_dir"
  # Il file di avvio si riscrive solo se cambia: altrimenti latexmk lo vede piu' recente e ricompila sempre.
  if [ "$(cat "$run_file" 2>/dev/null || true)" != "$tex_input" ]; then
    printf '%s\n' "$tex_input" > "$run_file"
  fi

  # openout_any=a: i path da .env possono essere assoluti (es. MERMAID_DIR),
  # e con la modalita' paranoica di TeX la scrittura del sorgente mermaid fallisce.
  if ! TEXINPUTS="$script_dir:" openout_any=a latexmk -lualatex -shell-escape \
        -interaction=nonstopmode -outdir="$aux_dir" -jobname="main-$fmt" "$run_file"; then
    printf 'Errore LaTeX nel formato %s: vedi %s/main-%s.log\n' "$fmt" "$aux_dir" "$fmt" >&2
    exit 1
  fi
  [ -f "$aux_dir/main-$fmt.pdf" ] || { printf 'PDF non prodotto per %s\n' "$fmt" >&2; exit 1; }

  mkdir -p "$PDF_OUT"
  cp "$aux_dir/main-$fmt.pdf" "$PDF_OUT/main-$fmt.pdf"
}

# Il pacchetto NON rigenera un PDF gia' presente: va svuotata a ogni build, altrimenti i diagrammi modificati restano quelli vecchi.

mkdir -p "$MERMAID_OUT"

for fmt in "${formats[@]}"; do
  compile_format "$fmt"
done

# main.pdf = primo formato richiesto (B5 se si genera tutto)
cp "$PDF_OUT/main-${formats[0]}.pdf" main.pdf


echo "Compilazione completata -> pdf/: $(printf 'main-%s.pdf ' "${formats[@]}")"
