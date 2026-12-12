-- Pandoc Lua filter for Obsidian to LaTeX conversion
-- Features:
--   1. Image handling (webp → png, dimensions, figure environment)
--   2. Converts Obsidian callouts ([!tipo]) to LaTeX environments
--   3. Preserves code block languages for listings
-- 
-- Usage: pandoc input.md --lua-filter=obsidian_to_latex_COMPLETE.lua --listings -t latex -o output.tex

--- ============================================================
--- PART 0: DIAGNOSTICA (avvisi su stderr)
--- ============================================================
--- md-to-tex.sh passa il contesto con variabili d'ambiente:
---   UB_SOURCE        nome della nota in conversione
---   UB_IMAGES_DIR    cartella delle immagini (IMAGES_DIR)
---   UB_IMAGES_CACHE  immagini gia' convertite (webp -> png)
---   UB_NOTES_DIR     cartella con i collegamenti alle note .md
--- Ogni avviso ha il prefisso "[ub-check]": build.sh li riepiloga e, con
--- --strict, li trasforma in errore. Nessun avviso blocca la conversione.

local SOURCE       = os.getenv("UB_SOURCE") or "?"
local IMAGES_DIR   = os.getenv("UB_IMAGES_DIR")
local IMAGES_CACHE = os.getenv("UB_IMAGES_CACHE")
local NOTES_DIR    = os.getenv("UB_NOTES_DIR")

local already_warned = {}
local function warn(msg)
    local line = "[ub-check] " .. SOURCE .. ": " .. msg
    if not already_warned[line] then
        already_warned[line] = true
        io.stderr:write(line .. "\n")
    end
end

local function file_exists(path)
    local f = io.open(path, "rb")
    if f then f:close() return true end
    return false
end

local function url_decode(s)
    return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

local function is_remote(s)
    return s:match("^%a[%w+.-]*://") ~= nil or s:match("^data:") ~= nil
end

--- Nomi delle note (minuscoli, senza .md) -> nome reale. Si legge una volta sola.
local notes_index
local function note_index()
    if notes_index then return notes_index end
    notes_index = {}
    if NOTES_DIR and NOTES_DIR ~= "" then
        local ok, names = pcall(pandoc.system.list_directory, NOTES_DIR)
        if ok then
            for _, name in ipairs(names) do
                local base = name:match("^(.*)%.md$")
                if base then notes_index[base:lower()] = base end
            end
        end
    end
    return notes_index
end

--- "Cartella/Nota#Titolo" -> "nota" (come la risolve Obsidian, senza distinguere le maiuscole)
local function note_key(target)
    local name = target:gsub("#.*$", ""):gsub("%.md$", ""):match("([^/]*)$") or ""
    return name:match("^%s*(.-)%s*$"):lower()
end

--- Testo semplice -> LaTeX sicuro (per i segnaposto)
local function latex_plain(s)
    return (s:gsub("[\\%$&%%#_{}~%^]", {
        ["\\"] = "\\textbackslash{}", ["$"] = "\\$", ["&"] = "\\&", ["%"] = "\\%",
        ["#"] = "\\#", ["_"] = "\\_", ["{"] = "\\{", ["}"] = "\\}",
        ["~"] = "\\textasciitilde{}", ["^"] = "\\textasciicircum{}",
    }))
end

--- Ritorna true se l'immagine esiste (o non si puo' verificare).
--- Ritorna false, "immagine" oppure false, "transclusione" se manca.
local function check_image(src)
    if not IMAGES_DIR or IMAGES_DIR == "" or is_remote(src) then return true end

    local candidates = { src, url_decode(src) }
    for _, c in ipairs(candidates) do
        -- .webp: LaTeX usa la copia .png creata da convert_webp_to_png.sh
        local png = c:gsub("%.[wW][eE][bB][pP]$", ".png")
        if c:sub(1, 1) == "/" and file_exists(c) then return true end
        for _, dir in ipairs({ IMAGES_CACHE, IMAGES_DIR }) do
            if dir and dir ~= "" and file_exists(dir .. "/" .. png) then return true end
        end
    end

    -- ![[Nota]] senza estensione: e' la transclusione di Obsidian, non un'immagine
    if not src:match("%.%w+$") and note_index()[note_key(src)] then
        warn("transclusione ![[" .. src .. "]] non supportata: la nota non viene inclusa")
        return false, "transclusione"
    end
    warn("immagine non trovata: " .. src .. " (cercata in " .. IMAGES_DIR .. ")")
    return false, "immagine"
