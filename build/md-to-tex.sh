#!/usr/bin/env bash
set -euo pipefail

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
project_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)
template="$script_dir/md-to-tex.template"
lua_filter="$script_dir/obsidian_to_latex.lua"

# Path da .env (se presente), altrimenti i valori predefiniti.
if [ -f "$project_dir/.env" ]; then
  set -a
  . "$project_dir/.env"
  set +a
fi
resolve_path() {
  case "$1" in
    /*) printf '%s' "$1" ;;
    *)  printf '%s' "$project_dir/$1" ;;
  esac
}
default_input=$(resolve_path "${MD_SOURCE_DIR:-chapters_md}")
default_output=$(resolve_path "${CHAPTERS_DIR:-chapters}")

# Contesto per il filtro Lua (controlli su immagini e wikilink).
export UB_IMAGES_DIR=$(resolve_path "${IMAGES_DIR:-Images}")
export UB_NOTES_DIR="$default_input"
export UB_IMAGES_CACHE=""
export UB_MERMAID_DIR=$(resolve_path "${MERMAID_DIR:-mermaid}")
export UB_MMDC="$script_dir/node_modules/.bin/mmdc"

# Bibliografia: se esiste refs.bib (BIB_FILE in .env), Pandoc emette \autocite e simili per biblatex.
bib_file=$(resolve_path "${BIB_FILE:-refs.bib}")
bib_flag=""
if [ -f "$bib_file" ]; then bib_flag="--biblatex"; fi

usage() {
    printf 'Uso: %s [FILE.md [FILE.tex]]\n' "$(basename "$0")"
    printf '     %s DIRECTORY [OUTPUT_DIRECTORY]\n' "$(basename "$0")"
}

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
    usage >&2
    exit 2
fi

convert_file() {
    local input=$1
    local output=$2

    # Risolvi il symlink per ottenere il percorso reale del file in Obsidian
    local real_input
    real_input=$(realpath -e -- "$input")
    mkdir -p "$(dirname -- "$output")"

    # Build incrementale: salta la nota se il capitolo e' piu' recente della nota,
    # del template e del filtro Lua. UB_FORCE=1 forza la riconversione.
    if [ "${UB_FORCE:-0}" != 1 ] && [ -f "$output" ] \
       && [ "$output" -nt "$real_input" ] && [ "$output" -nt "$template" ] \
       && [ "$output" -nt "$lua_filter" ]; then
        printf 'Invariato: %s\n' "$input"
        return 0
    fi
    export UB_SOURCE="$(basename -- "$input")"

    # ===== PANDOC CONVERSION =====
    # Pre-elaborazione: in Obsidian una tabella dentro un callout puo' seguire
    # direttamente la riga di testo/titolo; per Pandoc serve una riga vuota
    # (">") prima della tabella, altrimenti la tabella diventa testo.
    perl -0pe 's/^(>[ \t]*[^|\s>][^\n]*\n)(?=>[ \t]*\|)/$1>\n/mg' "$real_input" | pandoc \
        --from=markdown+wikilinks_title_after_pipe-implicit_figures+lists_without_preceding_blankline \
        --to=latex \
        --template="$template" \
        --lua-filter="$lua_filter" \
        --top-level-division=chapter \
        --syntax-highlighting=idiomatic \
        --table-of-contents \
        $bib_flag \
        --toc-depth=2 \
        --output="$output"


    # ===== POST-PROCESSING =====
    
    # Rimuovi wrapper \pandocbounded{...}
    sed -i 's/\\pandocbounded{\(.*\)}/\1/g' "$output"
    perl -i -0pe 's/\\pandocbounded\{(.*?)\}/\1/gs' "$output" 2>/dev/null || true
    
    # Converti longtable a xltabular
    sed -i 's|\\begin{longtable}|\\begin{xltabular}{\\linewidth}|g' "$output"
    sed -i 's|\\end{longtable}|\\end{xltabular}|g' "$output"

    # Pandoc usa colonne l per alcune tabelle. In xltabular sono colonne
    # a larghezza naturale e possono lasciare la tabella troppo stretta.
    # La classe definisce Y come colonna X allineata a sinistra.
    perl -i -0pe 's/(?<=\@\{\})(l+)(?=\@\{\})/"Y" x length($1)/ge' "$output"
    
    # Rimuovi \usepackage dal corpo
    sed -i 's|\\usepackage[[:space:]]*{[^}]*}||g' "$output"
    sed -i 's|\\usepackage\[[^\]]*\]||g' "$output"
    
    # Pulisci linee vuote multiple
    sed -i '/^[[:space:]]*$/N;/^\n$/!P;D' "$output"

    printf 'Convertito: %s -> %s\n' "$input" "$output"
}

input=${1:-$default_input}
output_directory=${2:-}
if [ -d "$input" ]; then
    output_directory=${output_directory:-$default_output}
    mkdir -p "$output_directory"

    # Ordine: prima le note elencate in order.txt (una per riga, con o senza .md,
    # righe che iniziano con # sono commenti), poi le altre in ordine alfabetico.
    order_file="$project_dir/order.txt"
    ordered_list=$(
        if [ -f "$order_file" ]; then
            sed 's/\r$//; s/#.*$//; s/^[[:space:]]*//; s/[[:space:]]*$//' "$order_file" \
              | { grep -v '^$' || true; } | sed 's/\.md$//; s/$/.md/'
        fi
        find -L "$input" -maxdepth 1 \( -type f -o -type l \) -name '*.md' -printf '%f\n' | sort
    )
    # awk '!seen[$0]++' tiene la prima occorrenza di ogni nome
    converted=()
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        markdown_file="$input/$name"
        [ -e "$markdown_file" ] || continue
        filename=$(basename "$name" .md)
        convert_file "$markdown_file" "$output_directory/$filename.tex"
        converted+=("$filename")
    done < <(printf '%s\n' "$ordered_list" | awk '!seen[$0]++')

    # File di include per main.tex: un \input per capitolo, nell'ordine di conversione.
    # Il percorso e' relativo alla radice del progetto (la cartella dei capitoli).
    chapters_rel=$(basename -- "$output_directory")
    include_file="$output_directory/_include.tex"
    : > "$include_file"
    for filename in ${converted[@]+"${converted[@]}"}; do
        printf '\\input{%s/%s}\n' "$chapters_rel" "$filename" >> "$include_file"
    done
    printf 'Indice capitoli: %s (%s voci)\n' "$include_file" "${#converted[@]}"
else
    if [ ! -f "$input" ] && [ ! -L "$input" ]; then
        printf 'File non trovato: %s\n' "$input" >&2
        exit 1
    fi
    output=${2:-${input%.md}.tex}
    convert_file "$input" "$output"
fi