end

--- Un wikilink [[Nota]] deve puntare a una nota esistente
function Link(elem)
    local is_wikilink = elem.title == "wikilink"
    for _, c in ipairs(elem.classes or {}) do
        if c == "wikilink" then is_wikilink = true end
    end
    if not is_wikilink then return nil end

    local key = note_key(elem.target)
    -- [[#Titolo]] punta alla nota stessa: non c'e' niente da verificare
    if key ~= "" and next(note_index()) ~= nil and not note_index()[key] then
        warn("wikilink senza nota di destinazione: [[" .. elem.target .. "]]")
    end
    -- Nota esistente: link interno all'etichetta note:<nome> (vedi Pandoc qui sotto)
    if key ~= "" and note_index()[key] then
        return pandoc.Link(elem.content, "#note:" .. key)
    end
    -- Nota inesistente: resta il testo, senza link (il controllo la segnala)
    if key ~= "" then return elem.content end
    return nil
end

--- ============================================================
--- TRANSCLUSIONE: un paragrafo che contiene solo ![[Nota]] include la nota
--- ============================================================
--- Il contenuto della nota viene letto e inserito qui (un livello, titoli spostati di uno).
--- E' il primo passaggio del filtro, cosi' i passaggi successivi elaborano anche il contenuto incluso.

local function transclude_note(target)
    local real = note_index()[note_key(target)]
    if not real or not NOTES_DIR or NOTES_DIR == "" then return nil end
    local f = io.open(NOTES_DIR .. "/" .. real .. ".md", "rb")
    if not f then return nil end
    local text = f:read("a")
    f:close()
    local ok, doc = pcall(pandoc.read, text, "markdown+wikilinks_title_after_pipe-implicit_figures")
    if not ok then
        warn("nota da includere non leggibile: " .. real .. ".md")
        return nil
    end
    local shifted = doc:walk({
        Header = function(h) h.level = math.min(h.level + 1, 6) return h end,
    })
    return shifted.blocks
end

function Transclude(para)
    if #para.content ~= 1 then return nil end
    local img = para.content[1]
    if img.t ~= "Image" then return nil end
    -- con un'estensione e' un'immagine, senza e' una nota
    if img.src:match("%.%w+$") then return nil end
    return transclude_note(img.src)
end

--- ============================================================
--- MERMAID: il PDF si genera qui, e solo se il diagramma e' nuovo
--- ============================================================
--- Il nome del file deriva dal contenuto: stesso diagramma = stesso PDF, che non
--- viene mai rigenerato. Serve UB_MERMAID_DIR e UB_MMDC (impostati da md-to-tex.sh).

local MERMAID_DIR = os.getenv("UB_MERMAID_DIR")
local MMDC        = os.getenv("UB_MMDC")

local function fnv1a(s)
    local h = 2166136261
    for i = 1, #s do
        h = ((h ~ s:byte(i)) * 16777619) & 0xffffffff
    end
    return string.format("%08x", h)
end

--- Ritorna il comando LaTeX con il diagramma, oppure nil se Mermaid non e' configurato.
local function mermaid_latex(code)
    if not MERMAID_DIR or MERMAID_DIR == "" or not MMDC or MMDC == "" then
        return nil
    end
    local name = "mermaid-" .. fnv1a(code)
    local mmd = MERMAID_DIR .. "/" .. name .. ".mmd"
    local pdf = MERMAID_DIR .. "/" .. name .. ".pdf"
    if not file_exists(pdf) then
        os.execute(string.format('mkdir -p "%s"', MERMAID_DIR))
        local f = io.open(mmd, "wb")
        if f then f:write(code, "\n") f:close() end
        os.execute(string.format('"%s" -i "%s" -o "%s" --quiet', MMDC, mmd, pdf))
    end
    if file_exists(pdf) then
        return string.format("\\mermaidfig{%s}", pdf)
    end
    warn("diagramma Mermaid non generato (sorgente: " .. mmd .. ")")
    return "\\fbox{\\textit{[diagramma Mermaid non generato]}}"
end

--- ============================================================
--- PART 1: IMAGE HANDLING
--- ============================================================

function Image(elem)
    local src = elem.src
    local found, kind = check_image(src)
    if found == false then
        -- Segnaposto visibile nel PDF: il documento compila lo stesso
        local label = kind .. " non disponibile: " .. src
        return pandoc.RawInline('tex', '\\fbox{\\textit{[' .. latex_plain(label) .. ']}}')
    end

    -- 1. Converti .webp in .png
    if src:match("%.webp$") then
        src = src:gsub("%.webp$", ".png")
    end
    
    -- 2. Estrai il testo dal title (Obsidian: ![[img|230]]) e dal caption (Markdown: ![230](img))
    local title_text = elem.title or ""
    
    local caption_text = ""
    if elem.caption then
        for _, inline in ipairs(elem.caption) do
            if inline.text then
                caption_text = caption_text .. inline.text
            end
        end
    end
    
    local width, height = nil, nil
    local is_dimension = false
    
    -- Controlla prima il title (Obsidian wikilink)
    local clean_title = title_text:gsub("%s+", "")
    local w, h = clean_title:match("^(%d+)x(%d+)$")
    if w and h then
        width, height = w, h
        is_dimension = true
    else
        local w_only = clean_title:match("^(%d+)$")
        if w_only then
            width = w_only
            is_dimension = true
        end
    end
    
    -- Se non trovato nel title, controlla il caption (Markdown standard)
    if not is_dimension then
        local clean_caption = caption_text:gsub("%s+", "")
        local w2, h2 = clean_caption:match("^(%d+)x(%d+)$")
        if w2 and h2 then
            width, height = w2, h2
            is_dimension = true
        else
            local w2_only = clean_caption:match("^(%d+)$")
            if w2_only then
                width = w2_only
                is_dimension = true
            end
        end
    end
    
    -- Didascalia vera (Markdown: ![Testo|200](img.png){#fig:nome}); la parte dopo "|" e' la dimensione
    local cap_raw = pandoc.utils.stringify(elem.caption or {})
    local cap_clean = cap_raw:gsub("|[^|]*$", ""):match("^%s*(.-)%s*$")
    local cap_tex = latex_plain(cap_clean)
    local label_tex = ""
    if elem.identifier and elem.identifier ~= "" then
        label_tex = "\\label{" .. elem.identifier .. "}"
    end

    -- 3. PULIZIA CRITICA: Svuota title e caption.
    -- Questo impedisce a Pandoc di generare "alt={...}" che fa crashare LaTeX.
    -- Come richiesto, se c'era del testo vero (didascalia), viene rimosso per evitare errori.
    elem.title = ""
    elem.caption = {} 
    
    -- 4. Genera il codice LaTeX pulito
    local options = {}
    if width and height then
        table.insert(options, string.format("width=%spx", width))
        table.insert(options, string.format("height=%spx", height))
    elseif width then
        table.insert(options, string.format("width=%spx", width))
    end
    table.insert(options, "keepaspectratio")
    
    local options_str = table.concat(options, ", ")

    -- 5. Genera il codice LaTeX con \begin{figure}[H]
    -- Usiamo RawInline per evitare l'errore __toinline, ma LaTeX lo leggerà come un blocco.
    -- Non inseriamo \caption{}, quindi non ci sarà nessuna didascalia.
    local latex_code
    if cap_tex ~= "" then
        latex_code = string.format(
            "\\begin{figure}[H]\n\\centering\n\\includegraphics[%s]{%s}\n\\caption{%s}%s\n\\end{figure}",
            options_str, src, cap_tex, label_tex)
    else
        latex_code = string.format(
            "\\begin{figure}[H]\n\\centering\n\\includegraphics[%s]{%s}\n\\end{figure}",
            options_str, src)
    end
    return pandoc.RawInline('tex', latex_code)
end

--- ============================================================
--- PART 2: BLOCKQUOTE / CALLOUT HANDLING
--- ============================================================

--- Extract plain text from Pandoc inline content
local function extract_text(inlines)
    local text = ""
    for _, inline in ipairs(inlines) do
        if inline.text then
            text = text .. inline.text
        elseif inline.t == "Str" then
            text = text .. inline.text
        elseif inline.t == "SoftBreak" or inline.t == "LineBreak" then
            text = text .. " "
        elseif inline.t == "Space" then
            text = text .. " "
        elseif inline.content then
            text = text .. extract_text(inline.content)
        end
    end
    return text
end

--- Parse callout marker from text
local function parse_callout_type(text)
    local callout_type = text:match("^%[!([^%]]+)%]")
    return callout_type
end

--- Extract title from text (content after [!TYPE])
local function extract_title(text)
    local title = text:gsub("^%[![^%]]+%]%s*", "")
    return title
end

local CALLOUT_ENV_MAP = {
    ["esempio"]   = "esempiobox",
    ["example"]   = "esempiobox",
    ["esercizio"] = "esercizio",
    ["exercise"]  = "esercizio",
    ["note"]      = "infobox",
    ["info"]      = "infobox",
    ["warning"]   = "warningbox",
    ["warn"]      = "warningbox",
    ["error"]     = "errorbox",
    ["danger"]    = "errorbox",
    ["tip"]       = "infobox",
    ["hint"]      = "infobox",
    ["important"] = "warningbox",
    ["caution"]   = "warningbox",
    ["bug"]       = "errorbox",
    ["fail"]      = "errorbox",
    ["success"]   = "infobox",
    ["question"]  = "infobox",
    ["faq"]       = "infobox",
    ["abstract"]  = "infobox",
    ["summary"]   = "infobox",
    ["tldr"]      = "infobox",
    ["def"]       = "Definition",
    ["lab"]       = "labbox",
    ["laboratorio"]      = "labbox",
    ["pratica"]   = "labbox",
    ["quote"]     = "ubquote",     -- titolo = autore
    ["citazione"] = "ubquote",
    ["cite"]      = "ubquote",
    ["theorem"]     = "teoremabox",
    ["teorema"]     = "teoremabox",
    ["lemma"]       = "lemmabox",
    ["corollary"]   = "corollariobox",
    ["corollario"]  = "corollariobox",
    ["proof"]       = "dimostrazionebox",
    ["dimostrazione"] = "dimostrazionebox",
}

local function escape_latex(text)
    return text
        :gsub("\\", "\\textbackslash{}")
        :gsub("([%$%&%%_#{}~^])", "\\%1")
end

function BlockQuote(elem)
    if #elem.content == 0 then return elem end

    local first_block = elem.content[1]
    if first_block.t ~= "Para" and first_block.t ~= "Plain" then return elem end

    local inlines = first_block.content
    if #inlines == 0 then return elem end

    -- Separiamo gli inlines della prima riga (titolo) da quelli successivi (corpo)
    local title_inlines = {}
    local body_inlines = {}
    local is_title_line = true

    for _, inline in ipairs(inlines) do
        if is_title_line then
            if inline.t == "SoftBreak" or inline.t == "LineBreak" then
                is_title_line = false
            else
                table.insert(title_inlines, inline)
            end
        else
            table.insert(body_inlines, inline)
        end
    end

    -- Verifichiamo se la prima riga è un callout [!tipo]
    local first_line_text = pandoc.utils.stringify(title_inlines)
    local callout_type = first_line_text:match("^%[%!([^%]]+)%]")
    if not callout_type then return elem end

    callout_type = callout_type:lower():match("^%s*(.-)%s*$")
    local latex_env = CALLOUT_ENV_MAP[callout_type]
    if not latex_env then return elem end

    -- Estragga il titolo pulito
    local raw_title = first_line_text:gsub("^%[%![^%]]+%]%s*", "")
    local escaped_title = escape_latex(raw_title:match("^%s*(.-)%s*$"))

    -- Inseriamo \begin{ambiente}{titolo}% come primo elemento del primo paragrafo
    local begin_raw = pandoc.RawInline('tex', '\\begin{' .. latex_env .. '}{' .. escaped_title .. '}')
    table.insert(body_inlines, 1, begin_raw)

    local blocks = {}

    -- Ricostruiamo il primo paragrafo contenente sia l'apertura che il testo
    table.insert(blocks, pandoc.Plain(body_inlines))

    -- Aggiungiamo eventuali paragrafi successivi nel callout
    for i = 2, #elem.content do
        table.insert(blocks, elem.content[i])
    end

    -- Chiudiamo l'ambiente alla fine
    table.insert(blocks, pandoc.RawBlock('tex', '\\end{' .. latex_env .. '}'))

    return blocks
end

--- ============================================================
--- PART 2b: CALLOUT [!aside]  (testo a sinistra, immagine a destra)
--- ============================================================
--- Sintassi Obsidian:
---   > [!aside]
---   > - testo...
---   >
---   > ---
---   >
---   > ![descrizione|200](foto.png)      oppure   ![[foto.png|200]]
--- Larghezza dell'immagine (come per le altre immagini del progetto):
---   |200   -> 200 px          |40%   -> 40% della riga
---   |200x100 -> 200 px (l'altezza e' ignorata)
---   nessun valore (o testo, es. "textwidth") -> si adatta alla forma dell'immagine
--- Il testo occupa sempre tutto lo spazio che resta.
--- Al posto dell'immagine puo' esserci un grafico:  ```mermaid ... ```
--- (larghezza di default 42% della riga; si cambia con  > [!aside] 250  o  40%).
--- Deve girare PRIMA del filtro Image, che trasformerebbe l'immagine in figure.


--- Converte il testo dopo "|" in una dimensione LaTeX ("200px", "0.400\\linewidth")
--- oppure nil (= automatico).
local function aside_size(str)
    if not str then return nil end
    str = str:gsub("%s+", "")
    local n = str:match("^(%d+)%%$")
    if n then
        local p = math.max(10, math.min(70, tonumber(n)))
        return string.format("%.3f\\linewidth", p / 100)
    end
    n = str:match("^(%d+)px$") or str:match("^(%d+)x%d+$") or str:match("^(%d+)$")
    if n then return n .. "px" end
    return nil
end

local function aside_image_size(img)
    local sz = aside_size(img.title)
    if sz then return sz end
    local cap = pandoc.utils.stringify(img.caption or {})
    return aside_size(cap:match("|%s*([^|]*)$")) or aside_size(cap)
end

function Aside(elem)
    local first = elem.content[1]
    if not first or (first.t ~= "Para" and first.t ~= "Plain") then return nil end

    -- prima riga = [!aside]; l'eventuale resto del paragrafo e' testo
    local title, rest, in_title = {}, {}, true
    for _, inl in ipairs(first.content) do
        if in_title then
            if inl.t == "SoftBreak" or inl.t == "LineBreak" then in_title = false
            else table.insert(title, inl) end
        else
            table.insert(rest, inl)
        end
    end
    local tag = pandoc.utils.stringify(title):match("^%[!([^%]]+)%]")
    if not tag or tag:lower():match("^%s*(.-)%s*$") ~= "aside" then return nil end

    local text, after, seen_rule = {}, {}, false
    if #rest > 0 then table.insert(text, pandoc.Plain(rest)) end
    for i = 2, #elem.content do
        local b = elem.content[i]
        if b.t == "HorizontalRule" and not seen_rule then
            seen_rule = true
        elseif seen_rule then
            table.insert(after, b)
        else
            table.insert(text, b)
        end
    end

    -- dimensione indicata sul tag: "> [!aside] 250" / "40%" (vale per immagine e grafico)
    local tag_size = aside_size((pandoc.utils.stringify(title):gsub("^%[![^%]]+%]%s*", "")))

    -- grafico mermaid dopo il "---": al posto dell'immagine
    local mermaid_code
    for _, b in ipairs(after) do
        if b.t == "CodeBlock" and b.classes and b.classes[1]
           and b.classes[1]:lower() == "mermaid" then
            mermaid_code = b.text:gsub("\n+$", "")
            break
        end
    end
    if seen_rule and mermaid_code and mermaid_code ~= "" then
        local blocks = {
            pandoc.RawBlock('tex', string.format("\\begin{ubasidem}{%s}",
                tag_size or "0.420\\linewidth"))
        }
        for _, b in ipairs(text) do table.insert(blocks, b) end
        local fig = mermaid_latex(mermaid_code)
            or ("\\begin{mermaid}\n" .. mermaid_code .. "\n\\end{mermaid}")
        table.insert(blocks, pandoc.RawBlock('tex', "\\ubasidesplit\n" .. fig))
        table.insert(blocks, pandoc.RawBlock('tex', "\\end{ubasidem}"))
        return blocks
    end

    -- immagine: Image gia' parsata da Pandoc, oppure wikilink ![[file|N]] rimasto testo
    local src, size
    for _, b in ipairs(after) do
        pandoc.walk_block(b, { Image = function(x)
            if not src then
                src = x.src
                size = aside_image_size(x)
            end
        end })
    end
    if not src then
        for _, b in ipairs(after) do
            local t = pandoc.utils.stringify(b):gsub("%s+", " ")
            local f, o = t:match("^%s*!?%[%[([^|%]]+)|?([^%]]*)%]%]%s*$")
            if f then
                src = f
                size = aside_size(o)
                break
            end
        end
    end
    if not seen_rule or not src then
        io.stderr:write("[aside] manca '---' oppure l'immagine/il grafico mermaid dopo di esso: callout lasciato com'e'\n")
        return nil
    end

    -- Immagine mancante: il testo resta, al posto dell'immagine un segnaposto
    local found, kind = check_image(src)
    if found == false then
        local blocks = {}
        for _, b in ipairs(text) do table.insert(blocks, b) end
        table.insert(blocks, pandoc.RawBlock('tex',
            '\\fbox{\\textit{[' .. latex_plain(kind .. " non disponibile: " .. src) .. ']}}'))
        return blocks
    end

    src = src:gsub("%.webp$", ".png")
    local blocks = {
        pandoc.RawBlock('tex', string.format("\\begin{ubaside}{%s}{%s}", size or tag_size or "auto", src))
    }
    for _, b in ipairs(text) do table.insert(blocks, b) end
    table.insert(blocks, pandoc.RawBlock('tex', "\\end{ubaside}"))
    return blocks
end

--- ============================================================
--- PART 3: CODE BLOCK LANGUAGE HANDLING
--- ============================================================

--- Mapping: nome del fence Markdown -> linguaggio di `listings`.
--- Contiene SOLO linguaggi che listings conosce (di serie o definiti in
--- unina_doc_class.cls): un nome sconosciuto farebbe fallire la compilazione.
--- Per i fence non presenti qui il blocco resta senza colori ma con etichetta.
local LANGUAGE_MAP = {
    -- Web
    ["html"] = "HTML", ["html5"] = "HTML", ["vue"] = "HTML",
    ["css"] = "CSS",
    ["js"] = "JavaScript", ["javascript"] = "JavaScript", ["jsx"] = "JavaScript",
    ["ts"] = "TypeScript", ["typescript"] = "TypeScript", ["tsx"] = "TypeScript",
    ["xml"] = "XML", ["svg"] = "XML",
    ["http"] = "http",
    ["nginx"] = "nginx",
    ["php"] = "PHP",

    -- Backend
    ["python"] = "Python", ["py"] = "Python",
    ["java"] = "[POSIX]JAVA",
    ["c"] = "[POSIX]C",
    ["cpp"] = "C++", ["c++"] = "C++",
    ["rb"] = "Ruby", ["ruby"] = "Ruby",
    ["perl"] = "Perl", ["pl"] = "Perl",
    ["r"] = "R",
    ["scala"] = "Scala",
    ["rust"] = "Rust", ["rs"] = "Rust",

    -- Dati / configurazione
    ["json"] = "JSON", ["jsonc"] = "JSON",
    ["yaml"] = "YAML", ["yml"] = "YAML",
    ["toml"] = "ini", ["ini"] = "ini", ["conf"] = "ini", ["cfg"] = "ini",
    ["env"] = "bash",

    -- Shell
    ["bash"] = "bash", ["sh"] = "bash", ["shell"] = "bash", ["zsh"] = "bash",
    ["fish"] = "bash", ["powershell"] = "bash", ["ps1"] = "bash",
    ["cmd"] = "bash", ["batch"] = "bash",

    -- Database
    ["sql"] = "SQL", ["mysql"] = "SQL", ["postgresql"] = "SQL",
    ["postgres"] = "SQL", ["sqlite"] = "SQL", ["plpgsql"] = "SQL", ["tsql"] = "SQL",

    -- Funzionali
    ["haskell"] = "Haskell", ["hs"] = "Haskell",
    ["lisp"] = "Lisp", ["clojure"] = "Lisp", ["scheme"] = "Lisp",
    ["erlang"] = "erlang",

    -- Altro
    ["tex"] = "[LaTeX]TeX", ["latex"] = "[LaTeX]TeX",
    ["makefile"] = "makefile",
    ["dockerfile"] = "Docker", ["docker"] = "Docker",
    ["asd"] = "asd", ["pseudocode"] = "asd", ["algorithm"] = "asd",
}

--- Nome mostrato nell'etichetta del blocco (in alto a destra)
local DISPLAY_NAME = {
    ["html"] = "HTML", ["html5"] = "HTML", ["css"] = "CSS", ["vue"] = "Vue",
    ["js"] = "JavaScript", ["javascript"] = "JavaScript", ["jsx"] = "JSX",
    ["ts"] = "TypeScript", ["typescript"] = "TypeScript", ["tsx"] = "TSX",
    ["xml"] = "XML", ["svg"] = "SVG", ["http"] = "HTTP", ["nginx"] = "Nginx",
    ["php"] = "PHP", ["python"] = "Python", ["py"] = "Python",
    ["java"] = "Java", ["c"] = "C", ["cpp"] = "C++", ["c++"] = "C++",
    ["csharp"] = "C#", ["cs"] = "C#", ["go"] = "Go", ["rust"] = "Rust", ["rs"] = "Rust",
    ["rb"] = "Ruby", ["ruby"] = "Ruby", ["perl"] = "Perl", ["pl"] = "Perl",
    ["json"] = "JSON", ["jsonc"] = "JSON", ["yaml"] = "YAML", ["yml"] = "YAML",
    ["toml"] = "TOML", ["ini"] = "INI", ["conf"] = "Config", ["cfg"] = "Config",
    ["env"] = "ENV", ["bash"] = "Bash", ["sh"] = "Shell", ["shell"] = "Shell",
    ["zsh"] = "Zsh", ["fish"] = "Fish", ["powershell"] = "PowerShell",
    ["ps1"] = "PowerShell", ["cmd"] = "CMD", ["batch"] = "Batch",
    ["sql"] = "SQL", ["mysql"] = "MySQL", ["postgresql"] = "PostgreSQL",
    ["postgres"] = "PostgreSQL", ["sqlite"] = "SQLite", ["plpgsql"] = "PL/pgSQL",
    ["tsql"] = "T-SQL", ["haskell"] = "Haskell", ["hs"] = "Haskell",
    ["lisp"] = "Lisp", ["clojure"] = "Clojure", ["scheme"] = "Scheme",
    ["erlang"] = "Erlang", ["elixir"] = "Elixir", ["scala"] = "Scala",
    ["kotlin"] = "Kotlin", ["swift"] = "Swift", ["r"] = "R",
    ["markdown"] = "Markdown", ["md"] = "Markdown", ["tex"] = "LaTeX",
    ["latex"] = "LaTeX", ["makefile"] = "Makefile", ["cmake"] = "CMake",
    ["dockerfile"] = "Dockerfile", ["docker"] = "Dockerfile",
    ["graphql"] = "GraphQL", ["gql"] = "GraphQL",
    ["asd"] = "Pseudocodice", ["pseudocode"] = "Pseudocodice", ["algorithm"] = "Pseudocodice",
}

--- Restituisce chiave normalizzata del fence (es. "JavaScript " -> "javascript")
local function normalize_lang(lang)
    return (lang:lower():match("^%s*(.-)%s*$"))
end

--- Etichetta da mostrare: tabella, altrimenti il fence con la prima maiuscola
local function display_name(fence, key)
    if DISPLAY_NAME[key] then return DISPLAY_NAME[key] end
    if fence == "" then return "" end
    return fence:sub(1, 1):upper() .. fence:sub(2)
end

local TEX_ESC = {
    ["\\"] = "\\textbackslash{}", ["$"] = "\\$", ["&"] = "\\&",
    ["%"] = "\\%", ["_"] = "\\_", ["#"] = "\\#", ["{"] = "\\{",
    ["}"] = "\\}", ["~"] = "\\textasciitilde{}",
    ["^"] = "\\textasciicircum{}", ['"'] = "\\textquotedbl{}",
}
local function tex_escape(s)
return (s:gsub('[\\$&%%_#{}~^"]', TEX_ESC))
end

-- Avvolge ogni sequenza di caratteri non ASCII in (*@ ... @*)
local function wrap_nonascii(s)
return (s:gsub("[\x80-\xFF]+", function(run)
return "(*@" .. run .. "@*)"
end))
end

-- Codice inline: solo se contiene caratteri non ASCII
function Code(elem)
if elem.text:find("[\x80-\xFF]") then
    return pandoc.RawInline("latex",
                            "{\\JetBrains " .. tex_escape(elem.text) .. "}")
    end
    end

    function CodeBlock(elem)
    if elem.classes and elem.classes[1]
        and elem.classes[1]:lower() == "mermaid" then
        return pandoc.RawBlock('tex', mermaid_latex(elem.text)
            or ('\\begin{mermaid}\n' .. elem.text .. '\n\\end{mermaid}'))
        end

        local fence = (elem.classes and elem.classes[1]) or ""
        local key = normalize_lang(fence)
        local lang = LANGUAGE_MAP[key] or ""
        local label = (display_name(fence, key):gsub("([%$%&%%_#{}~^])", "\\%1"))

        local text = elem.text:gsub("\n+$", "")
        if text == "" then return elem end

            text = wrap_nonascii(text)

            return pandoc.RawBlock('tex', string.format(
                "\\begin{ubcode}{%s}{%s}\n%s\n\\end{ubcode}", lang, label, text))
            end
--- ============================================================
--- PART 4: METADATA HANDLING
--- ============================================================

--- Add custom language mappings via YAML metadata
function Meta(m)
    if m.lstlanguages then
        local custom_langs = pandoc.utils.to_table(m.lstlanguages)
        for lang, mapped in pairs(custom_langs) do
            local lang_str = tostring(lang)
            local mapped_str = tostring(mapped)
            LANGUAGE_MAP[lang_str:lower()] = mapped_str
        end
    end
    return m
end

--- ============================================================
--- Riferimenti incrociati: [@fig:x] -> Figura~\ref, [@tab:x] -> Tabella~\ref, [@eq:x] -> (\ref)
local REF_FORMAT = {
    fig = "Figura~\\ref{%s}",
    tab = "Tabella~\\ref{%s}",
    eq  = "(\\ref{%s})",
}
function Cite(elem)
    local parts = {}
    for _, c in ipairs(elem.citations) do
        local kind = c.id:match("^(%a+):")
        if not (kind and REF_FORMAT[kind]) then return nil end
        table.insert(parts, string.format(REF_FORMAT[kind], c.id))
    end
    return pandoc.RawInline('tex', table.concat(parts, ", "))
end

--- Equazioni numerate: $$ ... \label{eq:x} ... $$ -> ambiente equation
function Math(elem)
    if elem.mathtype ~= "DisplayMath" then return nil end
    local label = elem.text:match("\\label{(eq:[^}]+)}")
    if not label then return nil end
    local body = elem.text:gsub("\\label{eq:[^}]+}", "")
    return pandoc.RawInline('tex',
        "\\begin{equation}\\label{" .. label .. "}\n" .. body .. "\n\\end{equation}")
end

--- Etichetta della nota (dopo il primo titolo), per i wikilink interni
function Pandoc(doc)
    local key = note_key(SOURCE)
    local blocks, placed = {}, false
    for _, b in ipairs(doc.blocks) do
        table.insert(blocks, b)
        if not placed and b.t == "Header" then
            table.insert(blocks, pandoc.RawBlock('latex', '\\label{note:' .. key .. '}'))
            placed = true
        end
    end
    return pandoc.Pandoc(blocks, doc.meta)
end

--- RETURN FILTER TABLE
--- ============================================================

return {
    { Para = Transclude },
    { Meta = Meta },
    { Link = Link },
    { Pandoc = Pandoc },
    { Cite = Cite },
    { Math = Math },
    { BlockQuote = Aside },
    { Image = Image },
    { BlockQuote = BlockQuote },
    { Code = Code, CodeBlock = CodeBlock },
}
